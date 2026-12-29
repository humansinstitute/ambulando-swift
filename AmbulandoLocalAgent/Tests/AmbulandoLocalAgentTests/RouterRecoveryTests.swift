import XCTest
@testable import AmbulandoLocalAgent

private struct LockedNumesSlot: LocalAgentSecretStore {
    let base = InMemorySecretStore()
    func read(service: String, account: String) throws -> Data? {
        try base.read(service: service, account: account)
    }
    func insert(service: String, account: String, data: Data) throws {
        try base.insert(service: service, account: account, data: data)
    }
    func upsert(service: String, account: String, data: Data) throws {
        try base.upsert(service: service, account: account, data: data)
    }
    func delete(service: String, account: String) throws {
        if account.hasSuffix("numes") { throw CancellationError() }
        try base.delete(service: service, account: account)
    }
}

final class RouterRecoveryTests: XCTestCase {
    @MainActor func testFailedCleanupRestoresFirstSlotAndBlocksRemoval() async throws {
        let store = LockedNumesSlot()
        let slot = RouterOverrideSlot(origin: "o", owner: "u", agent: "a", numes: false, store: store)
        try slot.save("previous", models: ["ab/c": 8192])
        do {
            try await RouterOverrideSlot.deleteAgent(origin: "o", owner: "u", agent: "a", store: store) {
                XCTFail("Removed agent before cleanup")
            }
            XCTFail("Ignored cleanup failure")
        } catch RouterOverrideSlot.RecoveryError.cleanup {}
        XCTAssertEqual(try slot.read()?.token, "previous")
        XCTAssertEqual(try slot.read()?.models, ["ab/c": 8192])
    }

    @MainActor func testFailedRollbackIsExplicit() async throws {
        let slot = RouterOverrideSlot(origin: "o", owner: "u", agent: "a", numes: true, store: LockedNumesSlot())
        try slot.save("previous", models: [:])
        do {
            try await slot.commit(nil, models: [:], acknowledge: {}, rollback: { throw CancellationError() })
            XCTFail("Ignored rollback failure")
        } catch RouterOverrideSlot.RecoveryError.rollback {}
        XCTAssertEqual(try slot.read()?.token, "previous")
    }
}

extension RouterRecoveryTests {
    @MainActor func testRegistryFailureRestoresIdentityAndAllowsRetry() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let host = root.appendingPathComponent("host")
        let secrets = InMemorySecretStore()
        let registry = try LocalAgentRegistry(hostRoot: host, baseParent: root.appendingPathComponent("agents"),
                                              secretStore: secrets, deviceName: "Test Mac")
        let row = try await registry.create(name: "Claude", claudeToken: "synthetic-first")
        let file = host.appendingPathComponent("agents.json")
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await registry.remove(id: row.id)
            XCTFail("Registry failure ignored")
        } catch {}
        XCTAssertTrue(secrets.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-" + row.id))
        XCTAssertTrue(secrets.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: ClaudeSubscription.account(row.id)))
        try fm.removeItem(at: file)
        try await registry.remove(id: row.id)
        XCTAssertFalse(secrets.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-" + row.id))
        XCTAssertFalse(secrets.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: ClaudeSubscription.account(row.id)))
    }
}
