import XCTest
@testable import AmbulandoLocalAgent

final class LocalAgentRegistryTests: XCTestCase {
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
        try await registry.bootAll(installSystemObservers: false)

        let socrates = try await registry.create(name: "Socrates")
        let plato = try await registry.create(name: "Plato")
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
        try await again.bootAll(installSystemObservers: false)
        let restored = try await again.list()
        XCTAssertEqual(restored.map(\.agentNpub), all.map(\.agentNpub))
        XCTAssertEqual(restored.first?.deviceName, "Test Mac", "the device name is persisted, not re-read")

        // Removal deletes keys and the entry but keeps the folder and its files.
        let marker = URL(fileURLWithPath: plato.baseFolder!).appendingPathComponent("notes.txt")
        try "keep me".write(to: marker, atomically: true, encoding: .utf8)
        try await again.remove(id: plato.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(try secrets.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-\(plato.id)"))
        let left = try await again.list()
        XCTAssertEqual(left.map(\.slug), ["primary", "socrates"])
        do { try await again.remove(id: "primary"); XCTFail("original agent is not removable") } catch {}
        await again.shutdownAll()
    }

    func testScopedIPCAddressesTheChosenAgentAndLegacyRoutesTheOriginal() async throws {
        let root = try tempDir("ipc")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = try LocalAgentRegistry(hostRoot: root.appendingPathComponent("host"), baseParent: root.appendingPathComponent("agents"), secretStore: InMemorySecretStore(), deviceName: "Test Mac")
        try await registry.bootAll(installSystemObservers: false)
        let descriptorURL = root.appendingPathComponent("control.json")
        let server = try HostControlServer(registry: registry, descriptorURL: descriptorURL)
        _ = try await server.start()
        defer { server.stop() }
        let root0 = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptorURL))

        let created = try await root0.createAgent(name: "Socrates", baseFolder: nil)
        let scoped = root0.scoped(to: created.id)
        let scopedState = try await scoped.state()
        let legacyState = try await root0.state()
        XCTAssertEqual(scopedState.health.agentNpub, created.agentNpub)
        XCTAssertNotEqual(legacyState.health.agentNpub, created.agentNpub)
        try await scoped.setOpenRouterKey("sk-or-v1-abcdefghijklmnop")
        let scopedAfter = try await scoped.state(), legacyAfter = try await root0.state()
        XCTAssertTrue(scopedAfter.openRouterKeyStored)
        XCTAssertFalse(legacyAfter.openRouterKeyStored)
        let listed = try await root0.agents()
        XCTAssertEqual(listed.count, 2)
        let device = try await root0.device()
        XCTAssertEqual(device.name, "Test Mac")
        try await root0.removeAgent(id: created.id)
        let finalList = try await root0.agents()
        XCTAssertEqual(finalList.count, 1)
        await registry.shutdownAll()
    }
}
