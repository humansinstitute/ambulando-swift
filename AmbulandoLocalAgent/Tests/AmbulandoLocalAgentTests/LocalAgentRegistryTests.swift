import XCTest
@testable import AmbulandoLocalAgent

final class LocalAgentRegistryTests: XCTestCase {
    func testSharedClaudeTokenByLinkedOwner() async throws {
        let root = try tempDir("linked")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        func linked(_ id: String, _ owner: String) async throws -> LocalAgentHostEngine {
            let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent(id), secretStore: secrets, agentKey: id)
            _ = try await engine.accountSettings(SettingsCommand(owner: owner, origin: "https://a.test", agent: engine.identity.publicKeyHex, link: true, edit: nil))
            return engine
        }
        let owner = String(repeating: "1", count: 64)
        let a = try await linked("a", owner)
        let b = try await linked("b", owner)
        let c = try await linked("c", String(repeating: "2", count: 64))
        let readA = await a.savedClaudeToken, readB = await b.savedClaudeToken, readC = await c.savedClaudeToken
        XCTAssertThrowsError(try readA())
        let service = KeychainLocalAgentSecretStore.providerService
        try secrets.insert(service: service, account: ClaudeSubscription.account("a"), data: Data("synthetic-old".utf8))
        try await a.migrateClaudeToken()
        XCTAssertEqual(try readB(), "synthetic-old")
        XCTAssertThrowsError(try readC())
        try await a.updateClaudeToken("synthetic-token")
        XCTAssertEqual(try readB(), "synthetic-token")
        let same = try await b.stateSnapshot(), other = try await c.stateSnapshot()
        XCTAssertEqual(same.claudeTokenStored, true)
        XCTAssertEqual(other.claudeTokenStored, false)
        try await a.destroyKeys()
        let preserved = try await b.stateSnapshot()
        XCTAssertEqual(preserved.claudeTokenStored, true)
        try await b.updateClaudeToken(nil)
        try secrets.insert(service: service, account: ClaudeSubscription.account("b"), data: Data("synthetic-stale".utf8))
        try await b.migrateClaudeToken()
        XCTAssertThrowsError(try readB())
        XCTAssertEqual(try secrets.read(service: service, account: ClaudeSubscription.account("b")), Data("synthetic-stale".utf8))
        let cleared = try await b.stateSnapshot()
        XCTAssertEqual(cleared.claudeTokenStored, false)
    }

    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("amb-registry-\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testEachAgentHasItsOwnIdentityBaseFolderKeyAndDevice() async throws {
        let root = try tempDir("two")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"), secretStore: secrets, deviceName: "Test Mac")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)

        let socrates = try await registry.create(name: "Socrates")
        let plato = try await registry.create(name: "Plato", claudeToken: " synthetic-plato ")
        let all = try await registry.list()
        XCTAssertEqual(all.map(\.slug), ["primary", "socrates", "plato"])
        XCTAssertEqual(Set(all.map(\.agentNpub)).count, 3, "every agent has a distinct signing identity")
        XCTAssertTrue(socrates.baseFolder!.hasSuffix("/agents/socrates"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: socrates.baseFolder!))
        XCTAssertEqual(Set(all.map(\.deviceId)).count, 1)
        XCTAssertEqual(all.first?.deviceName, "Test Mac")
        XCTAssertEqual(plato.name, "Plato")

        // Provider key and folders are per agent.
        let a = try await registry.engine(id: socrates.id), b = try await registry.engine(id: plato.id)
        try await a.setOpenRouterAPIKey("sk-or-v1-socrates-key-123456")
        let stateA = try await a.stateSnapshot(), stateB = try await b.stateSnapshot()
        XCTAssertTrue(stateA.openRouterKeyStored)
        XCTAssertFalse(stateB.openRouterKeyStored)
        XCTAssertEqual(stateA.folders.map(\.canonicalPath), [canonicalFilesystemPath(socrates.baseFolder!)])
        XCTAssertNotEqual(stateA.folders, stateB.folders)

        // Duplicate names and folders are refused.
        do { _ = try await registry.create(name: "socrates"); XCTFail("duplicate slug must fail") } catch {}
        do { _ = try await registry.create(name: "Other", baseFolder: socrates.baseFolder); XCTFail("shared folder must fail") } catch {}

        // Reopening the registry restores the same agents and identities.
        await registry.shutdownAll()
        let again = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"), secretStore: secrets, deviceName: "Renamed")
        try await again.bootAll(installSystemObservers: false, sweepOrphans: false)
        let restored = try await again.list()
        XCTAssertEqual(restored.map(\.agentNpub), all.map(\.agentNpub))
        XCTAssertEqual(restored.first?.deviceName, "Test Mac", "the device name is persisted, not re-read")

        let reopened = try await again.engine(id: plato.id)
        let reopenedState = try await reopened.stateSnapshot()
        XCTAssertEqual(reopenedState.provider.cliKind, .claudeCode)
        XCTAssertEqual(reopenedState.claudeTokenStored, true)
        let account = ClaudeSubscription.account(plato.id)
        XCTAssertEqual(try secrets.read(service: KeychainLocalAgentSecretStore.providerService, account: account), Data("synthetic-plato".utf8))

        // Removal deletes keys and the entry but keeps the folder and its files.
        let marker = URL(fileURLWithPath: plato.baseFolder!).appendingPathComponent("notes.txt")
        try "keep me".write(to: marker, atomically: true, encoding: .utf8)
        try await again.remove(id: plato.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(try secrets.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-\(plato.id)"))
        XCTAssertNil(try secrets.read(service: KeychainLocalAgentSecretStore.providerService, account: account))
        let left = try await again.list()
        XCTAssertEqual(left.map(\.slug), ["primary", "socrates"])
        do { try await again.remove(id: "primary"); XCTFail("original agent is not removable") } catch {}
        await again.shutdownAll()
    }

    func testFailedRegistrySaveRollsBackClaudeSetup() async throws {
        let root = try tempDir("failed-setup")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("host")
        let secrets = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: host, baseParent: root.appendingPathComponent("agents"),
                                              secretStore: secrets, deviceName: "Test Mac")
        // Block the final atomic registry write after the new identity and token have been stored.
        let registryFile = host.appendingPathComponent("agents.json")
        let fm = FileManager.default
        try fm.removeItem(at: registryFile)
        try fm.createDirectory(at: registryFile, withIntermediateDirectories: false)
        do {
            _ = try await registry.create(name: "Claude", claudeToken: "synthetic-first")
            XCTFail("Creation should fail when the registry cannot be saved")
        } catch {}
        let ids = try fm.contentsOfDirectory(atPath: host.appendingPathComponent("agents").path)
        let id = try XCTUnwrap(ids.first)
        XCTAssertFalse(secrets.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: ClaudeSubscription.account(id)))
        XCTAssertFalse(secrets.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-\(id)"))
        try fm.removeItem(at: registryFile)
        let retry = try await registry.create(name: "Claude", claudeToken: "synthetic-second")
        XCTAssertNotEqual(retry.id, id)
        let engine = try await registry.engine(id: retry.id)
        let binding = WorkspaceEnrollmentBinding(origin: "https://example.invalid", workspaceId: UUID().uuidString,
            appNpub: engine.identity.npub, agentNpub: engine.identity.npub, cursor: "saved", enabled: false)
        try engine.db.saveBinding(binding)
        try engine.db.setDesiredState(.enabled)
        try fm.removeItem(at: registryFile)
        try fm.createDirectory(at: registryFile, withIntermediateDirectories: false)
        do {
            try await registry.remove(id: retry.id)
            XCTFail("Deletion should fail when the registry cannot be saved")
        } catch {}
        XCTAssertEqual(try engine.db.listBindings().first?.cursor, "saved")
        XCTAssertEqual(try engine.db.desiredState(), .enabled)
        XCTAssertTrue(secrets.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-\(retry.id)"))
        try fm.removeItem(at: registryFile)
        try await registry.remove(id: retry.id)
        await registry.shutdownAll()
    }

    func testScopedIPCAddressesTheChosenAgentAndLegacyRoutesTheOriginal() async throws {
        let root = try tempDir("ipc")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"), secretStore: InMemorySecretStore(), deviceName: "Test Mac")
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let descriptorURL = root.appendingPathComponent("control.json")
        let server = try HostControlServer(registry: registry, descriptorURL: descriptorURL)
        _ = try await server.start()
        defer { server.stop() }
        let root0 = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptorURL))

        do {
            _ = try await root0.createAgent(name: "Socrates", baseFolder: nil, claudeToken: "invalid token")
            XCTFail("Invalid token must not create a partial agent")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("invalid token"))
        }
        let created = try await root0.createAgent(name: "Socrates", baseFolder: nil, claudeToken: "synthetic-initial")
        let scoped = root0.scoped(to: created.id)
        let scopedState = try await scoped.state()
        let legacyState = try await root0.state()
        XCTAssertEqual(scopedState.provider.mode, .byoCLISDK)
        XCTAssertEqual(scopedState.provider.cliKind, .claudeCode)
        XCTAssertEqual(scopedState.claudeTokenStored, true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(scopedState), as: UTF8.self).contains("synthetic-initial"))
        XCTAssertEqual(scopedState.health.agentNpub, created.agentNpub)
        XCTAssertNotEqual(legacyState.health.agentNpub, created.agentNpub)
        for kind in BYOCLIKind.allCases {
            var config = ProviderConfiguration.managedDefault.switching(to: .byoCLISDK)
            config.cliKind = kind
            try await scoped.setProvider(config)
            let saved = try await scoped.state()
            XCTAssertEqual(saved.provider, config)
        }
        try await registry.engine(id: created.id).setOpenRouterAPIKey("sk-or-v1-abcdefghijklmnop")
        try await scoped.updateClaudeToken("synthetic-subscription-token")
        let withToken = try await scoped.state()
        XCTAssertEqual(withToken.claudeTokenStored, true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(withToken), as: UTF8.self).contains("synthetic-subscription-token"))
        let original = try await root0.state()
        XCTAssertEqual(original.claudeTokenStored, false)
        try await scoped.updateClaudeToken(nil)
        let scopedAfter = try await scoped.state(), legacyAfter = try await root0.state()
        XCTAssertEqual(scopedAfter.claudeTokenStored, false)
        XCTAssertTrue(scopedAfter.openRouterKeyStored)
        XCTAssertFalse(legacyAfter.openRouterKeyStored)
        XCTAssertEqual(legacyAfter.provider, legacyState.provider)
        let listed = try await root0.agents()
        XCTAssertEqual(listed.count, 2)
        let diagnostics = try await root0.runtimeDiagnostics()
        XCTAssertEqual(diagnostics.count, 2)
        let secondary = try XCTUnwrap(diagnostics.compactMap { $0 }.last)
        XCTAssertEqual(secondary.cli, .antigravity)
        let diagnosticText = diagnostics.compactMap { $0?.text }.joined()
        XCTAssertFalse(diagnosticText.contains(created.agentNpub))
        XCTAssertFalse(diagnosticText.contains("Socrates"))
        XCTAssertFalse(diagnosticText.contains("sk-or-v1"))
        let device = try await root0.device()
        XCTAssertEqual(device.name, "Test Mac")
        try await root0.removeAgent(id: created.id)
        let finalList = try await root0.agents()
        XCTAssertEqual(finalList.count, 1)
        await registry.shutdownAll()
    }
}

