import Foundation
import XCTest
@testable import AmbulandoCore

/// Package digest, space grant refusals, the typed tables client and the manager's approval transport.
final class TypedInboxPackageTests: XCTestCase {
    func testBundledPackageVerifiesItsReviewedDigestsOnLoad() throws {
        let pkg = try TypedInboxPackage.bundled()
        let v3 = try XCTUnwrap(pkg.profiles.first { $0.version == 3 })
        XCTAssertEqual(v3.sha256, "45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab")
        XCTAssertEqual(v3.base, TypedInboxInstallBase(version: 2, sha256: "a1372dc90a9ed00d504ca2f10c523891851beab08f3e412bf9bdfad08464c2bf"))
        XCTAssertEqual(SHA256Hex.of(try v3.manifestData), v3.sha256)
        XCTAssertEqual(pkg.ownerPermissions, ["channel.read", "channel.write", "channel.manage", "channel.grants.read", "channel.grants.manage"])
        XCTAssertEqual(pkg.chiefOfStaffPermissions, ["channel.read", "comment.create", "channel.grants.read"])
        XCTAssertEqual(Set(pkg.tables), ["inbox_bindings", "capture_items", "capture_preparations", "capture_proposals", "proposal_options", "capture_selections", "capture_handoffs"])
    }

    private func bundledJSON() throws -> CoreJSON {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ambulando-typed-inbox-v1", withExtension: "json"))
        return try CoreJSON.parse(Data(contentsOf: url))
    }

    func testAnEditedManifestFailsItsDigestAndIsNeverLoaded() throws {
        var root = try XCTUnwrap(bundledJSON().fields)
        var profile = try XCTUnwrap(root["profiles"]?.values?.first?.fields)
        var manifest = try XCTUnwrap(profile["manifest"]?.fields)
        manifest["app_slug"] = .string("ambulando-evil")
        profile["manifest"] = .object(manifest)
        root["profiles"] = .array([.object(profile)])
        XCTAssertThrowsError(try TypedInboxPackage.parse(CoreJSON.object(root).canonicalData())) { XCTAssertEqual(($0 as? FreshCoreError)?.code, "typed_inbox_digest_mismatch") }
    }

    func testASelfConsistentButUnreviewedManifestIsNotTheBundledPackage() throws {
        // A package whose digest matches its own manifest still cannot replace the reviewed version 3 pinned in code.
        var root = try XCTUnwrap(bundledJSON().fields)
        var profile = try XCTUnwrap(root["profiles"]?.values?.first?.fields)
        var manifest = try XCTUnwrap(profile["manifest"]?.fields)
        manifest["app_slug"] = .string("ambulando2")
        profile["manifest"] = .object(manifest)
        profile["manifest_sha256"] = .string(SHA256Hex.of(try CoreJSON.object(manifest).manifestCanonicalData()))
        root["profiles"] = .array([.object(profile)])
        let parsed = try TypedInboxPackage.parse(CoreJSON.object(root).canonicalData())
        XCTAssertNotEqual(parsed.profiles.first?.sha256, TypedInboxPackage.reviewedVersion3Sha256)
    }

    func testBadContractAndProfileBaseAreRejected() throws {
        var root = try XCTUnwrap(bundledJSON().fields)
        root["contract"] = .string("other")
        XCTAssertThrowsError(try TypedInboxPackage.parse(CoreJSON.object(root).canonicalData()))
        var again = try XCTUnwrap(bundledJSON().fields)
        var profile = try XCTUnwrap(again["profiles"]?.values?.first?.fields)
        profile["install_from"] = .array([.object(["manifest_version": .integer(1), "manifest_sha256": .string(String(repeating: "a", count: 64))])])
        again["profiles"] = .array([.object(profile)])
        XCTAssertThrowsError(try TypedInboxPackage.parse(CoreJSON.object(again).canonicalData()))
    }

