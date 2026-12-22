import Foundation
import XCTest
@testable import AmbulandoLocalAgent

final class LocalAgentProfileTests: XCTestCase {
    func testKindZeroEditPreservesOtherMetadataAndIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try LocalAgentDatabase(path: root.appendingPathComponent("test.sqlite").path)
        let secrets = InMemorySecretStore()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: secrets)
        let oldContent = #"{"name":"Old","displayName":"Old label","picture":"https://example.com/old.png","nip05":"old@example.com","extra":{"enabled":true}}"#
        var profile = LocalAgentProfile(content: oldContent)
        profile.name = "Socrates"
        profile.displayName = "Desk agent"
        profile.about = "Works on this Mac"
        profile.picture = ""
        let content = try profile.merging(into: oldContent)
        let metadata = try XCTUnwrap(LocalAgentProfile.metadata(content))
        XCTAssertEqual(metadata["displayName"] as? String, "Desk agent")
        XCTAssertEqual(metadata["display_name"] as? String, "Desk agent")
        XCTAssertEqual(metadata["nip05"] as? String, "old@example.com")
        XCTAssertEqual((metadata["extra"] as? [String: Bool])?["enabled"], true)
        XCTAssertNil(metadata["picture"])
        let event = try identity.signProfile(content: content, createdAt: 1_800_000_000)
        XCTAssertEqual(event.kind, 0)
        XCTAssertEqual(event.pubkey, identity.publicKeyHex)
        XCTAssertTrue(NostrSerialization.verify(event))
        try database.saveJSON(event, key: "nostr_profile_event")

        let reopened = try LocalAgentDatabase(path: root.appendingPathComponent("test.sqlite").path)
        let reopenedIdentity = try LocalAgentIdentity.loadOrCreate(existingNpub: identity.npub, secretStore: secrets)
        XCTAssertEqual(reopenedIdentity.npub, identity.npub)
        XCTAssertEqual(try reopened.loadJSON(NostrEvent.self, key: "nostr_profile_event"), event)
        XCTAssertEqual(LocalAgentProfile(content: event.content), profile)
    }

    func testManagedDefaultPreservesStoredBYOChoice() throws {
        let database = try LocalAgentDatabase(path: ":memory:")
        XCTAssertEqual(try database.providerConfig(), .managedDefault)
        let byo = ProviderConfiguration(mode: .byoOpenRouter, modelId: "custom/model")
        try database.setProviderConfig(byo)
        XCTAssertEqual(try database.providerConfig(), byo)
    }

    func testLegacyOpenRouterKeyKeepsOpenRouterWithoutStoredConfiguration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let oldEngine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        try secrets.upsert(service: KeychainLocalAgentSecretStore.providerService, account: oldEngine.providerAccount,
                           data: Data("fixture-provider-key".utf8))
        let reopened = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        XCTAssertEqual(try reopened.db.providerConfig().mode, .byoOpenRouter)
    }

    func testOpeningLegacyHelperStatePreservesBindingAndStopWithProfileIPC() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let secrets = InMemorySecretStore()
        let legacyIdentity = try LocalAgentIdentity.loadOrCreate(secretStore: secrets)
        let legacyDB = try LocalAgentDatabase(path: root.appendingPathComponent("local-agent.sqlite").path)
        let provider = ProviderConfiguration(mode: .byoCLISDK, cliKind: .codex)
        let binding = WorkspaceEnrollmentBinding(origin: "https://example.com", workspaceId: UUID().uuidString.lowercased(),
                                                 appNpub: legacyIdentity.npub, agentNpub: legacyIdentity.npub,
                                                 subscriptionId: UUID().uuidString.lowercased(), cursor: "fixture-cursor")
        try legacyDB.setSetting("agent_npub", value: legacyIdentity.npub)
        try legacyDB.setProviderConfig(provider)
        try legacyDB.setDesiredState(.stopped)
        try legacyDB.saveBinding(binding)

        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        await engine.boot(installSystemObservers: false, sweepOrphans: false)
        let server = try HostControlServer(engine: engine, descriptorURL: root.appendingPathComponent("endpoint.json"))
        let descriptor = try await server.start()
        defer { server.stop() }
        let client = LocalAgentHostClient(descriptor: descriptor)
        let state = try await client.state()
        XCTAssertEqual(state.health.version, LocalAgentHostEngine.hostVersion)
        XCTAssertEqual(state.health.agentNpub, legacyIdentity.npub)
        XCTAssertEqual(state.health.desiredState, .stopped)
        XCTAssertEqual(state.health.connectionState, .stopped)
        XCTAssertEqual(state.provider, provider)
        XCTAssertEqual(state.bindings, [binding])

        let profile = LocalAgentProfile(name: "Existing agent", about: "Same Mac identity")
        let event = try engine.identity.signProfile(content: profile.merging(into: "{}"), createdAt: 1_800_000_000)
        try engine.db.saveJSON(event, key: "nostr_profile_event")
        let readback = try await client.profile()
        XCTAssertEqual(readback, profile)
        XCTAssertEqual(event.pubkey, legacyIdentity.publicKeyHex)
        await engine.shutdown()
    }
}

