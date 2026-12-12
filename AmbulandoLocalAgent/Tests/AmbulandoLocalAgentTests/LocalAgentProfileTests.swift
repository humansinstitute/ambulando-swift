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
        let applied = try await scoped.accountSettings(owner: owner, origin: origin, agent: agent, edit: edit)
        XCTAssertEqual(applied?.status, "applied")
        let profile = try await scoped.profile()
        XCTAssertEqual(profile?.name, edit.name)
        await registry.shutdownAll()
    }
}
