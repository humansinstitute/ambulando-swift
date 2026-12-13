import Foundation
import P256K
import Security
import XCTest
@testable import AmbulandoLocalAgent

final class SyntheticAgentWrappingKeyStore: AgentVaultWrappingKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    private var status: AgentVaultSigningStatus
    var failWithError: Error?
    private(set) var loadKeyCalls = 0
    private(set) var loadOrCreateCalls = 0

    init(
        key: Data? = nil,
        status: AgentVaultSigningStatus = .ready(
            teamIdentifier: "TEAM123456",
            bundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            accessGroup: "TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)"
        )
    ) {
        self.key = key
        self.status = status
    }

    func resetCounters() {
        lock.lock(); defer { lock.unlock() }
        loadKeyCalls = 0
        loadOrCreateCalls = 0
    }

    func signingStatus() -> AgentVaultSigningStatus {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func loadKey() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        loadKeyCalls += 1
        if let failWithError { throw failWithError }
        guard case .ready = status else {
            if case .unavailable(let reason) = status { throw AgentVaultError.signingPrerequisitesMissing(reason) }
            throw AgentVaultError.signingPrerequisitesMissing("unavailable")
        }
        return key
    }

    func loadOrCreateKey() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        loadOrCreateCalls += 1
        if let failWithError { throw failWithError }
        guard case .ready = status else {
            if case .unavailable(let reason) = status { throw AgentVaultError.signingPrerequisitesMissing(reason) }
            throw AgentVaultError.signingPrerequisitesMissing("unavailable")
        }
        if let key { return key }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        let created = Data(bytes)
        key = created
        return created
    }

    func clearCachedKey() {}
}

final class SyntheticAgentLegacyReader: AgentLegacySecretReader, @unchecked Sendable {
    private let lock = NSLock()
    var items: [String: Data] = [:]
    var overrides: [String: AgentLegacyReadResult] = [:]
    private(set) var readLog: [String] = []

    private func slotKey(_ service: String, _ account: String) -> String { "\(service)::\(account)" }

    func set(_ service: String, _ account: String, data: Data) {
        lock.lock(); defer { lock.unlock() }
        items[slotKey(service, account)] = data
    }

    func setOverride(_ service: String, _ account: String, result: AgentLegacyReadResult?) {
        lock.lock(); defer { lock.unlock() }
        let k = slotKey(service, account)
        if let result { overrides[k] = result } else { overrides.removeValue(forKey: k) }
    }

    func clearReadLog() {
        lock.lock(); defer { lock.unlock() }
        readLog.removeAll()
    }

    func readLegacySecret(service: String, account: String) -> AgentLegacyReadResult {
        lock.lock(); defer { lock.unlock() }
        let k = slotKey(service, account)
        readLog.append(k)
        if let override = overrides[k] { return override }
        if let data = items[k] { return .found(data) }
        return .notFound
    }
}

