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
        async let b = registry.provision(initial)
        let (first, second) = try await (a, b)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(first.agentNpub, second.agentNpub)
        let renamedRetry = try await registry.provision(retry)
        XCTAssertEqual(renamedRetry.id, first.id)
        XCTAssertEqual(renamedRetry.name, "Analyst", "a retry never renames or recreates the agent")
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
                                             home: try home(), template: AgentTemplateReference(name: "ambulando-agent", version: "99"))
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

    func testAdoptingAnExistingAgentKeepsItsIdentityAndMakesProvisioningResolveToIt() async throws {
        let root = try tempDir("adopt")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Mac mini")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let existing = try await registry.create(name: "Socrates")
        let homeWorkspace = try home()
        let definition = "77777777-2222-4333-8444-555555555555"
        do { _ = try await registry.adopt(agentId: existing.id, definitionId: definition, home: homeWorkspace); XCTFail("not enrolled") } catch {}
        let engine = try await registry.engine(id: existing.id)
        try engine.db.saveBinding(WorkspaceEnrollmentBinding(origin: "https://nstack.example.invalid", workspaceId: homeWorkspace.workspaceId,
                                                             appNpub: appNpub, agentNpub: existing.agentNpub, trustedAuthors: [appNpub]))
        _ = try await registry.adopt(agentId: existing.id, definitionId: definition, home: homeWorkspace)
        let provisioned = try await registry.provision(request(definition, name: "Different", home: homeWorkspace))
        XCTAssertEqual(provisioned.id, existing.id)
        XCTAssertEqual(provisioned.agentNpub, existing.agentNpub)
        let count = try await registry.list().count
        XCTAssertEqual(count, 2, "no duplicate agent")
        do { _ = try await registry.adopt(agentId: existing.id, definitionId: "88888888-2222-4333-8444-555555555555", home: homeWorkspace)
             XCTFail("one definition per agent") } catch {}
        let other = try await registry.create(name: "Plato")
        do { _ = try await registry.adopt(agentId: other.id, definitionId: definition, home: homeWorkspace); XCTFail("definition reused") } catch {}
        await registry.shutdownAll()
    }

    func testUsableModelsComeOnlyFromInstalledRunnersAndTheManagedCatalogue() {
        XCTAssertEqual(MachineModels.usable(installed: [.codex, .claudeCode], piAvailable: true, catalogue: ["gpt-oss-120b", "bad id", "gpt-oss-120b"]),
                       ["claude_code", "codex", "pi/gpt-oss-120b"])
        XCTAssertEqual(MachineModels.usable(installed: [], piAvailable: false, catalogue: ["gpt-oss-120b"]), [], "no Pi runtime, no managed models")
        XCTAssertEqual(MachineModels.usable(installed: [.claudeCode], piAvailable: true, catalogue: (0..<300).map { "m\($0)" }).count, 256)
    }

    func testModelReportIsMachineSignedOverTheExactIntent() throws {
        let store = InMemorySecretStore()
        let machine = try RoutineMachine(store: store)
        let service = "npub1vf3h0rmlrr0x6pjc68jcrk5p2zsfzl3f9zwcppcdn8386npdlxgqmam99v"
        let report = WorkspaceModelReport(origin: "https://nstack.example.invalid", service: service,
                                          workspace: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", app: appNpub,
                                          binding: "44444444-4444-4444-8444-444444444444", manifest: RoutineTool.digest, catalogue: [])
        let request = try machine.modelRequest(report, modelIds: ["claude_code"])
        XCTAssertEqual(request.url?.absoluteString,
                       "https://nstack.example.invalid/api/v5/workspaces/2e5caefd-dd65-45d2-b747-ee874e8e5fc9/apps/\(appNpub)/execution/device")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        let intent = try XCTUnwrap(body["intent"] as? [String: Any])
        XCTAssertEqual(intent["path"] as? String, "models")
        XCTAssertEqual((intent["body"] as? [String: Any])?["model_ids"] as? [String], ["claude_code"])
        XCTAssertEqual(intent["manifest_sha256"] as? String, RoutineTool.digest)
        XCTAssertEqual((intent["nonce"] as? String)?.count, 64)
        let proof = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: body["proof"]!))
        XCTAssertEqual(proof.kind, 27236)
        XCTAssertEqual(proof.pubkey, machine.publicKey)
        XCTAssertTrue(NostrSerialization.verify(proof))
        let canonical: [Any] = ["nstack.device.v1", service, report.workspace, appNpub, NostrKeys.npub(publicKeyHex: machine.publicKey)!, intent]
        XCTAssertEqual(proof.content, SHA256Hex.of(Data(try routineJSON(canonical).utf8)))

        let unknown = WorkspaceModelReport(origin: report.origin, service: service, workspace: report.workspace, app: appNpub,
                                           binding: report.binding, manifest: String(repeating: "0", count: 64), catalogue: [])
        XCTAssertThrowsError(try machine.modelRequest(unknown, modelIds: []), "unreviewed manifest")
        XCTAssertThrowsError(try machine.modelRequest(report, modelIds: ["a", "a"]))
        XCTAssertThrowsError(try machine.modelRequest(report, modelIds: ["has space"]))
    }

    func testControlRoutesProvisionAdoptAndPromoteOverIPC() async throws {
        let root = try tempDir("ipc")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"),
                                              secretStore: InMemorySecretStore(), deviceName: "Mac mini")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let descriptorURL = root.appendingPathComponent("control.json")
        let server = try HostControlServer(registry: registry, descriptorURL: descriptorURL)
        _ = try await server.start()
        defer { server.stop() }
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptorURL))
        let homeWorkspace = try home()
        let definition = "99999999-2222-4333-8444-555555555555"
        let first = try await client.provisionAgent(request(definition, home: homeWorkspace))
        let again = try await client.provisionAgent(request(definition, name: "Other", home: homeWorkspace))
        XCTAssertEqual(first.id, again.id)
        let remote = try await client.remoteAgents()
        XCTAssertEqual(remote, [RemoteAgentEntry(agentId: first.id, binding: RemoteAgentBinding(definitionId: definition, home: homeWorkspace, template: .current))])

        let second = try home("0617d526-88dc-4dc2-9876-08349ab60eca")
        let scoped = client.scoped(to: first.id)
        do { _ = try await scoped.promoteHome(second); XCTFail("not enrolled") } catch {}
        try await registry.engine(id: first.id).db.saveBinding(WorkspaceEnrollmentBinding(
            origin: "https://nstack.example.invalid", workspaceId: second.workspaceId, appNpub: appNpub, agentNpub: first.agentNpub, trustedAuthors: [appNpub]))
        let promoted = try await scoped.promoteHome(second)
        XCTAssertEqual(promoted.home, second)

        let local = try await client.createAgent(name: "Existing", baseFolder: nil)
        try await registry.engine(id: local.id).db.saveBinding(WorkspaceEnrollmentBinding(
            origin: "https://nstack.example.invalid", workspaceId: homeWorkspace.workspaceId, appNpub: appNpub, agentNpub: local.agentNpub, trustedAuthors: [appNpub]))
        let adopted = try await client.scoped(to: local.id).adopt(definitionId: "aaaaaaaa-2222-4333-8444-555555555555", home: homeWorkspace)
        XCTAssertEqual(adopted.definitionId, "aaaaaaaa-2222-4333-8444-555555555555")
        let count = try await client.agents().count
        XCTAssertEqual(count, 3)
        await registry.shutdownAll()
    }
}