    func testResolveExtendsOnlyTheExactReviewedBaseAndNeverGuesses() throws {
        let pkg = try TypedInboxPackage.bundled()
        let base = try XCTUnwrap(pkg.profiles.first).base
        guard case .install(let profile) = pkg.resolve(installedVersion: base.version, installedSha256: base.sha256!) else { return XCTFail("expected install") }
        XCTAssertEqual(profile.version, 3)
        guard case .current = pkg.resolve(installedVersion: 3, installedSha256: profile.sha256) else { return XCTFail("expected current") }
        XCTAssertEqual(pkg.resolve(installedVersion: 2, installedSha256: String(repeating: "b", count: 64)), .unsupported)
        XCTAssertEqual(pkg.resolve(installedVersion: 3, installedSha256: String(repeating: "c", count: 64)), .unsupported)
        XCTAssertEqual(pkg.resolve(installedVersion: 1, installedSha256: base.sha256!), .unsupported)
        XCTAssertEqual(pkg.resolve(installedVersion: 4, installedSha256: String(repeating: "d", count: 64)), .unsupported)
        // A later state that still contains the Inbox tables keeps reading with the Inbox profile only when it is named explicitly.
        let later = TypedInboxInstallBase(version: 4, sha256: String(repeating: "d", count: 64))
        guard case .current(let viaSuccessor) = pkg.resolve(installedVersion: 4, installedSha256: later.sha256!, successors: [later: TypedInboxInstallBase(version: 3, sha256: profile.sha256)]) else { return XCTFail() }
        XCTAssertEqual(viaSuccessor.version, 3)
    }

    func testReviewSummaryShowsWhatTheManifestAddsKeepsAndPermits() throws {
        let pkg = try TypedInboxPackage.bundled()
        let summary = pkg.summary(for: try XCTUnwrap(pkg.profiles.first))
        XCTAssertEqual(summary.sha256, "45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab")
        XCTAssertEqual(summary.addedTables.count, 7)
        XCTAssertEqual(summary.preservedTables, ["file_resource_view_states", "resource_view_states"])
        XCTAssertEqual(summary.verbs["ambulando.inbox_read"], "channel.read")
        XCTAssertEqual(summary.verbs["ambulando.inbox_human"], "channel.write")
        XCTAssertEqual(summary.verbs["ambulando.inbox_producer"], "comment.create")
        XCTAssertFalse(summary.ownerPermissions.contains("comment.create"))
    }
}

final class TypedInboxSpaceTests: XCTestCase {
    private let me = TypedWorld.me, rick = TypedWorld.rick, bob = TypedWorld.bob, ann = TypedWorld.ann
    private var pkg: TypedInboxPackage { try! TypedInboxPackage.bundled() }
    private func space(_ port: MemoryTypedPort) -> TypedInboxSpace { TypedInboxSpace(port: port, viewerNpub: me.npub, owner: pkg.ownerPermissions, chiefOfStaff: pkg.chiefOfStaffPermissions) }

    private func prompt(_ channel: ChannelRecord) -> String { AgentChatConfig.contextPrompt(channel.metadata) }
    private func legacyInbox(_ port: MemoryTypedPort, metadata: CoreJSON) async throws -> ChannelRecord {
        let scope = try await port.createScope(name: "Inbox", description: "Personal capture Inbox")
        let channel = try await port.createChannel(scopeId: scope.id, name: "Inbox", description: "", metadata: metadata, grants: [rick.actorId: pkg.chiefOfStaffPermissions])
        port.setGrant(channel.id, me.actorId, pkg.ownerPermissions)
        return channel
    }
    private func marker(_ extra: [String: CoreJSON] = [:]) -> CoreJSON {
        .object(["system_key": .string(TypedInboxSpace.channelKey), "personal_inbox": .object(["schema_version": .integer(1), "owner_npub": .string(me.npub)])].merging(extra) { a, _ in a })
    }