extension LocalAgentProfileTests {
    func testPrivateSettingsOwnershipConflictAndReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let agent = engine.identity.publicKeyHex
        let owner = String(repeating: "1", count: 64)
        func command(_ edit: AgentSettings? = nil, link: Bool = false) -> SettingsCommand {
            SettingsCommand(owner: owner, origin: "https://a.test", agent: agent, link: link, edit: edit)
        }
        let unbound = try await engine.accountSettings(command())
        XCTAssertNil(unbound)
        let first = try await engine.accountSettings(command(link: true))
        var edit = try XCTUnwrap(first)
        edit.name = "Ada"
        edit.instructions = "Ask before writing"
        edit.request = UUID().uuidString
        edit.status = "pending"
        edit.revision = 1
        let applied = try await engine.accountSettings(command(edit))
        XCTAssertEqual(applied?.status, "applied")
        let reopened = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let stored = try XCTUnwrap(engine.db.loadJSON(Data.self, key: "account-settings-v1"))
        XCTAssertNil(stored.range(of: Data(edit.instructions.utf8)))
        let replay = try await reopened.accountSettings(command(edit))
        XCTAssertEqual(replay?.base, applied?.base)
        XCTAssertEqual(replay?.instructions, edit.instructions)
        let local = try engine.identity.signProfile(content: "{\"name\":\"Local\"}", createdAt: 123)
        try engine.db.saveJSON(local, key: "nostr_profile_event")
        edit.base = try XCTUnwrap(applied?.base)
        edit.request = UUID().uuidString
        edit.revision = 2
        let conflict = try await engine.accountSettings(command(edit))
        XCTAssertEqual(conflict?.status, "conflict")
        XCTAssertEqual(conflict?.name, "Local")
        XCTAssertEqual(conflict?.request, edit.request)
        for (key, service) in [(String(repeating: "2", count: 64), "https://a.test"), (owner,"https://b.test")] {
            do {
                _ = try await engine.accountSettings(.init(owner: key, origin: service, agent: agent, link: true, edit: edit))
                XCTFail("Unexpected rebinding")
            } catch {}
        }
    }
}

extension LocalAgentProfileTests {
    func testScopedAccountIPC() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("homes"), secretStore: InMemorySecretStore())
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let server = try HostControlServer(registry: registry, descriptorURL: root.appendingPathComponent("endpoint.json"))
        let client = try await LocalAgentHostClient(descriptor: server.start())
        defer { server.stop() }
        let rows = try await client.agents()
        let row = try XCTUnwrap(rows.first)
        let agent = try XCTUnwrap(NostrKeys.publicKeyHex(npub: row.agentNpub))
        let scoped = client.scoped(to: row.id)
        let other = try await client.createAgent(name: "Second", baseFolder: nil)
        let hash = String(repeating: "a", count: 64)
        let second = client.scoped(to: other.id)
        let token = try await second.avatarAuthorization(npub: other.agentNpub, hash: hash)
        XCTAssertEqual(token.pubkey, NostrKeys.publicKeyHex(npub: other.agentNpub))
        do {
            _ = try await scoped.avatarAuthorization(npub: other.agentNpub, hash: hash)
            XCTFail("Wrong agent signed")
        } catch {}
        let owner = String(repeating: "2", count: 64)
        let origin = "https://service.test"
        let unbound = try await scoped.accountSettings(owner: owner, origin: origin, agent: agent)
        XCTAssertNil(unbound)
        let linked = try await scoped.accountSettings(owner: owner, origin: origin, agent: agent, link: true)
        var edit = try XCTUnwrap(linked)
        edit.revision = 1
        edit.name = "Updated"
        edit.instructions = "Be precise"
        edit.status = "pending"
        edit.request = UUID().uuidString
        for namespace in ["v1", "v2"] {
            do {
                _ = try await scoped.accountSettings(owner: owner, origin: origin, agent: agent, edit: edit, namespace: namespace)
                XCTFail("Unsigned legacy edits must not cross production IPC")
            } catch {}
        }
        let profile = try await scoped.profile()
        XCTAssertNotEqual(profile?.name, edit.name)
        let current = try await scoped.accountSettings(owner: owner, origin: origin, agent: agent)
        XCTAssertEqual(current?.base, linked?.base)
        await registry.shutdownAll()
    }
}

