import XCTest
import AmbulandoSyncCrypto
@testable import AmbulandoLocalAgent

final class ManagementWireTests: XCTestCase {
    func testDefaultDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "Read the tests".write(to: project.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore())
        let grant = FolderGrant(path: project.path, mode: .readWrite)
        try await engine.setFolderGrants([grant])
        try await engine.setDefaultDirectory(grant.canonicalPath)
        let context = try await engine.sessionContext("hello", explicitWorkDir: nil, folders: [grant])
        XCTAssertEqual(context.0, grant.canonicalPath)
        XCTAssertTrue(context.1.contains("Read the tests"))
        do {
            _ = try await engine.sessionContext("hello", explicitWorkDir: nil, folders: [])
            XCTFail("Revoked grant accepted")
        } catch {}
    }

    func testAndroidVector() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/fixtures/agents/ambulando-agents-v3.json")
        let events = try JSONDecoder().decode([String: NostrEvent].self, from: Data(contentsOf: url))
        let event = try XCTUnwrap(events["command"])
        XCTAssertTrue(NostrSerialization.verify(event))
        let target = ManagementProfile.Target(origin: "https://agents.invalid", owner: event.pubkey,
            host: String(repeating: "a", count: 64), agent: "4d4b6cd1361032ca9bd2aeb9d900aa4d45d9ead80ac9423374c451a7254d0766",
            workspace: "11111111-1111-4111-8111-111111111111", app: "npub1fixture")
        let edit = try ManagementProfile.parse(event.content, target: target, revision: 2, snapshot: false)
        XCTAssertEqual(try edit.content(), event.content)
        for (key, proof) in events {
            let snapshot = !["command","control"].contains(key)
            XCTAssertEqual(proof.pubkey, snapshot ? target.agent : target.owner)
            XCTAssertTrue(NostrSerialization.verify(proof))
            let parsed = try ManagementProfile.parse(proof.content, target: target, revision: key == "snapshot" ? 1 : 2,
                                                     snapshot: snapshot, controls: ["control","runtime"].contains(key))
            XCTAssertEqual(try parsed.content(), proof.content)
            let changed = NostrEvent(id: proof.id, pubkey: proof.pubkey, created_at: proof.created_at, kind: proof.kind,
                                     tags: proof.tags, content: proof.content + " ", sig: proof.sig)
            XCTAssertFalse(NostrSerialization.verify(changed))
        }
        XCTAssertThrowsError(try ManagementProfile.parse(event.content, target: target, revision: 3, snapshot: false))
        for value in [target.origin, target.owner, target.host, target.agent, target.workspace, target.app] {
            XCTAssertThrowsError(try ManagementProfile.parse(event.content.replacingOccurrences(of: value, with: "wrong"),
                                                              target: target, revision: 2, snapshot: false))
        }
    }

    func testOwnerRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: store)
        let secret = Data(repeating: 1, count: 32)
        let owner = try NostrSerialization.sign(template: .init(kind: 1, tags: [], content: ""), secretScalar: secret).pubkey
        let agent = engine.identity.publicKeyHex
        let target = ManagementProfile.Target(origin: "https://agents.invalid", owner: owner, host: SHA256Hex.of("fixture"),
                                               agent: agent, workspace: "workspace", app: "app")
        try engine.db.saveBinding(.init(origin: target.origin, workspaceId: target.workspace, appNpub: target.app,
            agentNpub: engine.identity.npub, trustedAuthors: [try XCTUnwrap(NostrKeys.npub(publicKeyHex: owner))]))
        let link = SettingsCommand(owner: owner, origin: target.origin, agent: agent, link: false, edit: nil)
        let initial = try await engine.accountSettings(link)
        let edit = ManagementProfile(target: target, revision: 1, base: try XCTUnwrap(initial).base,
            request: UUID().uuidString.lowercased(), status: "pending", name: "Ada", displayName: "Agent",
            about: "Hello", instructions: "Fixture", picture: "https://agents.invalid/test.png")
        func command(_ key: Data, age: Int64 = 0) throws -> ManagementCommand {
            let proof = try NostrSerialization.sign(template: .init(kind: ManagementProfile.kind, tags: ManagementProfile.tags,
                content: edit.content(), createdAt: Int64(Date().timeIntervalSince1970) - age), secretScalar: key)
            return ManagementCommand(workspace: target.workspace, app: target.app, snapshotRevision: 2, editRevision: 1, event: proof)
        }
        let valid = try command(secret)
        for (input, device) in [(valid,"wrong"),(try command(Data(repeating: 2,count: 32)),"fixture"),
                                (try command(secret, age: 90000),"fixture")] {
            do { _ = try await engine.management(input, device: device); XCTFail("invalid accepted") } catch {}
        }
        let result = try await engine.management(valid, device: "fixture")
        XCTAssertTrue(NostrSerialization.verify(result))
        XCTAssertEqual(result.pubkey, agent)
        let snapshot = try ManagementProfile.parse(result.content, target: target, revision: 2, snapshot: true)
        XCTAssertEqual(snapshot.status, "applied")
        XCTAssertEqual(snapshot.picture, edit.picture)
        XCTAssertEqual(snapshot.request, edit.request)
        let paths = PiDurablePaths(nodeExecutable: root.appendingPathComponent("node"),
                                   workerScript: root.appendingPathComponent("worker"), hostPrivateRoot: root)
        let reopened = try LocalAgentHostEngine(privateRoot: root, secretStore: store, piPaths: paths)
        do { _ = try await reopened.management(valid, device: "fixture"); XCTFail("replay accepted") } catch {}
        // Recover a committed edit after interruption before the private snapshot PUT.
        let recovery = ManagementCommand(workspace: target.workspace, app: target.app,
                                         snapshotRevision: 3, editRevision: 0, event: nil)
        let proof = try await reopened.management(recovery, device: "fixture")
        XCTAssertTrue(NostrSerialization.verify(proof))
        XCTAssertEqual(proof.pubkey, agent)
        let recovered = try ManagementProfile.parse(proof.content, target: target, revision: 3, snapshot: true)
        XCTAssertEqual(recovered.request, edit.request)
        XCTAssertEqual(recovered.status, "applied")
        XCTAssertNotEqual(recovered.base, edit.base)
        XCTAssertEqual(recovered.base, snapshot.base)
        XCTAssertEqual(recovered.name, edit.name)
        XCTAssertEqual(recovered.displayName, edit.displayName)
        XCTAssertEqual(recovered.about, edit.about)
        XCTAssertEqual(recovered.instructions, edit.instructions)
        XCTAssertEqual(recovered.picture, edit.picture)
        let stored = try await reopened.accountSettings(link)
        XCTAssertEqual(stored?.instructions, edit.instructions)
        XCTAssertEqual(stored?.name, edit.name)
        let read = ManagementCommand(workspace: target.workspace, app: target.app, snapshotRevision: 1, editRevision: 0, event: nil, controls: true)
        let live = try await reopened.management(read, device: "fixture")
        let runtime = try ManagementProfile.parse(live.content, target: target, revision: 1, snapshot: true, controls: true)
        XCTAssertEqual(runtime.runtime?.enrolled, 1)
        XCTAssertFalse(live.content.contains("Fixture"))
        func control(_ edit: ManagementProfile, verified: String? = nil, age: Int64 = 0, home: Bool = false) throws -> ManagementCommand {
            let proof = try NostrSerialization.sign(template: .init(kind: ManagementProfile.kind, tags: home ? ManagementProfile.homeTags : ManagementProfile.tags,
                content: edit.content(), createdAt: Int64(Date().timeIntervalSince1970) - age), secretScalar: secret)
            return ManagementCommand(workspace: target.workspace, app: target.app, snapshotRevision: edit.revision + 1,
                editRevision: edit.revision, event: proof, controls: true, verifiedMember: verified)
        }
        let off = try control(runtime.command(.internet, argument: "off", subject: "", sequence: 1))
        let receipt = try await reopened.management(off, device: "fixture")
        XCTAssertTrue(NostrSerialization.verify(receipt))
        let current = try ManagementProfile.parse(receipt.content, target: target, revision: 2, snapshot: true, controls: true)
        XCTAssertEqual(current.status, "applied")
        XCTAssertEqual(current.runtime?.internet, "off")
        do { _ = try await reopened.management(off, device: "fixture"); XCTFail("control replay accepted") } catch {}
        let stale = try control(runtime.command(.internet, argument: "always", subject: "", sequence: 2))
        let conflict = try await reopened.management(stale, device: "fixture")
        XCTAssertEqual(try ManagementProfile.parse(conflict.content, target: target, revision: 3, snapshot: true, controls: true).status, "conflict")
        XCTAssertFalse(try reopened.db.internetGrant().isCurrentlyAllowed())
        let stop = try control(current.command(.stop, argument: "", subject: "", sequence: 3))
        let stopped = try await reopened.management(stop, device: "fixture")
        XCTAssertEqual(try ManagementProfile.parse(stopped.content, target: target, revision: 4, snapshot: true, controls: true).runtime?.desired, "stopped")
        XCTAssertEqual(try reopened.db.desiredState(), .stopped)
        let source = try ManagementProfile.parse(stopped.content, target: target, revision: 4, snapshot: true, controls: true)
        let member = try XCTUnwrap(NostrKeys.npub(publicKeyHex: NostrSerialization.sign(
            template: .init(kind: 1, tags: [], content: ""), secretScalar: Data(repeating: 3, count: 32)).pubkey))
        let unverified = try control(source.command(.addAuthor, argument: member, subject: "", sequence: 4))
        let refused = try await reopened.management(unverified, device: "fixture")
        XCTAssertEqual(try ManagementProfile.parse(refused.content, target: target, revision: 5, snapshot: true, controls: true).status, "rejected")
        var grantEdit = source.command(.addAuthor, argument: member, subject: "", sequence: 5)
        let expired = try control(grantEdit, verified: member, age: 90000)
        do { _ = try await reopened.management(expired, device: "fixture"); XCTFail("Expired legacy edit") } catch {}
        grantEdit.durable = true
        let add = try control(grantEdit, verified: member, age: 90000)
        let added = try await reopened.management(add, device: "fixture")
        let granted = try ManagementProfile.parse(added.content, target: target, revision: 6, snapshot: true, controls: true)
        XCTAssertEqual(granted.runtime?.trusted.last, member)
        let remove = try control(granted.command(.removeAuthor, argument: member, subject: "", sequence: 6))
        let removed = try await reopened.management(remove, device: "fixture")
        let revoked = try ManagementProfile.parse(removed.content, target: target, revision: 7, snapshot: true, controls: true)
        XCTAssertEqual(revoked.runtime?.trusted.count, 1)
        let unsafe = try control(revoked.command(.folder, argument: "read_write", subject: "/", sequence: 7))
        let denied = try await reopened.management(unsafe, device: "fixture")
        XCTAssertEqual(try ManagementProfile.parse(denied.content, target: target, revision: 8, snapshot: true, controls: true).status, "rejected")
        XCTAssertTrue(try reopened.db.folderGrants().isEmpty)
        func submit(_ command: ManagementCommand) async throws -> ManagementProfile {
            let reply = try await reopened.management(command, device: "fixture")
            return try ManagementProfile.parse(reply.content, target: target, revision: command.snapshotRevision,
                                                snapshot: true, controls: true)
        }
        XCTAssertEqual(revoked.runtime?.workspaces, [target.workspace])
        let home = try await submit(control(revoked.command(.revokeWorkspace, argument: target.workspace, subject: "",
                                                           sequence: 8), verified: target.workspace))
        XCTAssertEqual(home.status, "rejected")
        XCTAssertNil(home.runtime?.workspaceAuthorization)
        let other = "other"
        let unauthorized = try await submit(control(home.command(.enrolWorkspace, argument: other, subject: "", sequence: 9)))
        XCTAssertNil(unauthorized.runtime?.workspaceAuthorization)
        var command = try control(unauthorized.command(.enrolWorkspace, argument: other, subject: "", sequence: 10), verified: other)
        let reserved = try await submit(command)
        XCTAssertEqual(reserved.runtime?.workspaceAuthorization, command.event?.id)
        do { _ = try await submit(command); XCTFail("Replay") } catch {}
        command.completedWorkspaceEvent = command.event?.id
        do { _ = try await submit(command); XCTFail("Unconfirmed binding") } catch {}
        let binding = WorkspaceEnrollmentBinding(origin: target.origin, workspaceId: other, appNpub: target.app,
            agentNpub: engine.identity.npub, trustedAuthors: [try XCTUnwrap(NostrKeys.npub(publicKeyHex: owner))])
        try reopened.db.saveBinding(binding)
        let applied = try await submit(command)
        XCTAssertEqual(applied.status, "applied")
        XCTAssertNil(applied.runtime?.workspaceAuthorization)
        XCTAssertEqual(applied.runtime?.workspaces, [other, target.workspace])
        var disconnect = try control(applied.command(.revokeWorkspace, argument: other, subject: "", sequence: 11), verified: other)
        let accepted = try await submit(disconnect)
        XCTAssertEqual(accepted.runtime?.workspaceAuthorization, disconnect.event?.id)
        try await reopened.revokeWorkspaceEnrollment(bindingId: binding.id)
        disconnect.completedWorkspaceEvent = disconnect.event?.id
        let disconnected = try await submit(disconnect)
        XCTAssertEqual(disconnected.status, "applied")
        XCTAssertEqual(disconnected.runtime?.workspaces, [target.workspace])
        let rejected = try await submit(control(disconnected.command(.defaultDirectory, argument: "", subject: "/", sequence: 12)))
        XCTAssertEqual(rejected.status, "rejected")
        let repo = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let grant = FolderGrant(path: repo.path, mode: .readWrite)
        try await reopened.setFolderGrants([grant])
        let fresh = try await submit(read)
        let changed = try await submit(control(fresh.command(.defaultDirectory, argument: "", subject: grant.canonicalPath, sequence: 13)))
        XCTAssertEqual(changed.status, "applied")
        XCTAssertEqual(changed.runtime?.defaultDirectory, grant.canonicalPath)
        var invalidProvider = changed.command(.provider, argument: "unknown", subject: "", sequence: 14)
        invalidProvider.durable = true
        let refusedProvider = try await submit(control(invalidProvider))
        XCTAssertEqual(refusedProvider.status, "rejected")
        XCTAssertEqual(refusedProvider.runtime?.provider, changed.runtime?.provider)
        var managed = refusedProvider.command(.provider, argument: ProviderMode.managedTinfoil.rawValue, subject: "", sequence: 15)
        XCTAssertThrowsError(try ManagementProfile.parse(managed.content(), target: target,
            revision: managed.revision, snapshot: false, controls: true))
        managed.durable = true
        let tinfoil = try await submit(control(managed))
        XCTAssertEqual(tinfoil.status, "applied")
        XCTAssertEqual(tinfoil.runtime?.provider, ProviderMode.managedTinfoil.rawValue)
        var change = tinfoil.command(.provider, argument: ProviderMode.byoOpenRouter.rawValue, subject: "", sequence: 16)
        change.durable = true
        let wrongOwner = try NostrSerialization.sign(template: .init(kind: ManagementProfile.kind,
            tags: ManagementProfile.tags, content: change.content()), secretScalar: Data(repeating: 3, count: 32))
        let unauthorizedChange = ManagementCommand(workspace: target.workspace, app: target.app,
            snapshotRevision: 17, editRevision: 16, event: wrongOwner, controls: true)
        do { _ = try await submit(unauthorizedChange); XCTFail("Wrong owner") } catch {}
        let blocked = try await submit(control(change, age: 90000))
        XCTAssertEqual(blocked.status, "rejected")
        XCTAssertEqual(blocked.runtime?.provider, ProviderMode.managedTinfoil.rawValue)
        func durableControl(_ edit: ManagementProfile) throws -> ManagementCommand {
            var value = edit
            value.durable = true
            return try control(value)
        }
        await reopened.setTestProbe { mode, token in
            guard token == "fixture-" + mode.rawValue else { throw CancellationError() }
            return ["example/numes": 65536]
        }
        func lease(_ mode: ProviderMode, _ token: String) async throws {
            try await reopened.grantRouter(.init(owner: owner, origin: target.origin, agent: agent,
                revision: 1, token: token), numes: mode == .byoNumes)
        }
        try await lease(.byoNumes, "wrong")
        let deniedKey = try await submit(durableControl(blocked.command(.provider, argument: ProviderMode.byoNumes.rawValue, subject: "", sequence: 17)))
        XCTAssertEqual(deniedKey.status, "rejected")
        try await lease(.byoNumes, "fixture-" + ProviderMode.byoNumes.rawValue)
        let numes = try await submit(durableControl(deniedKey.command(.provider, argument: ProviderMode.byoNumes.rawValue, subject: "", sequence: 18)))
        XCTAssertEqual(numes.runtime?.provider, ProviderMode.byoNumes.rawValue)
        XCTAssertEqual(numes.runtime?.model, "example/numes")
        XCTAssertEqual(try reopened.db.providerConfig().routerContext, 65536)
        try await lease(.byoOpenRouter, "fixture-" + ProviderMode.byoOpenRouter.rawValue)
        let router = try await submit(durableControl(numes.command(.provider, argument: ProviderMode.byoOpenRouter.rawValue, subject: "", sequence: 19)))
        XCTAssertFalse(try router.content().contains("fixture-byo"))
        XCTAssertEqual(router.runtime?.provider, ProviderMode.byoOpenRouter.rawValue)
        var selection = router.command(.routerModel, argument: "example/test", subject: "32768", sequence: 20)
        selection.durable = true
        let delayed = try control(selection, age: 90000)
        let updated = try await submit(delayed)
        XCTAssertEqual(updated.status, "applied")
        XCTAssertEqual(updated.runtime?.model, "example/test")
        var staleProvider = router.command(.provider, argument: ProviderMode.managedTinfoil.rawValue, subject: "", sequence: 21)
        staleProvider.durable = true
        let staleReceipt = try await submit(control(staleProvider))
        XCTAssertEqual(staleReceipt.status, "conflict")
        var path = updated.command(.cliPath, argument: "/usr/bin/true", subject: "codex", sequence: 22)
        path.durable = true
        let badPath = try await submit(control(path))
        XCTAssertEqual(badPath.status, "rejected")
        XCTAssertEqual(badPath.runtime?.provider, ProviderMode.byoOpenRouter.rawValue)
        let restarted = try LocalAgentHostEngine(privateRoot: root, secretStore: store)
        do { _ = try await restarted.management(delayed, device: "fixture"); XCTFail("Provider replay") } catch {}
        let persisted = try await restarted.stateSnapshot()
        XCTAssertEqual(persisted.provider.routerContext, 32768)
        XCTAssertEqual(persisted.provider.modelId, "example/test")
        do { _ = try await restarted.management(add, device: "fixture"); XCTFail("Replayed configuration") } catch {}
        let state = try await restarted.stateSnapshot()
        XCTAssertEqual(state.defaultDirectory, grant.canonicalPath)
        XCTAssertEqual(state.health.agentNpub, engine.identity.npub)

        // Switching to Claude keeps the router preference for later, but Claude chooses its own model.
        let executable = root.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: executable.path, withDestinationPath: "/usr/bin/true")
        try await reopened.updateClaudeToken("wrong")
        let currentCLI = try await submit(read)
        let ready = try await submit(durableControl(currentCLI.command(.ask, argument: "", subject: "", sequence: 23)))
        XCTAssertEqual(ready.runtime?.automatic, false)
        let rejectedCLI = try await submit(durableControl(ready.command(.cliPath, argument: executable.path, subject: BYOCLIKind.claudeCode.rawValue, sequence: 24)))
        XCTAssertEqual(rejectedCLI.status, "rejected")
        try await reopened.updateClaudeToken("fixture-" + ProviderMode.byoCLISDK.rawValue)
        let claude = try await submit(durableControl(rejectedCLI.command(.cliPath, argument: executable.path, subject: BYOCLIKind.claudeCode.rawValue, sequence: 25)))
        XCTAssertFalse(try claude.content().contains("fixture-byo"))
        XCTAssertEqual(claude.status, "rejected")
        XCTAssertEqual(claude.runtime?.provider, ready.runtime?.provider)
        let local = try control(claude.command(.internet, argument: "off", subject: "", sequence: 1), home: true)
        let homeResult = try await submit(local)
        XCTAssertNotEqual(homeResult.base, claude.base)
        XCTAssertEqual(homeResult.request, claude.request)
        do { _ = try await submit(local); XCTFail("Local replay") } catch {}
        let next = try await submit(control(homeResult.command(.internet, argument: "off", subject: "", sequence: 26)))
        XCTAssertEqual(next.status, "applied")
        let localRemoval = try control(next.command(.folder, argument: "remove", subject: grant.canonicalPath, sequence: 1), home: true)
        let localRemoved = try await submit(localRemoval)
        XCTAssertNil(localRemoved.runtime?.folders[grant.canonicalPath])
        XCTAssertEqual(localRemoved.request, next.request)
    }
}
