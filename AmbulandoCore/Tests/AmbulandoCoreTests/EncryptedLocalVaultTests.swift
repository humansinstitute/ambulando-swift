import Foundation
import Security
import XCTest
@testable import AmbulandoCore

/// Synthetic in-memory wrapping key store that simulates both Data Protection Keychain and login Keychain
/// wrapping key behavior, counts every key access per backend, and simulates interaction denial.
final class SyntheticWrappingKeyStore: VaultWrappingKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [VaultWrappingKeyBackend: Data] = [:]
    private var status: VaultSigningStatus
    var failWithError: Error?
    var failByBackend: [VaultWrappingKeyBackend: Error] = [:]
    private var denied = false
    private(set) var loadKeyCalls = 0
    private(set) var loadOrCreateCalls = 0
    private(set) var loadKeyCallsByBackend: [VaultWrappingKeyBackend: Int] = [:]
    private(set) var loadOrCreateCallsByBackend: [VaultWrappingKeyBackend: Int] = [:]

    init(
        key: Data? = nil,
        loginKey: Data? = nil,
        status: VaultSigningStatus = .ready(
            teamIdentifier: "TEAM123456",
            bundleIdentifier: "studio.otherstuff.ambulando.mac",
            accessGroup: "TEAM123456.studio.otherstuff.ambulando.mac"
        )
    ) {
        if let key {
            self.keys[.dataProtectionKeychain] = key
            if loginKey == nil, case .loginKeychainOnly = status {
                self.keys[.loginKeychain] = key
            }
        }
        if let loginKey {
            self.keys[.loginKeychain] = loginKey
        }
        self.status = status
    }

    func resetCounters() {
        lock.lock(); defer { lock.unlock() }
        loadKeyCalls = 0
        loadOrCreateCalls = 0
        loadKeyCallsByBackend = [:]
        loadOrCreateCallsByBackend = [:]
    }

    func signingStatus() -> VaultSigningStatus {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func setSigningStatus(_ next: VaultSigningStatus) {
        lock.lock(); defer { lock.unlock() }
        status = next
    }

    func setKey(_ data: Data?, for backend: VaultWrappingKeyBackend) {
        lock.lock(); defer { lock.unlock() }
        keys[backend] = data
    }

    func storedKey(for backend: VaultWrappingKeyBackend) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return keys[backend]
    }

    var isInteractionDenied: Bool {
        lock.lock(); defer { lock.unlock() }
        return denied
    }

    func resetInteractionCircuitBreaker() {
        lock.lock(); defer { lock.unlock() }
        denied = false
    }

    func loadKey(for backend: VaultWrappingKeyBackend) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if denied { throw LocalVaultError.keychainLocked }
        loadKeyCalls += 1
        loadKeyCallsByBackend[backend, default: 0] += 1
        if let err = failByBackend[backend] ?? failWithError {
            if case LocalVaultError.keychainLocked = err { denied = true }
            throw err
        }
        switch backend {
        case .dataProtectionKeychain:
            guard case .ready = status else {
                if case .unavailable(let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                if case .loginKeychainOnly(_, let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                throw LocalVaultError.signingPrerequisitesMissing("unavailable")
            }
        case .loginKeychain:
            guard status.isReady else {
                if case .unavailable(let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                throw LocalVaultError.signingPrerequisitesMissing("unavailable")
            }
        }
        return keys[backend]
    }

    func loadOrCreateKey(for backend: VaultWrappingKeyBackend) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if denied { throw LocalVaultError.keychainLocked }
        loadOrCreateCalls += 1
        loadOrCreateCallsByBackend[backend, default: 0] += 1
        if let err = failByBackend[backend] ?? failWithError {
            if case LocalVaultError.keychainLocked = err { denied = true }
            throw err
        }
        switch backend {
        case .dataProtectionKeychain:
            guard case .ready = status else {
                if case .unavailable(let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                if case .loginKeychainOnly(_, let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                throw LocalVaultError.signingPrerequisitesMissing("unavailable")
            }
        case .loginKeychain:
            if status.isDataProtectionReady {
                throw LocalVaultError.signingPrerequisitesMissing("provisioned builds must not create login Keychain wrapping keys")
            }
            guard status.isReady else {
                if case .unavailable(let reason) = status { throw LocalVaultError.signingPrerequisitesMissing(reason) }
                throw LocalVaultError.signingPrerequisitesMissing("unavailable")
            }
        }
        if let existing = keys[backend] { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        let created = Data(bytes)
        keys[backend] = created
        return created
    }

    func clearCachedKey() {}
}

/// Synthetic read-only legacy Mac login Keychain stand-in that tracks reads and simulates failures / user cancellation.
final class SyntheticLegacyKeychainReader: LegacyKeychainSecretReader, @unchecked Sendable {
    private let lock = NSLock()
    var items: [String: Data] = [:]
    var overrides: [String: LegacySecretReadResult] = [:]
    private(set) var readLog: [String] = []

    private func slotKey(_ service: String, _ account: String) -> String { "\(service)::\(account)" }

    func set(_ service: String, _ account: String, data: Data) {
        lock.lock(); defer { lock.unlock() }
        items[slotKey(service, account)] = data
    }

    func setOverride(_ service: String, _ account: String, result: LegacySecretReadResult?) {
        lock.lock(); defer { lock.unlock() }
        let k = slotKey(service, account)
        if let result { overrides[k] = result } else { overrides.removeValue(forKey: k) }
    }

    func clearReadLog() {
        lock.lock(); defer { lock.unlock() }
        readLog.removeAll()
    }

    func readLegacySecret(service: String, account: String) -> LegacySecretReadResult {
        lock.lock(); defer { lock.unlock() }
        let k = slotKey(service, account)
        readLog.append(k)
        if let override = overrides[k] { return override }
        if let data = items[k] { return .found(data) }
        return .notFound
    }
}

final class EncryptedLocalVaultTests: XCTestCase {
    private let macVaultSvc = "studio.otherstuff.ambulando.mac.identity-vault.v1"
    private let macSessionSvc = "studio.otherstuff.ambulando.mac.session.v1"
    private let macBgSvc = "studio.otherstuff.ambulando.mac.background-read.v1"
    private let agentIdentitySvc = "studio.otherstuff.ambulando.mac.agent-host.identity.v1"
    private let agentProviderSvc = "studio.otherstuff.ambulando.mac.agent-host.providers.v1"

    private func makeVault(
        dir: URL,
        wrapping: VaultWrappingKeyStore = SyntheticWrappingKeyStore(),
        bundleId: String = "studio.otherstuff.ambulando.mac"
    ) -> MacIdentityVaultStore {
        MacIdentityVaultStore(
            vaultURL: ProductionStorage.macSecretsVaultURL(dir),
            bundleIdentifier: bundleId,
            vaultSecretService: macVaultSvc,
            sessionService: macSessionSvc,
            backgroundReadService: macBgSvc,
            wrappingKeys: wrapping
        )
    }

    func testOneAutomaticPromptAcrossRacesFailuresAndRetries() {
        let budget = PersonalPromptBudget()
        let approvals = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 128) { _ in
            if budget.claim() { approvals.signal() } // simulate cancellation before caching
        }
        XCTAssertEqual(approvals.wait(timeout: .now()), .success)
        XCTAssertEqual(approvals.wait(timeout: .now()), .timedOut)
        XCTAssertFalse(budget.claim())
    }

    func testSeparateAgentEnvelopeIsInsertOnlyAndCannotUnlockPersonalData() throws {
        let dir = temporaryDirectory("agent-envelope")
        defer { try? FileManager.default.removeItem(at: dir) }
        let status = VaultSigningStatus.loginKeychainOnly(bundleIdentifier: "studio.otherstuff.ambulando.mac", reason: "test")
        let keys = SyntheticWrappingKeyStore(loginKey: Data(repeating: 81, count: 32), status: status)
        let personal = makeVault(dir: dir, wrapping: keys)
        let agent = Data(repeating: 82, count: 32)
        try personal.vaultSecrets.write(Data(repeating: 83, count: 32))
        XCTAssertNil(try personal.agentKey())
        XCTAssertThrowsError(try personal.preserveAgentKey(Data()))
        try personal.preserveAgentKey(agent)
        XCTAssertThrowsError(try personal.preserveAgentKey(Data(repeating: 84, count: 32)))
        XCTAssertEqual(try makeVault(dir: dir, wrapping: keys).agentKey(), agent)
        let bytes = try Data(contentsOf: ProductionStorage.macSecretsVaultURL(dir))
        XCTAssertNil(bytes.range(of: agent))
        XCTAssertNil(bytes.range(of: agent.base64EncodedData()))
        let wrong = makeVault(dir: dir, wrapping: SyntheticWrappingKeyStore(loginKey: agent, status: status))
        XCTAssertThrowsError(try wrong.vaultSecrets.read())
        XCTAssertThrowsError(try wrong.agentKey())
        XCTAssertEqual(try personal.vaultSecrets.read(), Data(repeating: 83, count: 32))
    }

    // MARK: - Authenticated Encryption, AAD Binding & Isolation

    func testAuthenticatedEncryptionBindsDomainServiceAccountAndMetadata() throws {
        let dir = temporaryDirectory("mac-vault-aad")
        let wrapping = SyntheticWrappingKeyStore()
        let store = makeVault(dir: dir, wrapping: wrapping)

        let secretA = Data("synthetic-device-secret-32-bytes".utf8)
        let sessionPayload = Data("synthetic-session-secret-payload".utf8)
        let bgPayload = Data("synthetic-bg-reader-secret-value".utf8)

        try store.vault.write(service: macVaultSvc, account: "device-secret", plaintext: secretA)
        try store.vault.write(service: macSessionSvc, account: "session", plaintext: sessionPayload, metadata: ["publicKeyHex": TestKeys.pubkeyHex])
        try store.vault.write(service: macBgSvc, account: "reader", plaintext: bgPayload, metadata: ["publicKeyHex": TestKeys.pubkeyHex])

        // Verify permissions (0600 file, 0700 dir) and zero plaintext leakage on disk.
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: store.vault.url.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: store.vault.url.deletingLastPathComponent().path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        let rawFile = try Data(contentsOf: store.vault.url)
        let rawText = String(decoding: rawFile, as: UTF8.self)
        XCTAssertFalse(rawText.contains("synthetic-device-secret"), "plaintext must never appear on disk")
        XCTAssertFalse(rawText.contains("synthetic-session-secret"), "plaintext must never appear on disk")
        XCTAssertFalse(rawText.contains(secretA.base64EncodedString()), "base64 plaintext must never appear on disk")

        // Round-trip reads succeed.
        XCTAssertEqual(try store.vault.read(service: macVaultSvc, account: "device-secret"), secretA)
        XCTAssertEqual(try store.vault.read(service: macSessionSvc, account: "session"), sessionPayload)
        XCTAssertEqual(try store.vault.read(service: macBgSvc, account: "reader"), bgPayload)

        // Wrong wrapping key fails authentication.
        let wrongWrapping = SyntheticWrappingKeyStore(key: Data(repeating: 0xCC, count: 32))
        let wrongKeyStore = makeVault(dir: dir, wrapping: wrongWrapping)
        XCTAssertThrowsError(try wrongKeyStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            XCTAssertEqual(err as? LocalVaultError, .authenticationFailed)
        }

        // Different domain fails closed with corruptedVault (domain mismatch).
        let otherDomainStore = makeVault(dir: dir, wrapping: wrapping, bundleId: "studio.otherstuff.ambulando.mac.other")
        XCTAssertThrowsError(try otherDomainStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            guard case .corruptedVault(let detail) = err as? LocalVaultError else {
                return XCTFail("Expected corruptedVault domain mismatch, got \(err)")
            }
            XCTAssertTrue(detail.contains("domain mismatch"))
        }

        // Swapping ciphertext between service/account slots fails authentication (AAD + HKDF binding).
        let tamperedURL = dir.appendingPathComponent("Identity/tampered-swap.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: rawFile) as? [String: Any])
        var entries = try XCTUnwrap(json["entries"] as? [String: [String: Any]])
        let sessionSlotKey = EncryptedLocalVault.slotKey(service: macSessionSvc, account: "session")
        let readerSlotKey = EncryptedLocalVault.slotKey(service: macBgSvc, account: "reader")
        var forgedReader = try XCTUnwrap(entries[readerSlotKey])
        let realSession = try XCTUnwrap(entries[sessionSlotKey])
        forgedReader["ciphertext"] = realSession["ciphertext"]
        forgedReader["salt"] = realSession["salt"]
        entries[readerSlotKey] = forgedReader
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: tamperedURL)

        let swappedVault = EncryptedLocalVault(
            url: tamperedURL,
            domain: store.vault.domain,
            allowedServices: store.vault.allowedServices,
            wrappingKeys: wrapping
        )
        XCTAssertThrowsError(try swappedVault.read(service: macBgSvc, account: "reader")) { err in
            XCTAssertEqual(err as? LocalVaultError, .authenticationFailed)
        }

        // Tampering non-secret AAD-bound metadata fails authentication.
        let tamperedMetaURL = dir.appendingPathComponent("Identity/tampered-meta.json")
        var metaJson = try XCTUnwrap(JSONSerialization.jsonObject(with: rawFile) as? [String: Any])
        var metaEntries = try XCTUnwrap(metaJson["entries"] as? [String: [String: Any]])
        var forgedMetaReader = try XCTUnwrap(metaEntries[readerSlotKey])
        forgedMetaReader["metadata"] = ["publicKeyHex": String(repeating: "ff", count: 32)]
        metaEntries[readerSlotKey] = forgedMetaReader
        metaJson["entries"] = metaEntries
        try JSONSerialization.data(withJSONObject: metaJson).write(to: tamperedMetaURL)

        let metaTamperedVault = EncryptedLocalVault(
            url: tamperedMetaURL,
            domain: store.vault.domain,
            allowedServices: store.vault.allowedServices,
            wrappingKeys: wrapping
        )
        XCTAssertThrowsError(try metaTamperedVault.read(service: macBgSvc, account: "reader")) { err in
            XCTAssertEqual(err as? LocalVaultError, .authenticationFailed)
        }

        // Corrupted JSON file fails closed and is NEVER overwritten on subsequent writes.
        let corruptURL = dir.appendingPathComponent("Identity/corrupt.json")
        let garbage = Data("{\"version\":1,\"broken".utf8)
        try garbage.write(to: corruptURL)
        let corruptVault = EncryptedLocalVault(
            url: corruptURL,
            domain: store.vault.domain,
            allowedServices: store.vault.allowedServices,
            wrappingKeys: wrapping
        )
        XCTAssertThrowsError(try corruptVault.write(service: macVaultSvc, account: "device-secret", plaintext: secretA)) { err in
            guard case .corruptedVault = err as? LocalVaultError else {
                return XCTFail("Expected corruptedVault, got \(err)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: corruptURL), garbage, "damaged vault file must never be overwritten")
    }

    func testServiceAllowlistAndSigningPrerequisitesEnforceAppHelperIsolation() throws {
        let dir = temporaryDirectory("mac-vault-isolation")
        let wrapping = SyntheticWrappingKeyStore()
        let store = makeVault(dir: dir, wrapping: wrapping)

        // Mac app vault explicitly refuses agent-host services.
        for forbidden in [agentIdentitySvc, agentProviderSvc, "studio.otherstuff.ambulando.mac.agent-host.settings.v1"] {
            XCTAssertThrowsError(try store.vault.write(service: forbidden, account: "agent-primary", plaintext: Data("x".utf8))) { err in
                guard case .serviceNotAllowed = err as? LocalVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(forbidden), got \(err)")
                }
            }
            XCTAssertThrowsError(try store.vault.read(service: forbidden, account: "agent-primary")) { err in
                guard case .serviceNotAllowed = err as? LocalVaultError else {
                    return XCTFail("Expected serviceNotAllowed for \(forbidden), got \(err)")
                }
            }
            XCTAssertFalse(store.vault.hasEntry(service: forbidden, account: "agent-primary"))
        }

        // Signing prerequisite evaluation rules.
        let adHoc = MacCodeSigningPrerequisiteChecker.evaluate(
            teamIdentifier: nil,
            signingIdentifier: "studio.otherstuff.ambulando.mac",
            applicationIdentifier: nil,
            keychainAccessGroups: [],
            expectedBundleIdentifier: "studio.otherstuff.ambulando.mac",
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        XCTAssertFalse(adHoc.isDataProtectionReady)
        XCTAssertTrue(adHoc.isReady, "ad-hoc build with matching bundle ID can use login-Keychain vault mode")
        XCTAssertEqual(adHoc.preferredBackend, .loginKeychain)

        let missingEntitlement = MacCodeSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "TEAM123456",
            signingIdentifier: "studio.otherstuff.ambulando.mac",
            applicationIdentifier: nil,
            keychainAccessGroups: [],
            expectedBundleIdentifier: "studio.otherstuff.ambulando.mac",
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        XCTAssertFalse(missingEntitlement.isDataProtectionReady)
        XCTAssertTrue(missingEntitlement.isReady, "signed build without provisioning profile uses login-Keychain vault mode")
        XCTAssertEqual(missingEntitlement.preferredBackend, .loginKeychain)

        let mismatchedBundle = MacCodeSigningPrerequisiteChecker.evaluate(
            teamIdentifier: nil,
            signingIdentifier: "studio.otherstuff.ambulando.mac.agent-host",
            applicationIdentifier: nil,
            keychainAccessGroups: [],
            expectedBundleIdentifier: "studio.otherstuff.ambulando.mac",
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        XCTAssertFalse(mismatchedBundle.isReady, "ad-hoc build with mismatched bundle ID must fail closed")

        let crossBoundary = MacCodeSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "TEAM123456",
            signingIdentifier: "studio.otherstuff.ambulando.mac",
            applicationIdentifier: "TEAM123456.studio.otherstuff.ambulando.mac",
            keychainAccessGroups: [
                "TEAM123456.studio.otherstuff.ambulando.mac",
                "TEAM123456.studio.otherstuff.ambulando.mac.agent-host",
            ],
            expectedBundleIdentifier: "studio.otherstuff.ambulando.mac",
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        XCTAssertFalse(crossBoundary.isReady, "app must never share the helper's keychain access group")
        XCTAssertFalse(crossBoundary.isDataProtectionReady)

        let ready = MacCodeSigningPrerequisiteChecker.evaluate(
            teamIdentifier: "TEAM123456",
            signingIdentifier: "studio.otherstuff.ambulando.mac",
            applicationIdentifier: "TEAM123456.studio.otherstuff.ambulando.mac",
            keychainAccessGroups: ["TEAM123456.studio.otherstuff.ambulando.mac"],
            expectedBundleIdentifier: "studio.otherstuff.ambulando.mac",
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        XCTAssertEqual(ready, .ready(
            teamIdentifier: "TEAM123456",
            bundleIdentifier: "studio.otherstuff.ambulando.mac",
            accessGroup: "TEAM123456.studio.otherstuff.ambulando.mac"
        ))
        XCTAssertTrue(ready.isDataProtectionReady)

        // Unsatisfied signing boundary (.unavailable) fails closed: no plaintext file, zero legacy Keychain reads.
        let unentitledWrapping = SyntheticWrappingKeyStore(status: .unavailable(reason: "cross-boundary group"))
        let unentitledDir = temporaryDirectory("mac-vault-unentitled")
        let unentitledStore = makeVault(dir: unentitledDir, wrapping: unentitledWrapping)
        XCTAssertThrowsError(try unentitledStore.vault.write(service: macVaultSvc, account: "device-secret", plaintext: Data(repeating: 1, count: 32))) { err in
            guard case .signingPrerequisitesMissing = err as? LocalVaultError else {
                return XCTFail("Expected signingPrerequisitesMissing, got \(err)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: unentitledStore.vault.url.path), "no fallback file written")

        // Create fake vault.json so migration would normally run, and verify 0 legacy reads happen when signing boundary fails.
        let identityDir = ProductionStorage.vaultURL(unentitledDir).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: identityDir, withIntermediateDirectories: true)
        try Data("{\"version\":1}".utf8).write(to: ProductionStorage.vaultURL(unentitledDir))
        let legacy = SyntheticLegacyKeychainReader()
        legacy.set(macVaultSvc, "device-secret", data: Data(repeating: 0xAA, count: 32))
        let report = unentitledStore.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacy)
        XCTAssertNotNil(report.pausedReason)
        XCTAssertTrue(legacy.readLog.isEmpty, "must never touch legacy Keychain when signing boundary fails")
    }

    // MARK: - PIN, Trusted Session, Lock/Revocation, Background Reader & Zero Secret Reads for Status

    func testPINTrustedSessionLockRevocationBackgroundReaderAndZeroStatusSecretReads() async throws {
        let dir = temporaryDirectory("mac-vault-identity")
        let wrapping = SyntheticWrappingKeyStore()
        let origin = try TowerOrigin("https://tower.example")

        // First launch: import synthetic identity with PIN, enable background read.
        do {
            let store = makeVault(dir: dir, wrapping: wrapping)
            let identity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: store.vaultSecrets,
                background: store.backgroundCredentials,
                session: store.sessionKeys
            )
            let state = try await identity.importIdentity(nsec: TestKeys.nsec, pin: TestKeys.pin)
            XCTAssertEqual(state, .unlocked(npub: TestKeys.npub))
            try await identity.enableBackgroundRead(origin: origin, workspaceIds: [Fixtures.workspaceId])

            // Status check backgroundReadEnabled must do ZERO wrapping-key reads / decryptions!
            wrapping.resetCounters()
            for _ in 0..<10 {
                let enabled = await identity.backgroundReadEnabled
                XCTAssertTrue(enabled)
            }
            XCTAssertEqual(wrapping.loadKeyCalls, 0, "status check must not read wrapping key or decrypt secrets")
            XCTAssertEqual(wrapping.loadOrCreateCalls, 0)
        }

        // Simulated relaunch #1: trusted session resumes without PIN, background reader loads.
        do {
            let store = makeVault(dir: dir, wrapping: wrapping)
            let identity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: store.vaultSecrets,
                background: store.backgroundCredentials,
                session: store.sessionKeys
            )
            let resumed = await identity.resumeSession()
            XCTAssertTrue(resumed)
            let state = await identity.state
            XCTAssertEqual(state, .unlocked(npub: TestKeys.npub))
            let event = try await identity.sign(NostrEventTemplate(kind: 1, tags: [], content: "relaunched", createdAt: 100))
            XCTAssertTrue(SignatureVerifier.verify(event))

            // Manual lock revokes both session and background read.
            let lockedState = await identity.lock()
            XCTAssertEqual(lockedState, .locked(npub: TestKeys.npub))
            let canRead = await identity.canReadWhileLocked
            XCTAssertFalse(canRead)
            let bgEnabled = await identity.backgroundReadEnabled
            XCTAssertFalse(bgEnabled)
        }

        // Simulated relaunch #2 after manual lock: ZERO wrapping key reads on startup status/resume!
        do {
            wrapping.resetCounters()
            let store = makeVault(dir: dir, wrapping: wrapping)
            let identity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: store.vaultSecrets,
                background: store.backgroundCredentials,
                session: store.sessionKeys
            )
            let resumed = await identity.resumeSession()
            XCTAssertFalse(resumed)
            let bgLoaded = await identity.loadBackgroundRead()
            XCTAssertFalse(bgLoaded)
            let bgEnabled = await identity.backgroundReadEnabled
            XCTAssertFalse(bgEnabled)
            XCTAssertEqual(wrapping.loadKeyCalls, 0, "locked/revoked relaunch must not read wrapping key")
            XCTAssertEqual(wrapping.loadOrCreateCalls, 0)

            // Wrong PIN rejected; correct PIN unlocks using encrypted device-secret.
            do {
                _ = try await identity.unlock(pin: "000000")
                XCTFail("wrong PIN must fail")
            } catch {
                XCTAssertEqual(error as? IdentityError, .invalidVault)
            }
            let unlocked = try await identity.unlock(pin: TestKeys.pin)
            XCTAssertEqual(unlocked, .unlocked(npub: TestKeys.npub))

            // Re-enable background read and verify ReadPolicy still refuses non-GET / wrong host while locked.
            try await identity.enableBackgroundRead(origin: origin, workspaceIds: [Fixtures.workspaceId])
            // Simulate locked relaunch where session was ended (disconnect) but background read remains enabled.
            try await identity.endSession()
        }

        do {
            let store = makeVault(dir: dir, wrapping: wrapping)
            let identity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: store.vaultSecrets,
                background: store.backgroundCredentials,
                session: store.sessionKeys
            )
            let resumed = await identity.resumeSession()
            XCTAssertFalse(resumed, "ended session must not resume")
            let bgLoaded = await identity.loadBackgroundRead()
            XCTAssertTrue(bgLoaded, "background reader loads for read-only GETs")
            let allowedGet = NostrEventTemplate(
                kind: NIP98.kind,
                tags: [["u", "https://tower.example/api/v4/flightdeck-pg/workspaces/\(Fixtures.workspaceId)/scopes"], ["method", "GET"]],
                content: ""
            )
            let signed = try await identity.sign(allowedGet)
            XCTAssertTrue(SignatureVerifier.verify(signed))
            let forbiddenPost = NostrEventTemplate(
                kind: NIP98.kind,
                tags: [["u", "https://tower.example/api/v4/flightdeck-pg/workspaces/\(Fixtures.workspaceId)/scopes"], ["method", "POST"]],
                content: ""
            )
            do {
                _ = try await identity.sign(forbiddenPost)
                XCTFail("background reader must refuse POST")
            } catch {
                XCTAssertEqual(error as? IdentityError, .locked)
            }
        }
    }

    // MARK: - Safe Resumable Verified Migration, Failures, Legacy Recovery & No Prompt Loops

    func testSafeResumableVerifiedMigrationPreservesLegacyAndPreventsPromptLoops() async throws {
        let dir = temporaryDirectory("mac-vault-migration")
        let identityDir = ProductionStorage.vaultURL(dir).deletingLastPathComponent()

        // Seed a realistic legacy install (vault.json created with legacy device-secret + legacy session + legacy background read).
        let legacySecrets = MemorySecretStore()
        let legacySession = MemorySessionStore()
        let legacyBg = MemoryBackgroundStore()
        let origin = try TowerOrigin("https://tower.example")
        do {
            let legacyIdentity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: legacySecrets,
                background: legacyBg,
                session: legacySession
            )
            try await legacyIdentity.importIdentity(nsec: TestKeys.nsec, pin: TestKeys.pin)
            try await legacyIdentity.enableBackgroundRead(origin: origin, workspaceIds: [Fixtures.workspaceId])
        }

        let legacyDeviceSecret = try XCTUnwrap(try legacySecrets.read())
        let legacySessionData = try JSONEncoder().encode(try XCTUnwrap(try legacySession.read()))
        let legacyBgData = try JSONEncoder().encode(try XCTUnwrap(try legacyBg.read()))

        let legacyReader = SyntheticLegacyKeychainReader()
        legacyReader.set(macVaultSvc, "device-secret", data: legacyDeviceSecret)
        legacyReader.set(macSessionSvc, "session", data: legacySessionData)
        legacyReader.set(macBgSvc, "reader", data: legacyBgData)
        // Simulate user clicking Cancel on the second slot (session).
        legacyReader.setOverride(macSessionSvc, "session", result: .interactionDenied(errSecUserCanceled))

        let wrapping = SyntheticWrappingKeyStore()
        let store = makeVault(dir: dir, wrapping: wrapping)

        // Pass 1: slot 1 migrates & verifies; slot 2 denied -> pauses immediately, slot 3 untouched!
        let pass1 = store.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertEqual(pass1.migratedCount, 1)
        XCTAssertNotNil(pass1.pausedReason)
        XCTAssertFalse(pass1.completed)
        XCTAssertEqual(legacyReader.readLog, ["\(macVaultSvc)::device-secret", "\(macSessionSvc)::session"])

        // Repeated call in same process: circuit breaker stops prompt loops (0 legacy reads!).
        legacyReader.clearReadLog()
        let passLoopGuard = store.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertNotNil(passLoopGuard.pausedReason)
        XCTAssertTrue(legacyReader.readLog.isEmpty, "circuit breaker must prevent legacy prompt loops")

        // Resume after user allows access: slot 1 is NOT re-read; slots 2 and 3 migrate & verify!
        legacyReader.setOverride(macSessionSvc, "session", result: nil)
        store.vault.resetMigrationCircuitBreaker()
        let pass2 = store.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(pass2.completed)
        XCTAssertNil(pass2.pausedReason)
        XCTAssertEqual(pass2.migratedCount, 2)
        XCTAssertEqual(pass2.skippedCount, 1)
        XCTAssertEqual(legacyReader.readLog, ["\(macSessionSvc)::session", "\(macBgSvc)::reader"])

        // Legacy items remain completely intact for legacy recovery!
        XCTAssertEqual(legacyReader.items["\(macVaultSvc)::device-secret"], legacyDeviceSecret)
        XCTAssertEqual(legacyReader.items["\(macSessionSvc)::session"], legacySessionData)
        XCTAssertEqual(legacyReader.items["\(macBgSvc)::reader"], legacyBgData)

        // Relaunch over migrated encrypted vault: 0 legacy reads, session resumes, background read loads, PIN unlocks!
        legacyReader.clearReadLog()
        let relaunchedStore = makeVault(dir: dir, wrapping: wrapping)
        let pass3 = relaunchedStore.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(pass3.completed)
        XCTAssertTrue(legacyReader.readLog.isEmpty, "completed migration must never read legacy Keychain again")

        let identity = IdentityService(
            vaultURL: ProductionStorage.vaultURL(dir),
            secrets: relaunchedStore.vaultSecrets,
            background: relaunchedStore.backgroundCredentials,
            session: relaunchedStore.sessionKeys
        )
        let resumed = await identity.resumeSession()
        XCTAssertTrue(resumed)
        let bgLoaded = await identity.loadBackgroundRead()
        XCTAssertTrue(bgLoaded)
        // Lock and verify relaunch NEVER resurrects session/background from preserved legacy Keychain!
        _ = await identity.lock()
        let afterLockStore = makeVault(dir: dir, wrapping: wrapping)
        _ = afterLockStore.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(legacyReader.readLog.isEmpty)
        let afterLockIdentity = IdentityService(
            vaultURL: ProductionStorage.vaultURL(dir),
            secrets: afterLockStore.vaultSecrets,
            background: afterLockStore.backgroundCredentials,
            session: afterLockStore.sessionKeys
        )
        let resumedAfterLock = await afterLockIdentity.resumeSession()
        XCTAssertFalse(resumedAfterLock)
        let unlockedWithPIN = try await afterLockIdentity.unlock(pin: TestKeys.pin)
        XCTAssertEqual(unlockedWithPIN, .unlocked(npub: TestKeys.npub))
    }

    func testMigrationSkipsRevokedLegacySessionAndBackgroundAndRejectsInvalidLegacySecret() async throws {
        let dir = temporaryDirectory("mac-vault-revoked-migration")
        let identityDir = ProductionStorage.vaultURL(dir).deletingLastPathComponent()
        let legacySecrets = MemorySecretStore()
        do {
            let legacyIdentity = IdentityService(vaultURL: ProductionStorage.vaultURL(dir), secrets: legacySecrets)
            try await legacyIdentity.importIdentity(nsec: TestKeys.nsec, pin: TestKeys.pin)
        }
        // Write revocation markers as if user manually locked before upgrade.
        try Data("revoked".utf8).write(to: identityDir.appendingPathComponent("session.revoked"))
        try Data("revoked".utf8).write(to: identityDir.appendingPathComponent("background-read.revoked"))

        let legacyReader = SyntheticLegacyKeychainReader()
        legacyReader.set(macVaultSvc, "device-secret", data: try XCTUnwrap(try legacySecrets.read()))
        legacyReader.set(macSessionSvc, "session", data: Data("stale-session".utf8))
        legacyReader.set(macBgSvc, "reader", data: Data("stale-bg".utf8))

        let wrapping = SyntheticWrappingKeyStore()
        let store = makeVault(dir: dir, wrapping: wrapping)
        let report = store.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(report.completed)
        XCTAssertEqual(report.migratedCount, 1)
        XCTAssertEqual(report.skippedCount, 2)
        XCTAssertEqual(legacyReader.readLog, ["\(macVaultSvc)::device-secret"], "revoked legacy items must not be read or migrated")
        XCTAssertFalse(store.vault.hasEntry(service: macSessionSvc, account: "session"))
        XCTAssertFalse(store.vault.hasEntry(service: macBgSvc, account: "reader"))

        // Invalid legacy device-secret length fails validation cleanly without marking migrated.
        let badDir = temporaryDirectory("mac-vault-bad-legacy")
        let badIdentityDir = ProductionStorage.vaultURL(badDir).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: badIdentityDir, withIntermediateDirectories: true)
        try Data("{\"version\":1}".utf8).write(to: ProductionStorage.vaultURL(badDir))
        let badLegacy = SyntheticLegacyKeychainReader()
        badLegacy.set(macVaultSvc, "device-secret", data: Data("too-short".utf8))
        let badStore = makeVault(dir: badDir, wrapping: wrapping)
        let badReport = badStore.migrateLegacyIfNeeded(identityDirectory: badIdentityDir, reader: badLegacy)
        XCTAssertFalse(badReport.completed)
        XCTAssertFalse(badReport.failedSlots.isEmpty)
        XCTAssertFalse(badStore.vault.hasEntry(service: macVaultSvc, account: "device-secret"))
    }

    // MARK: - Concurrency & Relaunch

    func testConcurrentVaultOperationsMaintainIntegrityAcrossRelaunch() async throws {
        let dir = temporaryDirectory("mac-vault-concurrency")
        let wrapping = SyntheticWrappingKeyStore()
        let store = makeVault(dir: dir, wrapping: wrapping)
        let deviceSecret = Data((0..<32).map { UInt8($0) })
        try store.vault.write(service: macVaultSvc, account: "device-secret", plaintext: deviceSecret)

        let vaultSvc = macVaultSvc
        let sessionSvc = macSessionSvc
        let bgSvc = macBgSvc
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let sessionBytes = Data("session-iteration-\(i)".utf8)
                    let bgBytes = Data("bg-iteration-\(i)".utf8)
                    try store.vault.write(service: sessionSvc, account: "session", plaintext: sessionBytes, metadata: ["iter": "\(i)"])
                    _ = try store.vault.read(service: vaultSvc, account: "device-secret")
                    try store.vault.write(service: bgSvc, account: "reader", plaintext: bgBytes, metadata: ["iter": "\(i)"])
                    _ = store.vault.hasEntry(service: sessionSvc, account: "session")
                    _ = store.vault.metadata(service: bgSvc, account: "reader")
                }
            }
            try await group.waitForAll()
        }

        // Simulated relaunch verifies vault integrity, file permissions, and decryptability.
        let relaunched = makeVault(dir: dir, wrapping: wrapping)
        XCTAssertEqual(try relaunched.vault.read(service: macVaultSvc, account: "device-secret"), deviceSecret)
        XCTAssertNotNil(try relaunched.vault.read(service: macSessionSvc, account: "session"))
        XCTAssertNotNil(try relaunched.vault.read(service: macBgSvc, account: "reader"))
        let attrs = try FileManager.default.attributesOfItem(atPath: relaunched.vault.url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    // MARK: - Ad-Hoc Login-Keychain Mode, Anti-Downgrade & Verified Upgrade to DPK

    func testAdHocLoginKeychainVaultLifecycleMigrationAndCircuitBreaker() async throws {
        let dir = temporaryDirectory("mac-vault-adhoc")
        let identityDir = ProductionStorage.vaultURL(dir).deletingLastPathComponent()

        // Seed legacy pre-266 identity + session.
        let legacySecrets = MemorySecretStore()
        let legacySession = MemorySessionStore()
        do {
            let legacyIdentity = IdentityService(
                vaultURL: ProductionStorage.vaultURL(dir),
                secrets: legacySecrets,
                session: legacySession
            )
            try await legacyIdentity.importIdentity(nsec: TestKeys.nsec, pin: TestKeys.pin)
        }
        let legacyDeviceSecret = try XCTUnwrap(try legacySecrets.read())
        let legacySessionData = try JSONEncoder().encode(try XCTUnwrap(try legacySession.read()))

        let legacyReader = SyntheticLegacyKeychainReader()
        legacyReader.set(macVaultSvc, "device-secret", data: legacyDeviceSecret)
        legacyReader.set(macSessionSvc, "session", data: legacySessionData)

        let adHocStatus: VaultSigningStatus = .loginKeychainOnly(
            bundleIdentifier: "studio.otherstuff.ambulando.mac",
            reason: "ad-hoc local build"
        )
        let wrapping = SyntheticWrappingKeyStore(status: adHocStatus)
        let store = makeVault(dir: dir, wrapping: wrapping)

        // Safe migration succeeds in ad-hoc mode using ONLY the loginKeychain backend.
        let report = store.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(report.completed)
        XCTAssertEqual(report.migratedCount, 2)
        XCTAssertEqual(store.vault.storedBackend(), .loginKeychain)
        XCTAssertEqual(wrapping.loadOrCreateCallsByBackend[.loginKeychain], 1)
        XCTAssertNil(wrapping.loadOrCreateCallsByBackend[.dataProtectionKeychain])

        // Verify zero plaintext on disk and 0600 permissions.
        let rawText = String(decoding: try Data(contentsOf: store.vault.url), as: UTF8.self)
        XCTAssertFalse(rawText.contains(legacyDeviceSecret.base64EncodedString()))
        XCTAssertTrue(rawText.contains("\"login_keychain\""))

        // Simulated relaunch of ad-hoc build: 0 legacy reads, session resumes cleanly.
        legacyReader.clearReadLog()
        wrapping.resetCounters()
        let relaunched = makeVault(dir: dir, wrapping: wrapping)
        let pass2 = relaunched.migrateLegacyIfNeeded(identityDirectory: identityDir, reader: legacyReader)
        XCTAssertTrue(pass2.completed)
        XCTAssertTrue(legacyReader.readLog.isEmpty)
        XCTAssertEqual(wrapping.loadKeyCalls, 0, "completed migration must not touch Keychain")

        let identity = IdentityService(
            vaultURL: ProductionStorage.vaultURL(dir),
            secrets: relaunched.vaultSecrets,
            background: relaunched.backgroundCredentials,
            session: relaunched.sessionKeys
        )
        let resumed = await identity.resumeSession()
        XCTAssertTrue(resumed)
        let state = await identity.state
        XCTAssertEqual(state, .unlocked(npub: TestKeys.npub))

        // Interaction denial circuit breaker: clicking Deny once prevents repeated prompts on subsequent reads.
        wrapping.resetCounters()
        wrapping.failByBackend[.loginKeychain] = LocalVaultError.keychainLocked
        XCTAssertThrowsError(try relaunched.vault.read(service: macSessionSvc, account: "session")) { err in
            XCTAssertEqual(err as? LocalVaultError, .keychainLocked)
        }
        XCTAssertEqual(wrapping.loadKeyCalls, 1)
        XCTAssertTrue(relaunched.vault.isInteractionDenied)
        XCTAssertThrowsError(try relaunched.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            XCTAssertEqual(err as? LocalVaultError, .keychainLocked)
        }
        XCTAssertEqual(wrapping.loadKeyCalls, 1, "circuit breaker must block repeated Keychain reads after denial")

        // Resetting circuit breaker (e.g. explicit user PIN unlock) restores normal access.
        wrapping.failByBackend.removeAll()
        relaunched.vault.resetMigrationCircuitBreaker()
        XCTAssertFalse(relaunched.vault.isInteractionDenied)
        XCTAssertEqual(try relaunched.vault.read(service: macVaultSvc, account: "device-secret"), legacyDeviceSecret)
    }

    func testRefusesSilentDowngradeOfDPKVaultIncludingLegacyBuild266Format() throws {
        let dir = temporaryDirectory("mac-vault-no-downgrade")
        let dpkWrapping = SyntheticWrappingKeyStore()
        let dpkStore = makeVault(dir: dir, wrapping: dpkWrapping)
        let secret = Data(repeating: 0x5A, count: 32)
        try dpkStore.vault.write(service: macVaultSvc, account: "device-secret", plaintext: secret)
        XCTAssertEqual(dpkStore.vault.storedBackend(), .dataProtectionKeychain)

        let originalBytes = try Data(contentsOf: dpkStore.vault.url)

        // Opening a DPK vault with an ad-hoc build MUST fail closed on read, write, delete, checkCompatibility & migrate.
        let adHocWrapping = SyntheticWrappingKeyStore(
            status: .loginKeychainOnly(bundleIdentifier: "studio.otherstuff.ambulando.mac", reason: "ad-hoc build")
        )
        let adHocStore = makeVault(dir: dir, wrapping: adHocWrapping)

        XCTAssertThrowsError(try adHocStore.vault.checkCompatibility()) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused, got \(err)")
            }
        }
        XCTAssertThrowsError(try adHocStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused, got \(err)")
            }
        }
        XCTAssertThrowsError(try adHocStore.vault.write(service: macSessionSvc, account: "session", plaintext: Data("x".utf8))) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused, got \(err)")
            }
        }
        XCTAssertThrowsError(try adHocStore.vault.delete(service: macVaultSvc, account: "device-secret")) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused, got \(err)")
            }
        }
        let legacyReader = SyntheticLegacyKeychainReader()
        let migReport = adHocStore.vault.migrateLegacySlots(
            [LegacyMigrationSlot(service: macVaultSvc, account: "device-secret")],
            from: legacyReader
        )
        XCTAssertNotNil(migReport.pausedReason)
        XCTAssertTrue(legacyReader.readLog.isEmpty)
        XCTAssertEqual(adHocWrapping.loadOrCreateCalls, 0, "must never create a login Keychain key for a DPK vault")
        XCTAssertEqual(try Data(contentsOf: dpkStore.vault.url), originalBytes, "DPK vault bytes must remain completely untouched")

        // Also verify pre-267 (build 266) vault JSON without `wrappingKeyBackend` key is treated as DPK and never downgraded.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: originalBytes) as? [String: Any])
        json.removeValue(forKey: "wrappingKeyBackend")
        let build266Bytes = try JSONSerialization.data(withJSONObject: json)
        try build266Bytes.write(to: dpkStore.vault.url)

        XCTAssertEqual(adHocStore.vault.storedBackend(), .dataProtectionKeychain)
        XCTAssertThrowsError(try adHocStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused for build-266 vault without backend key, got \(err)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: dpkStore.vault.url), build266Bytes)
        // Provisioned build still opens build-266 vault cleanly!
        XCTAssertEqual(try dpkStore.vault.read(service: macVaultSvc, account: "device-secret"), secret)
    }

    func testSafeVerifiedUpgradeFromLoginKeychainToDPKAndRollbackOnFailure() throws {
        let dir = temporaryDirectory("mac-vault-upgrade")
        let secret = Data(repeating: 0x7B, count: 32)
        let sessionData = Data("session-upgrade-payload".utf8)

        // Create vault in ad-hoc login-Keychain mode.
        let sharedWrapping = SyntheticWrappingKeyStore(
            status: .loginKeychainOnly(bundleIdentifier: "studio.otherstuff.ambulando.mac", reason: "ad-hoc")
        )
        let adHocStore = makeVault(dir: dir, wrapping: sharedWrapping)
        try adHocStore.vault.write(service: macVaultSvc, account: "device-secret", plaintext: secret)
        try adHocStore.vault.write(service: macSessionSvc, account: "session", plaintext: sessionData, metadata: ["publicKeyHex": TestKeys.pubkeyHex])
        XCTAssertEqual(adHocStore.vault.storedBackend(), .loginKeychain)
        let beforeUpgradeBytes = try Data(contentsOf: adHocStore.vault.url)

        // Switch to provisioned DPK build, but simulate user denying the old login Keychain key -> safe abort, zero data loss!
        sharedWrapping.setSigningStatus(.ready(
            teamIdentifier: "TEAM123456",
            bundleIdentifier: "studio.otherstuff.ambulando.mac",
            accessGroup: "TEAM123456.studio.otherstuff.ambulando.mac"
        ))
        sharedWrapping.failByBackend[.loginKeychain] = LocalVaultError.keychainLocked
        let provisionedStore = makeVault(dir: dir, wrapping: sharedWrapping)
        XCTAssertThrowsError(try provisionedStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            XCTAssertEqual(err as? LocalVaultError, .keychainLocked)
        }
        XCTAssertEqual(try Data(contentsOf: provisionedStore.vault.url), beforeUpgradeBytes, "failed upgrade must leave vault untouched")
        XCTAssertEqual(provisionedStore.vault.storedBackend(), .loginKeychain)

        // Allow login Keychain read -> safe verified upgrade to DPK succeeds!
        sharedWrapping.failByBackend.removeAll()
        sharedWrapping.resetInteractionCircuitBreaker()
        XCTAssertEqual(try provisionedStore.vault.read(service: macVaultSvc, account: "device-secret"), secret)
        XCTAssertEqual(try provisionedStore.vault.read(service: macSessionSvc, account: "session"), sessionData)
        XCTAssertEqual(provisionedStore.vault.storedBackend(), .dataProtectionKeychain)
        XCTAssertNotNil(sharedWrapping.storedKey(for: .dataProtectionKeychain))

        // After upgrade, login Keychain is no longer read and ad-hoc downgrade is refused!
        sharedWrapping.resetCounters()
        XCTAssertEqual(try provisionedStore.vault.read(service: macSessionSvc, account: "session"), sessionData)
        XCTAssertNil(sharedWrapping.loadKeyCallsByBackend[.loginKeychain])

        sharedWrapping.setSigningStatus(.loginKeychainOnly(bundleIdentifier: "studio.otherstuff.ambulando.mac", reason: "ad-hoc"))
        XCTAssertThrowsError(try provisionedStore.vault.read(service: macVaultSvc, account: "device-secret")) { err in
            guard case .downgradeRefused = err as? LocalVaultError else {
                return XCTFail("Expected downgradeRefused after upgrade, got \(err)")
            }
        }
    }
}