extension LocalAgentProfileTests {
    /// v1 `e_` and v2 `p_` slots each start at revision 1. A helper that already applied
    /// v1 revision 5 must still apply v2 revision 1, and must not apply later v1 edits.
    func testV2RevisionNamespaceAndLegacyGate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore())
        let agent = engine.identity.publicKeyHex
        let owner = String(repeating: "3", count: 64)
        func command(_ edit: AgentSettings? = nil, link: Bool = false, _ namespace: String? = nil) -> SettingsCommand {
            SettingsCommand(owner: owner, origin: "https://a.test", agent: agent, link: link, edit: edit, namespace: namespace)
        }
        func run(_ value: SettingsCommand) async throws -> AgentSettings {
            let result = try await engine.accountSettings(value)
            return try XCTUnwrap(result)
        }
        let linked = try await run(command(link: true))
        XCTAssertEqual(linked.profileRevision, 0)
        XCTAssertEqual(linked.migrated, false)
        var legacy = linked
        legacy.name = "Legacy"
        legacy.status = "pending"
        legacy.request = UUID().uuidString
        legacy.revision = 5
        let v1 = try await run(command(legacy))
        XCTAssertEqual(v1.status, "applied")
        XCTAssertEqual(v1.revision, 5)

        let read = try await run(command(nil, link: false, "v2"))
        XCTAssertEqual(read.revision, 0)
        XCTAssertEqual(read.migrated, true)
        XCTAssertEqual(read.base, v1.base)
        var desired = read
        desired.name = "Unified"
        desired.instructions = "Private v2"
        desired.status = "pending"
        desired.request = UUID().uuidString
        desired.revision = 1
        let applied = try await run(command(desired, link: false, "v2"))
        XCTAssertEqual(applied.status, "applied")
        XCTAssertEqual(applied.request, desired.request)
        XCTAssertEqual(applied.name, "Unified")
        XCTAssertEqual(applied.revision, 1)

        // An old Mac client keeps writing v1 with its own base. It is receipted, never applied.
        var late = legacy
        late.base = applied.base
        late.name = "Old client"
        late.request = UUID().uuidString
        late.revision = 6
        let gated = try await run(command(late))
        XCTAssertEqual(gated.status, "rejected")
        XCTAssertEqual(gated.request, late.request)
        XCTAssertEqual(gated.name, "Unified")
        let after = try await run(command(nil, link: false, "v2"))
        XCTAssertEqual(after.request, desired.request)
        XCTAssertEqual(after.status, "applied")
        XCTAssertEqual(after.base, applied.base)

        // Stale v2 base conflicts and keeps host settings; replay of an earlier revision is ignored.
        var stale = desired
        stale.base = read.base
        stale.request = UUID().uuidString
        stale.revision = 2
        let conflict = try await run(command(stale, link: false, "v2"))
        XCTAssertEqual(conflict.status, "conflict")
        XCTAssertEqual(conflict.instructions, "Private v2")
        let replay = try await run(command(desired, link: false, "v2"))
        XCTAssertEqual(replay.request, stale.request)
        do {
            _ = try await engine.accountSettings(command(nil, link: false, "v3"))
            XCTFail("Unknown namespace accepted")
        } catch {}
    }
}

import CryptoKit

extension LocalAgentProfileTests {
    /// A receipt sealed by build 270 (no v2 fields) keeps its v1 revision and gains a zero v2 counter.
    func testLegacyReceiptUpgradesWithoutReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let agent = engine.identity.publicKeyHex
        let owner = String(repeating: "4", count: 64)
        let key = SymmetricKey(size: .bits256)
        try secrets.insert(service: LocalAgentHostEngine.receiptService, account: agent, data: key.withUnsafeBytes { Data($0) })
        let legacy = #"{"owner":"\#(owner)","origin":"https:\/\/a.test","agent":"\#(agent)","instructions":"Keep","generation":"\#(UUID().uuidString)","revision":7,"request":"\#(UUID().uuidString)","status":"applied"}"#
        let sealed = try AES.GCM.seal(Data(legacy.utf8), using: key, authenticating: Data(agent.utf8)).combined
        try engine.db.saveJSON(XCTUnwrap(sealed), key: "account-settings-v1")
        let v1 = try await engine.accountSettings(.init(owner: owner, origin: "https://a.test", agent: agent, link: false, edit: nil))
        XCTAssertEqual(v1?.revision, 7)
        XCTAssertEqual(v1?.instructions, "Keep")
        XCTAssertEqual(v1?.profileRevision, 0)
        XCTAssertEqual(v1?.migrated, false)
    }
}
