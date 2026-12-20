import XCTest
@testable import AmbulandoLocalAgent

final class RemoteAgentProvisioningTests: XCTestCase {
    private let appNpub = "npub1llwrq3rtah3rg3r2dyfyht55ek7aa0ey7z47ujju407pzfp38shqa7zcvr"

    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amb-remote-\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func home(_ workspace: String = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9") throws -> AgentHomeWorkspace {
        try AgentHomeWorkspace(origin: "https://NStack.example.invalid/", workspaceId: workspace, appNpub: appNpub)
    }

    private func request(_ id: String, name: String = "Analyst", home: AgentHomeWorkspace) -> RemoteProvisionRequest {
        RemoteProvisionRequest(definitionId: id, name: name, home: home, template: .current)
    }

    func testRetriedAndConcurrentProvisioningCreatesOneAgentAndKeepsLocalFiles() async throws {
        let root = try tempDir("idempotent")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let host = root.appendingPathComponent("host"), agents = root.appendingPathComponent("agents")
        let registry = try LocalAgentRegistry(hostRoot: host, baseParent: agents, secretStore: secrets, deviceName: "Mac mini")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let definition = "8d7a4a2a-4684-4f4e-b4d0-053138e51d06"
        let homeWorkspace = try home()

        let initial = request(definition, home: homeWorkspace)
        let retry = request(definition, name: "Renamed retry", home: homeWorkspace)
        async let a = registry.provision(initial)
        async let b = registry.provision(retry)
        let (first, second) = try await (a, b)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(first.agentNpub, second.agentNpub)
        XCTAssertEqual(first.name, "Analyst", "a retry never renames or recreates the agent")
        let all = try await registry.list()
        XCTAssertEqual(all.count, 2, "primary plus exactly one provisioned agent")

        // The template is seeded once; later provisioning never overwrites a locally edited AGENTS.md.
        let agentsFile = URL(fileURLWithPath: first.baseFolder!).appendingPathComponent("AGENTS.md")
        XCTAssertTrue(try String(contentsOf: agentsFile, encoding: .utf8).hasPrefix("# Agent instructions"))
        try "local edit".write(to: agentsFile, atomically: false, encoding: .utf8)
        _ = try await registry.provision(request(definition, home: homeWorkspace))
        XCTAssertEqual(try String(contentsOf: agentsFile, encoding: .utf8), "local edit")

        let bound = await registry.remoteAgent(definitionId: definition)
        XCTAssertEqual(bound?.id, first.id)
        XCTAssertEqual(bound?.binding.template, .current)
        XCTAssertEqual(bound?.binding.home.origin, "https://nstack.example.invalid")

        // Restart keeps the binding and identity, so a replay after restart still resolves to the same agent.
        await registry.shutdownAll()
        let again = try LocalAgentRegistry(hostRoot: host, baseParent: agents, secretStore: secrets, deviceName: "Mac mini")
        try await again.bootAll(installSystemObservers: false, sweepOrphans: false)
        let replay = try await again.provision(request(definition, home: homeWorkspace))
        XCTAssertEqual(replay.id, first.id)
        XCTAssertEqual(replay.agentNpub, first.agentNpub)
        let afterRestart = try await again.list()
        XCTAssertEqual(afterRestart.count, 2)
        await again.shutdownAll()
    }

    func testDefinitionBoundToAnotherHomeOrUnknownTemplateIsRefused() async throws {
        let root = try tempDir("refusals")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Mac mini")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let definition = "11111111-2222-4333-8444-555555555555"
        _ = try await registry.provision(request(definition, home: try home()))
        let other = try home("0617d526-88dc-4dc2-9876-08349ab60eca")
        do { _ = try await registry.provision(request(definition, home: other)); XCTFail("rebinding must fail") } catch {}

        let unknown = RemoteProvisionRequest(definitionId: "22222222-2222-4333-8444-555555555555", name: "Other",
                                             home: try home(), template: AgentTemplateReference(name: "ambulando-agent-home", version: 99))
        do { _ = try await registry.provision(unknown); XCTFail("unsupported template must fail") } catch {}
        do { _ = try await registry.provision(request("NOT-A-UUID", home: try home())); XCTFail("invalid id must fail") } catch {}
        // A local agent with the same name blocks a remote one rather than merging with it.
        _ = try await registry.create(name: "Local Only")
        do {
            _ = try await registry.provision(request("33333333-2222-4333-8444-555555555555", name: "Local Only", home: try home()))
            XCTFail("name collision must fail")
        } catch {}
        let all = try await registry.list()
        XCTAssertEqual(all.count, 3)
        await registry.shutdownAll()
    }