extension RemoteAgentProvisioningTests {
    func testMiniMeProjectLaunchAndRetry() async throws {
        let root = try tempDir("minime")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Users/mini/code/wm/autopilot")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let path = canonicalFilesystemPath(project.path)
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"),
            baseParent: root.appendingPathComponent("agents"), secretStore: InMemorySecretStore(), deviceName: "MiniMe")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let briefing = String(repeating: "Review Autopilot. Preserve local edits.\n", count: 180)
        let launch = RemoteLaunch(claim: UUID().uuidString.lowercased(), instructions: briefing,
            workingFolder: path, paths: [path], localProject: path, modes: [.readWrite])
        let request = RemoteProvisionRequest(definitionId: UUID().uuidString.lowercased(), name: "Autopilot",
            home: try home(), template: .current, launch: launch)
        let first = try await registry.provision(request)
        let replay = try await registry.provision(request)
        XCTAssertEqual(first.id, replay.id)
        let engine = try await registry.engine(id: first.id)
        let config = try engine.db.providerConfig()
        XCTAssertFalse(config.unrestrictedLocalExecution)
        let grants = [FolderGrant(path: path)]
        try await engine.setFolderGrants(grants)
        let context = try await engine.sessionContext("Task", explicitWorkDir: root.path, folders: grants)
        XCTAssertEqual(context.0, path)
        XCTAssertTrue(context.1.contains(briefing))
        do {
            _ = try await engine.sessionContext("Task", explicitWorkDir: nil, folders: grants + [FolderGrant(path: root.path)])
            XCTFail("Additional root accepted")
        } catch {}
    }

    func testProjectConsentMigrationAndIsolation() {
        var consent = RemoteProjectConsent(binding: "a", entry: ["binding": "a", "path": "/one"])
        consent.add("/two")
        consent.add("/one")
        consent.add("/")
        let saved = RemoteProjectConsent(binding: "a", entry: consent.entry)
        XCTAssertEqual(saved.paths, ["/one", "/two"])
        XCTAssertEqual(saved.matching(["/one"]), "/one")
        XCTAssertEqual(saved.matching(["/two"]), "/two")
        XCTAssertNil(saved.matching(["/", "/one/sub", "/two-more", "/TWO"]))
        XCTAssertTrue(RemoteProjectConsent(binding: "b", entry: consent.entry).paths.isEmpty)
    }

    func testTwoSelectedProjectsPermitSeparateLaunchesOnly() throws {
        let root = URL(fileURLWithPath: canonicalFilesystemPath(try tempDir("projects").path))
        defer { try? FileManager.default.removeItem(at: root) }
        let dirs = ["one", "two", "three", "one/child"].map { root.appendingPathComponent($0) }
        for dir in dirs { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        var consent = RemoteProjectConsent(binding: "a", entry: ["binding": "a", "path": dirs[0].path])
        consent.add(dirs[1].path)
        func validate(_ paths: [String]) throws {
            try RemoteLaunch(claim: UUID().uuidString.lowercased(), instructions: "Test",
                             workingFolder: paths[0], paths: paths, localProject: consent.matching(paths),
                             modes: paths.map { _ in .readWrite }).validate()
        }
        try validate([dirs[0].path])
        try validate([dirs[1].path])
        XCTAssertThrowsError(try validate([dirs[2].path]))
        XCTAssertThrowsError(try validate([dirs[3].path]))
        XCTAssertThrowsError(try validate([root.path]))
        XCTAssertThrowsError(try validate([dirs[0].path, dirs[1].path]))
    }

    func testRemoteWorkingFolderPolicyRejectsEscapeAndReplacement() throws {
        let root = URL(fileURLWithPath: canonicalFilesystemPath(try tempDir("policy").path))
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        func launch(_ path: String) -> RemoteLaunch {
            RemoteLaunch(claim: UUID().uuidString.lowercased(), instructions: "Private test",
                         workingFolder: path, paths: [path])
        }
        let approved = RemoteLaunch(claim: UUID().uuidString.lowercased(), instructions: "Full briefing",
                                    workingFolder: folder.path, paths: [folder.path], localProject: folder.path, modes: [.readWrite])
        try approved.validate()
        for broad in ["/", FileManager.default.homeDirectoryForCurrentUser.path, FileManager.default.homeDirectoryForCurrentUser.path + "/code"] {
            XCTAssertThrowsError(try RemoteLaunch(claim: approved.claim, instructions: approved.instructions,
                workingFolder: broad, paths: [broad], localProject: broad, modes: [.readWrite]).validate())
        }
        XCTAssertThrowsError(try launch(folder.path).validate())
        XCTAssertThrowsError(try RemoteLaunch(claim: approved.claim, instructions: approved.instructions,
            workingFolder: folder.path, paths: [folder.path, root.path], localProject: folder.path, modes: [.readWrite, .readWrite]).validate())
        try launch(folder.path).validate(root: root.path)
        XCTAssertThrowsError(try launch(root.path).validate(root: root.path))
        XCTAssertThrowsError(try launch(folder.path + "/..").validate(root: root.path))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root.deletingLastPathComponent())
        XCTAssertThrowsError(try approved.validate())
        XCTAssertThrowsError(try launch(folder.path).validate(root: root.path))
    }
}