#if os(macOS)
extension EncryptedLocalVaultTests {
    func testWorkspaceVaultMigrationDenialAndRelaunch() async throws {
        let dir = temporaryDirectory("workspace-vault")
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapping = SyntheticWrappingKeyStore(key: Data(repeating: 17, count: 32))
        let legacy = SyntheticLegacyKeychainReader()
        let keys = WorkspaceVaultStorage.keys, flags = WorkspaceVaultStorage.flags
        func launch() -> SyncEncryption {
            let vault = MacIdentityVaultStore(vaultURL: dir.appendingPathComponent("vault.json"),
                bundleIdentifier: "fixture", vaultSecretService: "personal", sessionService: "session",
                backgroundReadService: "reader", wrappingKeys: wrapping).vault
            return SyncEncryption(keyring: WorkspaceKeyring(storage: WorkspaceVaultStorage(
                service: keys, vault: vault, reader: legacy)),
                flagStorage: WorkspaceVaultStorage(service: flags, vault: vault, reader: legacy))
        }
        let a = WorkspaceKeyScope(origin: "https://example.test", signerNpub: "owner", workspaceId: UUID().uuidString)
        let b = WorkspaceKeyScope(origin: a.origin, signerNpub: a.signerNpub, workspaceId: UUID().uuidString)
        let flag = a.prefix + "|sync-encrypted"
        let old = Data(repeating: 42, count: 32)
        legacy.set(flags, flag, data: Data("1".utf8))
        legacy.set(keys, a.prefix + "|epoch|1", data: old)
        legacy.set(keys, a.prefix + "|current", data: Data("1".utf8))
        legacy.setOverride(flags, flag, result: .interactionDenied(errSecInteractionNotAllowed))
        let first = launch()
        let protected = await first.isEncrypted(a)
        XCTAssertTrue(protected)
        do {
            try await first.record(.init(enabled: false, epoch: nil, rotationRequired: false, membersMissingKey: []), scope: a)
            XCTFail("Denied legacy flag authorized plaintext")
        } catch LocalVaultError.keychainLocked {}
        legacy.setOverride(flags, flag, result: nil)
        let migrated = await first.isEncrypted(a)
        XCTAssertTrue(migrated)
        let clear = Data("synthetic message".utf8)
        async let sealed = first.keyring.seal(clear, type: "message", context: "test", scope: a)
        async let install: Void = first.keyring.install(key: Data(repeating: 7, count: 32), epoch: 1, scope: b)
        let envelope = try await sealed
        try await install
        try await first.keyring.install(key: Data(repeating: 8, count: 32), epoch: 2, scope: a)
        try await first.keyring.noteCurrent(epoch: 2, scope: a)
        legacy.clearReadLog()
        let next = launch()
        let enabled = await next.isEncrypted(a)
        XCTAssertTrue(enabled)
        let opened = try await next.keyring.open(envelope, type: "message", context: "test", scope: a)
        XCTAssertEqual(opened, clear)
        let current = try await next.keyring.currentEpoch(scope: a)
        XCTAssertEqual(current, 2)
        do {
            _ = try await next.keyring.open(envelope, type: "message", context: "test", scope: b)
            XCTFail("Cross-workspace decryption")
        } catch {}
        wrapping.failWithError = LocalVaultError.keychainLocked
        do {
            _ = try await next.keyring.key(epoch: 1, scope: a)
            XCTFail("Read while locked")
        } catch LocalVaultError.keychainLocked {}
        XCTAssertTrue(legacy.readLog.isEmpty)
        XCTAssertEqual(legacy.readLegacySecret(service: keys, account: a.prefix + "|epoch|1"), .found(old))
    }
}
#endif