    func testPromotionRequiresExistingEnrolmentAndOnlyChangesHome() async throws {
        let root = try tempDir("promote")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Mac mini")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let definition = "44444444-2222-4333-8444-555555555555"
        let agent = try await registry.provision(request(definition, home: try home()))
        let second = try home("0617d526-88dc-4dc2-9876-08349ab60eca")
        do { _ = try await registry.promoteHome(agentId: agent.id, to: second); XCTFail("not enrolled") } catch {}

        let engine = try await registry.engine(id: agent.id)
        let binding = WorkspaceEnrollmentBinding(origin: "https://nstack.example.invalid", workspaceId: second.workspaceId,
                                                 appNpub: appNpub, agentNpub: agent.agentNpub, trustedAuthors: [appNpub])
        try engine.db.saveBinding(binding)
        let promoted = try await registry.promoteHome(agentId: agent.id, to: second)
        XCTAssertEqual(promoted.home, second)
        XCTAssertEqual(promoted.definitionId, definition)
        let after = try await registry.list().first { $0.id == agent.id }
        XCTAssertEqual(after?.agentNpub, agent.agentNpub, "promotion never changes identity")
        XCTAssertEqual(after?.baseFolder, agent.baseFolder, "or machine files")
        do { _ = try await registry.promoteHome(agentId: "primary", to: second); XCTFail("local agents have no home") } catch {}
        await registry.shutdownAll()
    }

    func testLegacyRegistryDecodesWithoutRemoteBinding() throws {
        let json = #"[{"id":"primary","name":"Mac agent","slug":"primary","deviceId":"d","createdAt":"2026-12-01T00:00:00Z"}]"#
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([LocalAgentRecord].self, from: Data(json.utf8))
        XCTAssertNil(records.first?.remote)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        XCTAssertFalse(String(decoding: try encoder.encode(records), as: UTF8.self).contains("remote"))
    }

    func testHomeWorkspaceValidation() {
        XCTAssertThrowsError(try AgentHomeWorkspace(origin: "http://plain.example.invalid", workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: appNpub))
        XCTAssertThrowsError(try AgentHomeWorkspace(origin: "https://x.example.invalid/path", workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: appNpub))
        XCTAssertThrowsError(try AgentHomeWorkspace(origin: "https://x.example.invalid", workspaceId: "2E5CAEFD-DD65-45D2-B747-EE874E8E5FC9", appNpub: appNpub))
        XCTAssertThrowsError(try AgentHomeWorkspace(origin: "https://x.example.invalid", workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: "npub1bad"))
    }

    func testPermissionExpansionNeedsOwnerAuthority() {
        let base = FolderGrant(path: "/Users/test/agent", mode: .readWrite)
        let docs = FolderGrant(path: "/Users/test/docs", mode: .readOnly)
        let current = PortableAgentPermissions(internet: .hours24, folders: [base, docs])
        func widens(_ internet: InternetPermissionMode, _ folders: [FolderGrant]) -> Bool {
            PermissionExpansion.widens(from: current, to: PortableAgentPermissions(internet: internet, folders: folders))
        }
        XCTAssertFalse(widens(.hours24, [base, docs]), "unchanged")
        XCTAssertFalse(widens(.off, [base]), "narrowing")
        XCTAssertFalse(widens(.hours24, [FolderGrant(path: "/Users/test/agent/sub", mode: .readOnly)]), "child of a read-write grant")
        XCTAssertFalse(widens(.hours24, [FolderGrant(path: "/Users/test/docs/a", mode: .readOnly)]), "child of a read-only grant, same mode")
        XCTAssertTrue(widens(.days7, [base]), "longer internet")
        XCTAssertTrue(widens(.always, []), "permanent internet")
        XCTAssertTrue(widens(.hours24, [FolderGrant(path: "/Users/test/docs", mode: .readWrite)]), "read-only to read-write")
        XCTAssertTrue(widens(.hours24, [FolderGrant(path: "/Users/test", mode: .readOnly)]), "parent folder")
        XCTAssertTrue(widens(.hours24, [FolderGrant(path: "/Users/test/agent-other", mode: .readOnly)]), "sibling sharing a prefix")
        // Renewing an expired grant compares against the effective state (off), so it is a widening.
        let expired = PortableAgentPermissions(internet: .off, folders: [base])
        XCTAssertTrue(PermissionExpansion.widens(from: expired, to: PortableAgentPermissions(internet: .hours24, folders: [base])))
    }
}
