import XCTest
@testable import AmbulandoLocalAgent

final class RemoteAgentSettingsTests: XCTestCase {
    let owner = NostrKeys.npub(publicKeyHex: String(repeating: "1", count: 64))!
    let alice = NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64))!
    let bob = NostrKeys.npub(publicKeyHex: String(repeating: "3", count: 64))!
    let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"

    func snapshot(_ root: URL) async throws -> (LocalAgentStateSnapshot, String) {
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Test Mac")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let agent = try await registry.create(name: "Socrates")
        var state = try await registry.engine(id: agent.id).stateSnapshot()
        var binding = WorkspaceEnrollmentBinding(origin: "https://fixture.invalid", workspaceId: workspace, appNpub: owner, agentNpub: agent.agentNpub)
        binding.trustedAuthors = [owner, alice]
        state.bindings = [binding]
        state.installedCLIs = [.claudeCode]
        state.piRuntimeAvailable = true
        return (state, agent.baseFolder!)
    }

    func testPlansOnlyChangedSettingsThroughExistingOperationsAndKeepsTheBaseFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amb-portable-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        var (state, base) = try await snapshot(root)
        state.provider = ProviderConfiguration(mode: .byoCLISDK, cliKind: .claudeCode)
        let current = state.portable(name: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner)
        XCTAssertEqual(current.harness, "claude_code")
        XCTAssertEqual(current.modelId, "")
        XCTAssertEqual(current.instructors, [alice], "the owner stays implicit")
        XCTAssertTrue(current.folders.isEmpty, "the agent's base folder is local, not portable")
        XCTAssertEqual(try state.changes(to: current, currentName: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner), [])

        var next = current
        next.name = "Plato"
        next.internet = .hours24
        next.instructors = [bob]
        next.folders = [.init(path: "/tmp/shared", mode: .readOnly)]
        let ops = try state.changes(to: next, currentName: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner)
        XCTAssertEqual(ops.first, .name("Plato"))
        XCTAssertTrue(ops.contains(.internet(.hours24)))
        XCTAssertTrue(ops.contains(.author(alice, allow: false)))
        XCTAssertTrue(ops.contains(.author(bob, allow: true)))
        guard case let .folders(grants)? = ops.first(where: { if case .folders = $0 { return true }; return false }) else { return XCTFail() }
        XCTAssertEqual(grants.map(\.canonicalPath), [canonicalFilesystemPath(base), canonicalFilesystemPath("/tmp/shared")])
        XCTAssertEqual(grants.last?.mode, .readOnly)
        XCTAssertFalse(ops.contains { if case .provider = $0 { return true }; return false }, "same harness: no provider change")
    }

    func testRefusesInsteadOfSubstitutingOrCreatingSpendingAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amb-portable-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        var (state, base) = try await snapshot(root)
        state.provider = ProviderConfiguration(mode: .byoCLISDK, cliKind: .claudeCode)
        var next = state.portable(name: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner)
        func refusal(_ change: (inout PortableAgentSettings) -> Void, _ s: LocalAgentStateSnapshot? = nil) -> String? {
            var n = next
            change(&n)
            do { _ = try (s ?? state).changes(to: n, currentName: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner); return nil }
            catch let r as PortableSettingsRefusal { return r.reason } catch { return "\(error)" }
        }
        XCTAssertEqual(refusal { $0.harness = "codex" }, "harness_unavailable")
        XCTAssertEqual(refusal { $0.modelId = "claude-opus-5-5" }, "model_unavailable", "a CLI only runs its own default here")
        XCTAssertEqual(refusal { $0.harness = "pi"; $0.modelId = "gpt-oss-120b" }, "spending_approval_required")
        var noPi = state
        noPi.piRuntimeAvailable = false
        XCTAssertEqual(refusal({ $0.harness = "pi"; $0.modelId = "gpt-oss-120b" }, noPi), "harness_unavailable")

        // With a live managed grant, only the model changes.
        var managed = state
        managed.provider = ProviderConfiguration(mode: .managedTinfoil, modelId: "gpt-oss-120b", tinfoilGrantId: "grant")
        managed.provider.spendingGeneration = UUID()
        next.harness = "pi"
        next.modelId = "llama-4"
        let ops = try managed.changes(to: next, currentName: "Socrates", baseFolder: base, workspaceId: workspace, owner: owner)
        guard case let .provider(config)? = ops.first else { return XCTFail("\(ops)") }
        XCTAssertEqual(config.modelId, "llama-4")
        XCTAssertEqual(config.tinfoilGrantId, "grant")
        managed.provider.spendingRevoked = true
        XCTAssertEqual(refusal({ $0.harness = "pi"; $0.modelId = "llama-4" }, managed), "spending_approval_required")
    }
}