    func testANewInboxChannelIsProvisionedWithTheBundledDefaultInstructions() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        guard case .ready(let channel, _) = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(prompt(channel), try TypedInboxChannelDefaults.bundled())
        XCTAssertEqual((channel.metadata["agent_chat"] as? [String: Any])?["activation"] as? String, "mention_then_continue")
        XCTAssertFalse(port.writes.contains("prompt"))
    }

    func testAnExistingInboxWithAnEmptyDefaultIsRepairedOnceAndKeepsItsOtherMetadata() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        let old = try await legacyInbox(port, metadata: marker(["agent_chat": .object(["enabled": .bool(true), "context_prompt": .string(""), "activation": .string("mention_then_continue")])]))
        let s = space(port)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(channel.id, old.id); XCTAssertEqual(prompt(channel), try TypedInboxChannelDefaults.bundled())
        XCTAssertTrue(TypedInboxSpace.isChannel(channel, of: me.npub))
        _ = try await s.ensure(cosNpub: rick.npub)
        XCTAssertEqual(port.writes.filter { $0 == "prompt" }.count, 1)
    }

    func testASavedPromptIsNeverReplacedIncludingAnOwnerEdit() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        _ = try await legacyInbox(port, metadata: TypedInboxSpace.channelMetadata(owner: me.npub, instructions: "Owner wrote this"))
        guard case .ready(let channel, _) = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(prompt(channel), "Owner wrote this"); XCTAssertFalse(port.writes.contains("prompt"))
    }

    /// Tower hands a freshly created channel version 1; the fake starts at 1 so a bump is observable.
    private func emptyLegacy(_ port: MemoryTypedPort) async throws -> ChannelRecord {
        try await legacyInbox(port, metadata: marker([:]))
    }

    /// Wraps a port so a hook runs after each channel read, to drive a write that lands between the repair's read and its write.
    private final class ReadHook: TypedInboxPort, @unchecked Sendable {
        let inner: MemoryTypedPort; let after: @Sendable (Int) throws -> Void; private let lock = NSLock(); private var reads = 0
        init(_ inner: MemoryTypedPort, after: @escaping @Sendable (Int) throws -> Void) { self.inner = inner; self.after = after }
        func scopes() async throws -> [ScopeRecord] { try await inner.scopes() }
        func channels(scopeId: String) async throws -> [ChannelRecord] { try await inner.channels(scopeId: scopeId) }
        func members() async throws -> [MemberRecord] { try await inner.members() }
        func createScope(name: String, description: String) async throws -> ScopeRecord { try await inner.createScope(name: name, description: description) }
        func createChannel(scopeId: String, name: String, description: String, metadata: CoreJSON, grants: [String: Set<String>]) async throws -> ChannelRecord { try await inner.createChannel(scopeId: scopeId, name: name, description: description, metadata: metadata, grants: grants) }
        func grants(channelId: String) async throws -> [ChannelGrantBundle] { try await inner.grants(channelId: channelId) }
        func replaceGrant(channelId: String, actorId: String, permissions: Set<String>) async throws { try await inner.replaceGrant(channelId: channelId, actorId: actorId, permissions: permissions) }
        func removeGrant(channelId: String, actorId: String) async throws { try await inner.removeGrant(channelId: channelId, actorId: actorId) }
        func readChannel(channelId: String) async throws -> VersionedChannel? {
            let read = try await inner.readChannel(channelId: channelId)
            let n = lock.withLock { reads += 1; return reads }
            try after(n); return read
        }
        func saveContextPromptIfUnchanged(channel: ChannelRecord, prompt: String) async throws -> ChannelRecord { try await inner.saveContextPromptIfUnchanged(channel: channel, prompt: prompt) }
    }

    func testAPromptSavedBetweenTheReadAndTheWriteIsNotOverwritten() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        let old = try await emptyLegacy(port)
        let racing = ReadHook(port) { n in if n == 1 { try port.editElsewhere(old.id, prompt: "Edited elsewhere") } }
        let s = TypedInboxSpace(port: racing, viewerNpub: me.npub, owner: pkg.ownerPermissions, chiefOfStaff: pkg.chiefOfStaffPermissions)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(port.versionConflicts, 1)
        XCTAssertEqual(prompt(channel), "Edited elsewhere"); XCTAssertFalse(port.writes.contains("prompt"))
    }

    func testAnUnrelatedEditBetweenTheReadAndTheWriteIsRetriedAgainstTheNewVersionAndStillFillsTheEmptyDefault() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        let old = try await emptyLegacy(port)
        let racing = ReadHook(port) { n in if n == 1 { try port.editElsewhere(old.id, prompt: nil) } }   // a rename: version moves, prompt stays empty
        let s = TypedInboxSpace(port: racing, viewerNpub: me.npub, owner: pkg.ownerPermissions, chiefOfStaff: pkg.chiefOfStaffPermissions)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(port.versionConflicts, 1); XCTAssertEqual(prompt(channel), try TypedInboxChannelDefaults.bundled())
        XCTAssertEqual(port.writes.filter { $0 == "prompt" }.count, 1)
    }

    func testATowerWithoutConditionalPatchIsNeverWrittenUnconditionally() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); port.conditionalPatch = false
        _ = try await emptyLegacy(port)
        guard case .ready(let channel, _) = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(prompt(channel), ""); XCTAssertFalse(port.writes.contains("prompt"))
    }

    func testRepeatedConflictsGiveUpAfterBoundedAttemptsWithoutWriting() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        let old = try await emptyLegacy(port)
        let churn = ReadHook(port) { _ in try port.editElsewhere(old.id, prompt: nil) }
        let s = TypedInboxSpace(port: churn, viewerNpub: me.npub, owner: pkg.ownerPermissions, chiefOfStaff: pkg.chiefOfStaffPermissions)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(port.versionConflicts, 3); XCTAssertEqual(prompt(channel), ""); XCTAssertFalse(port.writes.contains("prompt"))
    }

    func testTheBundledDefaultsFitTowersLimitAndMatchTheReviewedAutopilotDocument() throws {
        let text = try TypedInboxChannelDefaults.bundled()
        XCTAssertLessThanOrEqual(text.count, TypedInboxChannelDefaults.maxCharacters)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "inbox-channel-defaults", withExtension: "md"))
        XCTAssertEqual(SHA256Hex.of(try Data(contentsOf: url)), "bfce448f2b0d506a0ea665908a5195da3ccaf0a76c675a3c551ad26b4c8b929d")
        XCTAssertTrue(text.contains("45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab"))
    }

    func testMemberHandoffFailsClosedAndResumesWithoutRegranting() async throws {
        let port = MemoryTypedPort(members: [me, ann], creator: me)
        let manager = space(port)
        _ = try await manager.ensure(cosNpub: nil)
        let member = TypedInboxSpace(port: port, viewerNpub: ann.npub, owner: pkg.ownerPermissions, chiefOfStaff: pkg.chiefOfStaffPermissions)
        port.failGrants = true
        do {
            try await manager.prepareMemberInbox(workspace: TypedWorld.ws, recipient: ann.npub)
            XCTFail("Expected interrupted setup")
        } catch TowerError.http(403, _, _) {}
        port.failGrants = false
        let count = port.writes.count
        guard case .unsafe = try await member.ensure(cosNpub: nil) else { return XCTFail() }
        XCTAssertEqual(port.writes.count, count)
        try await manager.prepareMemberInbox(workspace: TypedWorld.ws, recipient: ann.npub)
        XCTAssertEqual(Array(port.writes.dropFirst(count)), ["remove:" + me.actorId])
        guard case .ready(let channel, _) = try await member.ensure(cosNpub: nil) else { return XCTFail() }
        XCTAssertEqual(port.grantsFor(channel.id), [ann.actorId: pkg.ownerPermissions])
        XCTAssertEqual(port.channelList.count, 2)
        XCTAssertEqual(port.scopeList.count, 1)
        XCTAssertNotEqual(channel.name, port.channelList.first?.name)
    }

    func testScopeAndChannelStagesDistinguishWrites() {
        for resource in ["scope", "channel"] {
            let path = "/workspaces/test/" + resource + "s"
            XCTAssertEqual(TowerClient.stage(path), resource + " list")
            XCTAssertEqual(TowerClient.stage(path, method: "POST"), resource + " creation")
        }
    }

    func testProvisioningCreatesAPrivateChannelWhoseGrantsAreExactlyTheReviewedOnes() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me)
        guard case .ready(let channel, let cos) = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        let g = port.grantsFor(channel.id)
        XCTAssertEqual(g[me.actorId], pkg.ownerPermissions); XCTAssertEqual(g[rick.actorId], pkg.chiefOfStaffPermissions)
        XCTAssertEqual(Set(g.keys), [me.actorId, rick.actorId])
        XCTAssertFalse(g[me.actorId]!.contains("comment.create"))
        XCTAssertTrue(g[rick.actorId]!.isDisjoint(with: ["channel.write", "channel.manage", "channel.grants.manage"]))
        XCTAssertEqual(cos, rick.actorId)
    }

    func testEnsureIsIdempotentAndNeverCreatesASecondChannelOrScope() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); let s = space(port)
        _ = try await s.ensure(cosNpub: rick.npub); let writes = port.writes.count
        _ = try await s.ensure(cosNpub: rick.npub); _ = try await s.ensure(cosNpub: rick.npub)
        XCTAssertEqual(port.channelList.count, 1); XCTAssertEqual(port.scopeList.count, 1); XCTAssertEqual(port.writes.count, writes)
    }

    func testReassignmentRemovesTheOldAgentAndGrantsOnlyTheNewOne() async throws {
        let port = MemoryTypedPort(members: [me, rick, bob], creator: me); let s = space(port)
        _ = try await s.ensure(cosNpub: rick.npub)
        guard case .ready(let channel, let cos) = try await s.ensure(cosNpub: bob.npub) else { return XCTFail() }
        XCTAssertNil(port.grantsFor(channel.id)[rick.actorId]); XCTAssertEqual(port.grantsFor(channel.id)[bob.actorId], pkg.chiefOfStaffPermissions); XCTAssertEqual(cos, bob.actorId)
        guard case .ready(_, let none) = try await s.ensure(cosNpub: nil) else { return XCTFail() }
        XCTAssertNil(none); XCTAssertEqual(Set(port.grantsFor(channel.id).keys), [me.actorId])
    }

    func testAChannelSharedWithAnotherPersonOrAGroupIsRefusedAndNotRepaired() async throws {
        let shared = MemoryTypedPort(members: [me, rick, ann], creator: me); shared.foreign = [ann.actorId: ["channel.read"]]
        guard case .unsafe = try await space(shared).ensure(cosNpub: rick.npub) else { return XCTFail("a third person must be refused") }
        XCTAssertTrue(shared.writes.allSatisfy { !$0.contains(ann.actorId) })
        let grouped = MemoryTypedPort(members: [me, rick], creator: me); grouped.groupGrant = true
        guard case .unsafe = try await space(grouped).ensure(cosNpub: rick.npub) else { return XCTFail("a group must be refused") }
    }

    func testAnAgentHoldingAHumanVerbOrOnlyTheOldTwoPermissionsIsNotUsedUntilRepaired() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); let s = space(port)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        port.setGrant(channel.id, rick.actorId, ["channel.read", "channel.write", "comment.create"])
        guard case .unsafe = try await s.resolve() else { return XCTFail("widened agent grant must be refused") }
        port.setGrant(channel.id, rick.actorId, ["channel.read", "comment.create"])   // the superseded two-permission bundle
        guard case .unsafe = try await s.resolve() else { return XCTFail("the two-permission bundle must be refused") }
        guard case .ready = try await s.ensure(cosNpub: rick.npub) else { return XCTFail("repair restores the reviewed bundle") }
        XCTAssertEqual(port.grantsFor(channel.id)[rick.actorId], pkg.chiefOfStaffPermissions)
    }

    func testAnOwnerGrantThatIsNotTheReviewedOneIsRefusedUntilTheOwnerRepairsIt() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); let s = space(port)
        guard case .ready(let channel, _) = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        port.setGrant(channel.id, me.actorId, TypedWorld.creatorDefault)   // the creator default includes comment.create
        guard case .unsafe = try await s.resolve() else { return XCTFail("an owner who can forge proposals must be refused") }
        guard case .ready = try await s.ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(port.grantsFor(channel.id)[me.actorId], pkg.ownerPermissions)
    }

    func testAChannelMerelyNamedInboxOrOwnedBySomeoneElseIsNeverAdopted() async throws {
        let port = MemoryTypedPort(members: [me, rick, ann], creator: ann)
        let scope = try await port.createScope(name: "Inbox", description: "")
        _ = try await port.createChannel(scopeId: scope.id, name: "Inbox", description: "", metadata: TypedInboxSpace.channelMetadata(owner: ann.npub), grants: [:])
        _ = try await port.createChannel(scopeId: scope.id, name: "Inbox", description: "", metadata: .object(["system_key": .string("other")]), grants: [:])
        guard case .needsProvision = try await space(port).resolve() else { return XCTFail() }
    }

    func testAScopeNamedInboxThatThisPersonCannotSeeDoesNotBlockProvisioning() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); port.hiddenScopeNames = ["Inbox"]
        guard case .ready(let channel, _) = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertTrue(port.scopeList.first!.name.hasPrefix("Inbox ("))
        XCTAssertTrue(TypedInboxSpace.isInboxScope(port.scopeList[0])); XCTAssertEqual(channel.scopeId, port.scopeList[0].id)
        guard case .ready = try await space(port).ensure(cosNpub: rick.npub) else { return XCTFail() }
        XCTAssertEqual(port.scopeList.count, 1); XCTAssertEqual(port.channelList.count, 1)
    }

    func testUnreadableGrantsFailClosedAndNothingIsAssumed() async throws {
        let port = MemoryTypedPort(members: [me, rick], creator: me); let s = space(port)
        _ = try await s.ensure(cosNpub: rick.npub)
        port.failGrants = true
        guard case .unsafe = try await s.resolve() else { return XCTFail("an unreadable grant list is never treated as empty") }
    }

    func testChiefOfStaffMustBeAnAgentOfTheWorkspaceAndThePersonAMember() async throws {
        let port = MemoryTypedPort(members: [me, ann], creator: me)
        guard case .unsafe = try await space(port).ensure(cosNpub: ann.npub) else { return XCTFail("a human is not a Chief of Staff") }
        XCTAssertTrue(port.channelList.isEmpty)
        let stranger = MemoryTypedPort(members: [rick], creator: rick)
        guard case .unsafe = try await space(stranger).ensure(cosNpub: rick.npub) else { return XCTFail("a non-member cannot provision") }
    }

    func testInboxChannelsAreRecognisedByMarkerForDeckExclusion() async throws {
        let port = MemoryTypedPort(members: [me, rick, ann], creator: ann)
        let scope = try await port.createScope(name: "Anything", description: "")
        let others = try await port.createChannel(scopeId: scope.id, name: "x", description: "", metadata: TypedInboxSpace.channelMetadata(owner: ann.npub), grants: [:])
        let plain = try await port.createChannel(scopeId: scope.id, name: "general", description: "", metadata: .object([:]), grants: [:])
        XCTAssertTrue(TypedInboxSpace.isAnyInboxChannel(others)); XCTAssertFalse(TypedInboxSpace.isAnyInboxChannel(plain))
    }
}