final class EncryptedAgentVaultTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let base = URL(fileURLWithPath: "/private/tmp/ambulando-agent-vault-tests", isDirectory: true)
        let dir = base.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func syntheticScalar(_ byte: UInt8) throws -> (scalar: Data, pubHex: String, npub: String) {
        let scalar = Data(repeating: byte, count: 32)
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
        let pubHex = Data(key.xonly.bytes).hexString
        let npub = try XCTUnwrap(NostrKeys.npub(publicKeyHex: pubHex))
        return (scalar, pubHex, npub)
    }

    // MARK: - Isolation, Personal Key Rejection & AAD Binding

    func testAgentHostVaultRejectsPersonalHumanServicesAndBindsDomainServiceAccount() throws {
        let root = try makeTempDir("isolation")
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapping = SyntheticAgentWrappingKeyStore()
        let store = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)

        // Agent host MUST reject every personal/human credential service.
        let forbiddenHumanServices = [
            "studio.otherstuff.ambulando.native.identity-vault.v1",
            "studio.otherstuff.ambulando.native.session.v1",
            "studio.otherstuff.ambulando.native.background-read.v1",
            "studio.otherstuff.ambulando.mac.identity-vault.v1",
            "studio.otherstuff.ambulando.mac.session.v1",
            "studio.otherstuff.ambulando.mac.background-read.v1",
            "studio.otherstuff.ambulando.mac.debug.identity-vault.v1",
            "com.example.unknown.service",
        ]
        for svc in forbiddenHumanServices {
            XCTAssertThrowsError(try store.upsert(service: svc, account: "device-secret", data: Data("nope".utf8))) { err in
                guard case .serviceNotAllowed = err as? AgentVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(svc), got \(err)")
                }
            }
            XCTAssertThrowsError(try store.insert(service: svc, account: "device-secret", data: Data("nope".utf8))) { err in
                guard case .serviceNotAllowed = err as? AgentVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(svc), got \(err)")
                }
            }
            XCTAssertThrowsError(try store.read(service: svc, account: "device-secret")) { err in
                guard case .serviceNotAllowed = err as? AgentVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(svc), got \(err)")
                }
            }
            XCTAssertThrowsError(try store.delete(service: svc, account: "device-secret")) { err in
                guard case .serviceNotAllowed = err as? AgentVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(svc), got \(err)")
                }
            }
            XCTAssertFalse(store.hasSecret(service: svc, account: "device-secret"))
        }

        // Write valid agent credentials and verify permissions & zero plaintext on disk.
        let agentA = try syntheticScalar(0x21)
        let agentB = try syntheticScalar(0x32)
        let openRouterKey = "sk-or-v1-synthetic-agent-provider-secret-9999"
        try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary", data: agentA.scalar)
        try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-secondary", data: agentB.scalar)
        try store.upsert(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter", data: Data(openRouterKey.utf8))

        // Insert refuses overwrite of an existing agent identity.
        XCTAssertThrowsError(try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary", data: agentB.scalar)) { err in
            guard case .entryAlreadyExists = err as? AgentVaultError else {
                return XCTFail("Expected entryAlreadyExists, got \(err)")
            }
        }

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: store.url.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: store.url.deletingLastPathComponent().path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let rawFile = try Data(contentsOf: store.url)
        let rawText = String(decoding: rawFile, as: UTF8.self)
        XCTAssertFalse(rawText.contains(openRouterKey), "provider secret must never appear in plaintext")
        XCTAssertFalse(rawText.contains(agentA.scalar.base64EncodedString()), "agent scalar must never appear in plaintext")

        // Swapping Agent A ciphertext into Agent B slot fails authentication (account binding).
        let tamperedURL = root.appendingPathComponent("vault/tampered-account.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: rawFile) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [String: [String: Any]])
        let keyA = EncryptedLocalAgentSecretStore.slotKey(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary")
        let keyB = EncryptedLocalAgentSecretStore.slotKey(service: KeychainLocalAgentSecretStore.identityService, account: "agent-secondary")
        var forgedB = try XCTUnwrap(entries[keyB])
        let realA = try XCTUnwrap(entries[keyA])
        forgedB["ciphertext"] = realA["ciphertext"]
        forgedB["salt"] = realA["salt"]
        entries[keyB] = forgedB
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: tamperedURL)

        let tamperedStore = EncryptedLocalAgentSecretStore(vaultURL: tamperedURL, wrappingKeys: wrapping)
        XCTAssertThrowsError(try tamperedStore.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-secondary")) { err in
            XCTAssertEqual(err as? AgentVaultError, .authenticationFailed)
        }

        // Opening with wrong domain fails closed.
        let wrongDomain = EncryptedLocalAgentSecretStore(vaultURL: store.url, domain: "ambulando.mac-app.v1:studio.otherstuff.ambulando.mac", wrappingKeys: wrapping)
        XCTAssertThrowsError(try wrongDomain.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary")) { err in
            guard case .corruptedVault(let detail) = err as? AgentVaultError else {
                return XCTFail("Expected corruptedVault domain mismatch, got \(err)")
            }
            XCTAssertTrue(detail.contains("domain mismatch"))
        }
    }

    // MARK: - Signing Prerequisites

    func testAgentSigningPrerequisitesRejectAdHocAndPersonalAppAccessGroup() throws {
        let adHoc = MacAgentSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "",
            signingIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            applicationIdentifier: nil,
            keychainAccessGroups: [],
            expectedBundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            forbiddenAccessGroupSuffixes: AgentDataProtectionWrappingKeyStore.forbiddenHumanAccessGroupSuffixes
        )
        XCTAssertFalse(adHoc.isReady)

        // Helper MUST NOT be granted the human Mac app's keychain access group.
        let contaminated = MacAgentSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "TEAM123456",
            signingIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            applicationIdentifier: "TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)",
            keychainAccessGroups: [
                "TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)",
                "TEAM123456.studio.otherstuff.ambulando.mac",
            ],
            expectedBundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            forbiddenAccessGroupSuffixes: AgentDataProtectionWrappingKeyStore.forbiddenHumanAccessGroupSuffixes
        )
        XCTAssertFalse(contaminated.isReady, "helper must reject entitlements containing personal-app access groups")

        let ready = MacAgentSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "TEAM123456",
            signingIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            applicationIdentifier: "TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)",
            keychainAccessGroups: ["TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)"],
            expectedBundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            forbiddenAccessGroupSuffixes: AgentDataProtectionWrappingKeyStore.forbiddenHumanAccessGroupSuffixes
        )
        XCTAssertEqual(ready, .ready(
            teamIdentifier: "TEAM123456",
            bundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
            accessGroup: "TEAM123456.\(AgentDataProtectionWrappingKeyStore.helperBundleIdentifier)"
        ))

        // Unsatisfied signing prerequisites fail closed with zero plaintext fallback and zero legacy reads.
        let root = try makeTempDir("unentitled-helper")
        defer { try? FileManager.default.removeItem(at: root) }
        let unentitled = SyntheticAgentWrappingKeyStore(status: .unavailable(reason: "ad-hoc helper"))
        let store = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: unentitled)
        XCTAssertThrowsError(try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary", data: Data(repeating: 7, count: 32))) { err in
            guard case .signingPrerequisitesMissing = err as? AgentVaultError else {
                return XCTFail("Expected signingPrerequisitesMissing, got \(err)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))

        let db = try LocalAgentDatabase(path: root.appendingPathComponent("local-agent.sqlite").path)
        let primary = try syntheticScalar(0x41)
        try db.setSetting("agent_npub", value: primary.npub)
        let legacy = SyntheticAgentLegacyReader()
        legacy.set(KeychainLocalAgentSecretStore.identityService, "agent-primary", data: primary.scalar)
        let report = store.migrateLegacyAgents(hostRoot: root, reader: legacy)
        XCTAssertNotNil(report.pausedReason)
        XCTAssertTrue(legacy.readLog.isEmpty, "must never read legacy Keychain when DP Keychain prerequisites fail")
    }

    // MARK: - Multi-Agent Safe Resumable Verified Migration, Legacy Recovery & Zero Secret Reads for Status

    func testMultiAgentResumableVerifiedMigrationPreservesLegacyAndZeroStatusReads() async throws {
        let root = try makeTempDir("multi-migration")
        defer { try? FileManager.default.removeItem(at: root) }
        let hostRoot = root.appendingPathComponent("host", isDirectory: true)
        let homesRoot = root.appendingPathComponent("homes", isDirectory: true)
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: homesRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let primaryKey = try syntheticScalar(0x51)
        let secondaryId = UUID().uuidString.lowercased()
        let secondaryKey = try syntheticScalar(0x52)
        let primaryReceiptKey = Data((0..<32).map { UInt8($0 + 1) })
        let openRouterPrimary = Data("sk-or-v1-primary-legacy-key".utf8)

        // Seed existing agents.json + per-agent SQLite DBs as left by build 265.
        let primaryHome = homesRoot.appendingPathComponent("mac-agent", isDirectory: true)
        let secondaryHome = homesRoot.appendingPathComponent("researcher", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: secondaryHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let secondaryDBDir = hostRoot.appendingPathComponent("agents/\(secondaryId)", isDirectory: true)
        try FileManager.default.createDirectory(at: secondaryDBDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let primaryDB = try LocalAgentDatabase(path: hostRoot.appendingPathComponent("local-agent.sqlite").path)
        try primaryDB.setSetting("agent_npub", value: primaryKey.npub)
        try primaryDB.setSetting("account-settings-v1", value: "\"dummy-encrypted-receipt-marker\"")

        let secondaryDB = try LocalAgentDatabase(path: secondaryDBDir.appendingPathComponent("local-agent.sqlite").path)
        try secondaryDB.setSetting("agent_npub", value: secondaryKey.npub)

        let records: [[String: Any]] = [
            ["id": "primary", "name": "Mac agent", "slug": "primary", "baseFolder": primaryHome.path, "deviceId": "dev-1", "createdAt": "2026-12-01T00:00:00Z"],
            ["id": secondaryId, "name": "Researcher", "slug": "researcher", "baseFolder": secondaryHome.path, "separateState": true, "deviceId": "dev-1", "createdAt": "2026-12-02T00:00:00Z"],
        ]
        try JSONSerialization.data(withJSONObject: records).write(to: hostRoot.appendingPathComponent("agents.json"))

        // Populate legacy Keychain with both agents' credentials PLUS a human secret (which must NEVER be read).
        let legacy = SyntheticAgentLegacyReader()
        legacy.set(KeychainLocalAgentSecretStore.identityService, "agent-primary", data: primaryKey.scalar)
        legacy.set(KeychainLocalAgentSecretStore.providerService, "openrouter", data: openRouterPrimary)
        legacy.set(LocalAgentHostEngine.receiptService, primaryKey.pubHex, data: primaryReceiptKey)
        legacy.set(KeychainLocalAgentSecretStore.identityService, "agent-\(secondaryId)", data: secondaryKey.scalar)
        legacy.set("studio.otherstuff.ambulando.mac.identity-vault.v1", "device-secret", data: Data(repeating: 0xEE, count: 32))

        // Fail mid-migration with user cancel on secondary agent identity.
        legacy.setOverride(KeychainLocalAgentSecretStore.identityService, "agent-\(secondaryId)", result: .interactionDenied(errSecUserCanceled))

        let wrapping = SyntheticAgentWrappingKeyStore()
        let store = EncryptedLocalAgentSecretStore(hostRoot: hostRoot, wrappingKeys: wrapping)

        // Pass 1: primary's 3 slots migrate & verify; secondary denied -> circuit breaker latches!
        let pass1 = store.migrateLegacyAgents(hostRoot: hostRoot, reader: legacy)
        XCTAssertEqual(pass1.migratedCount, 3)
        XCTAssertNotNil(pass1.pausedReason)
        XCTAssertFalse(pass1.completed)

        // Circuit breaker prevents prompt loops on repeated calls.
        legacy.clearReadLog()
        let loopGuard = store.migrateLegacyAgents(hostRoot: hostRoot, reader: legacy)
        XCTAssertNotNil(loopGuard.pausedReason)
        XCTAssertTrue(legacy.readLog.isEmpty)

        // Resume after user grants access: already-migrated primary slots are NOT re-read!
        legacy.setOverride(KeychainLocalAgentSecretStore.identityService, "agent-\(secondaryId)", result: nil)
        store.resetMigrationCircuitBreaker()
        let pass2 = store.migrateLegacyAgents(hostRoot: hostRoot, reader: legacy)
        XCTAssertTrue(pass2.completed)
        XCTAssertEqual(pass2.migratedCount, 1)
        XCTAssertEqual(pass2.absentCount, 1) // openrouter-<secondaryId> absent
        XCTAssertEqual(pass2.skippedCount, 3)
        XCTAssertFalse(legacy.readLog.contains(where: { $0.contains("identity-vault") }), "agent host migration must never touch human services")

        // All legacy items stay intact for legacy recovery.
        XCTAssertEqual(legacy.items["\(KeychainLocalAgentSecretStore.identityService)::agent-primary"], primaryKey.scalar)
        XCTAssertEqual(legacy.items["\(KeychainLocalAgentSecretStore.providerService)::openrouter"], openRouterPrimary)
        XCTAssertEqual(legacy.items["\(LocalAgentHostEngine.receiptService)::\(primaryKey.pubHex)"], primaryReceiptKey)
        XCTAssertEqual(legacy.items["\(KeychainLocalAgentSecretStore.identityService)::agent-\(secondaryId)"], secondaryKey.scalar)

        // Boot LocalAgentHostEngine for both agents over migrated vault and verify ZERO wrapping-key reads on status checks!
        let enginePrimary = try LocalAgentHostEngine(privateRoot: hostRoot, secretStore: store, agentKey: "primary")
        let engineSecondary = try LocalAgentHostEngine(privateRoot: secondaryDBDir, protectedRoot: hostRoot, secretStore: store, agentKey: secondaryId)
        XCTAssertEqual(enginePrimary.identity.npub, primaryKey.npub)
        XCTAssertEqual(engineSecondary.identity.npub, secondaryKey.npub)

        wrapping.resetCounters()
        for _ in 0..<10 {
            let snapPrimary = try await enginePrimary.stateSnapshot()
            let snapSecondary = try await engineSecondary.stateSnapshot()
            XCTAssertTrue(snapPrimary.openRouterKeyStored)
            XCTAssertFalse(snapSecondary.openRouterKeyStored)
        }
        XCTAssertEqual(wrapping.loadKeyCalls, 0, "stateSnapshot status checks must not read wrapping key or decrypt secrets")
        XCTAssertEqual(wrapping.loadOrCreateCalls, 0)

        // Clear OpenRouter key and destroy secondary agent keys -> relaunch with intact legacy items MUST NOT resurrect!
        try await enginePrimary.clearOpenRouterAPIKey()
        try await engineSecondary.destroyKeys()

        legacy.clearReadLog()
        let relaunchedStore = EncryptedLocalAgentSecretStore(hostRoot: hostRoot, wrappingKeys: wrapping)
        let pass3 = relaunchedStore.migrateLegacyAgents(hostRoot: hostRoot, reader: legacy)
        XCTAssertTrue(pass3.completed)
        XCTAssertTrue(legacy.readLog.isEmpty, "cleared slots must never re-read or resurrect legacy Keychain items")
        XCTAssertFalse(relaunchedStore.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter"))
        XCTAssertFalse(relaunchedStore.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-\(secondaryId)"))
    }

    func testMigrationRejectsMismatchedAgentScalarWithoutCorruptingVault() throws {
        let root = try makeTempDir("mismatch-migration")
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try syntheticScalar(0x61)
        let wrong = try syntheticScalar(0x62)
        let db = try LocalAgentDatabase(path: root.appendingPathComponent("local-agent.sqlite").path)
        try db.setSetting("agent_npub", value: expected.npub)

        let legacy = SyntheticAgentLegacyReader()
        legacy.set(KeychainLocalAgentSecretStore.identityService, "agent-primary", data: wrong.scalar)

        let wrapping = SyntheticAgentWrappingKeyStore()
        let store = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)
        let report = store.migrateLegacyAgents(hostRoot: root, reader: legacy)
        XCTAssertFalse(report.completed)
        XCTAssertFalse(report.failedSlots.isEmpty)
        XCTAssertFalse(store.hasSecret(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary"))
    }

    // MARK: - Concurrency & Relaunch

    func testConcurrentMultiAgentOperationsAndRelaunch() async throws {
        let root = try makeTempDir("agent-concurrency")
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapping = SyntheticAgentWrappingKeyStore()
        let store = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)

        let primary = try syntheticScalar(0x71)
        let secondary = try syntheticScalar(0x72)
        try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary", data: primary.scalar)
        try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "agent-sec", data: secondary.scalar)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    try store.upsert(
                        service: KeychainLocalAgentSecretStore.providerService,
                        account: i % 2 == 0 ? "openrouter" : "openrouter-sec",
                        data: Data("sk-or-v1-concurrent-\(i)".utf8)
                    )
                    let s1 = try store.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary")
                    XCTAssertEqual(s1, primary.scalar)
                    let s2 = try store.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-sec")
                    XCTAssertEqual(s2, secondary.scalar)
                    _ = store.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter")
                }
            }
            try await group.waitForAll()
        }

        // Simulated relaunch verifies both identities, provider keys, and 0600 permissions.
        let relaunched = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)
        XCTAssertEqual(try relaunched.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-primary"), primary.scalar)
        XCTAssertEqual(try relaunched.read(service: KeychainLocalAgentSecretStore.identityService, account: "agent-sec"), secondary.scalar)
        XCTAssertTrue(relaunched.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter"))
        XCTAssertTrue(relaunched.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter-sec"))
        let attrs = try FileManager.default.attributesOfItem(atPath: relaunched.url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
}