func installHomeFixture(_ home: AgentHome) throws {
    let root = URL(fileURLWithPath: home.path)
    let skill = root.appendingPathComponent("skills/example")
    try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
    try "instructions-canary".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
    try "skill-canary".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
}

extension LocalAgentRegistryTests {
    func testPrimaryMigrationAndSessionReload() async throws {
        let root = try tempDir("migration")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("host")
        let homes = root.appendingPathComponent("homes")
        let secrets = InMemorySecretStore()
        let old = try LocalAgentHostEngine(privateRoot: host, secretStore: secrets)
        let event = try old.identity.signProfile(content: #"{"name":"fallback","display_name":"../Écho Mac"}"#, createdAt: 123)
        try old.db.saveJSON(event, key: "nostr_profile_event")
        try old.db.setFolderGrants([FolderGrant(path: root.path, mode: .readOnly)])
        let grants = try old.db.folderGrants()
        let occupied = homes.appendingPathComponent("echo-mac")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        for pass in 0...1 {
            let registry = try LocalAgentRegistry(hostRoot: host, baseParent: homes, secretStore: secrets)
            try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
            let rows = try await registry.list()
            let home = try AgentHome(XCTUnwrap(rows.first?.baseFolder))
            XCTAssertTrue(home.path.hasSuffix("/echo-mac-2"))
            XCTAssertEqual(rows.first?.agentNpub, old.identity.npub)
            let engine = try await registry.engine(id: nil)
            XCTAssertEqual(try engine.db.folderGrants(), grants)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: occupied.path).isEmpty)
            for item in ["AGENTS.md", "personality.md", "goals.md", "skills", "notes", "memory", "workspace"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: home.path + "/" + item))
            }
            if pass == 0 { try installHomeFixture(home) }
            let context = try await engine.sessionContext("work", explicitWorkDir: nil, folders: grants)
            XCTAssertEqual(context.0, home.path)
            XCTAssertTrue(context.1.contains("instructions-canary"))
            XCTAssertTrue(context.1.contains("skill-canary"))
            try "reloaded".write(toFile: home.path + "/AGENTS.md", atomically: true, encoding: .utf8)
            let task = try await engine.sessionContext("work", explicitWorkDir: root.path, folders: grants)
            XCTAssertEqual(task.0, root.path)
            XCTAssertTrue(task.1.contains("reloaded"))
            try installHomeFixture(home)
            await registry.shutdownAll()
        }
    }

    func testUnsafePathsAndSkillLinks() throws {
        let root = try tempDir("links")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let home = try AgentHome(root.path)
        XCTAssertThrowsError(try AgentHome(root.path + "/../escape"))
        XCTAssertThrowsError(try AgentHome("relative"))
        try home.prepare()
        let external = root.appendingPathComponent("private")
        try "secret-canary".write(to: external, atomically: true, encoding: .utf8)
        let skill = root.appendingPathComponent("skills/bad")
        try fm.createDirectory(at: skill, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: skill.appendingPathComponent("SKILL.md"), withDestinationURL: external)
        try fm.createSymbolicLink(at: root.appendingPathComponent("skills/link"), withDestinationURL: root)
        XCTAssertFalse(try home.instructions().contains("secret-canary"))
        XCTAssertFalse(AgentHome.canOpen(root.path + "/skills/link"))
        XCTAssertThrowsError(try AgentHome(root.path + "/skills/link/sub").prepare(new: true))
        let file = root.appendingPathComponent("AGENTS.md")
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: external)
        XCTAssertThrowsError(try home.prepare())
        XCTAssertThrowsError(try home.instructions())
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "secret-canary")
    }

    func testCustomHomeCLI() async throws {
        let root = try tempDir("cli")
        defer { try? FileManager.default.removeItem(at: root) }
        let custom = try AgentHome(root.appendingPathComponent("Custom Folder").path)
        try installHomeFixture(custom)
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"),
            baseParent: root.appendingPathComponent("homes"), secretStore: InMemorySecretStore(usesFakeCLI: true))
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let row = try await registry.create(name: "Custom", baseFolder: custom.path)
        XCTAssertEqual(row.baseFolder, custom.path)
        let engine = try await registry.engine(id: row.id)
        XCTAssertFalse(engine.privateRoot.path.hasPrefix(custom.path))
        let cli = root.appendingPathComponent("cli.sh")
        try """
        #!/bin/sh
        test "$PWD" = "\(custom.path)" || exit 4
        for prompt do :; done
        case "$prompt" in
          *instructions-canary*skill-canary*hello*) echo '{"type":"result","result":"loaded"}' ;;
          *) exit 5 ;;
        esac
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        _ = try await engine.setInternetPermission(.hours24)
        try await engine.setProviderConfig(ProviderConfiguration(mode: .byoCLISDK, modelId: "fixture",
            cliKind: .claudeCode, cliExecutablePath: cli.path))
        // Drive the job directly without racing the registry's background queue consumer.
        try await engine.stop()
        let id = try engine.db.createLocalJob(prompt: "hello")
        try await engine.executeJob(XCTUnwrap(engine.db.getJob(id)))
        XCTAssertEqual(try engine.db.getJob(id)?.result, "loaded")
        await registry.shutdownAll()
    }
}

extension LocalAgentRegistryTests {
    func testLegacyCustomAgentKeepsItsDatabaseAndRejectsRedirection() async throws {
        let root = try tempDir("legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("host")
        let homes = root.appendingPathComponent("homes")
        let custom = root.appendingPathComponent("owner chosen")
        let state = custom.appendingPathComponent(".ambulando-agent")
        let secrets = InMemorySecretStore()
        let id = UUID().uuidString.lowercased()
        let original = try LocalAgentHostEngine(privateRoot: state, secretStore: secrets, agentKey: id)
        try original.db.setSetting("preserve", value: "installed")
        let file = custom.appendingPathComponent("personality.md")
        try "owner text".write(to: file, atomically: true, encoding: .utf8)
        let initial = try LocalAgentRegistry(hostRoot: host, baseParent: homes, secretStore: secrets)
        let device = await initial.deviceIdentity()
        let record = LocalAgentRecord(id: id, name: "Old", slug: "old", baseFolder: custom.path,
                                      deviceId: device.deviceId, createdAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([record]).write(to: host.appendingPathComponent("agents.json"))
        let registry = try LocalAgentRegistry(hostRoot: host, baseParent: homes, secretStore: secrets)
        try await registry.bootAll(installSystemObservers: false, sweepOrphans: false)
        let rows = try await registry.list()
        XCTAssertEqual(rows.first { $0.id == id }?.baseFolder, custom.path)
        let reopened = try await registry.engine(id: id)
        XCTAssertEqual(reopened.identity.npub, original.identity.npub)
        XCTAssertEqual(try reopened.db.getSetting("preserve"), "installed")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "owner text")
        XCTAssertTrue(FileManager.default.fileExists(atPath: custom.appendingPathComponent("AGENTS.md").path))
        do {
            _ = try await registry.create(name: "Nested", baseFolder: custom.appendingPathComponent("notes").path)
            XCTFail("Overlapping home accepted")
        } catch {}
        await registry.shutdownAll()
        let bad = root.appendingPathComponent("redirect")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bad.appendingPathComponent(".ambulando-agent"), withDestinationURL: state)
        XCTAssertThrowsError(try AgentHome(bad.path).validateLegacyState())
    }
}
