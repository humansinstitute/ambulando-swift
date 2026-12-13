import CryptoKit
import Darwin
import Foundation
import P256K
import Security

/// Explicit errors for the Agent Host encrypted local vault. Never falls back to plaintext or insecure storage.
public enum AgentVaultError: LocalizedError, Equatable, Sendable {
    case signingPrerequisitesMissing(String)
    case serviceNotAllowed(service: String, domain: String)
    case wrappingKeyUnavailable(status: OSStatus)
    case keychainLocked
    case corruptedVault(String)
    case authenticationFailed
    case entryAlreadyExists(service: String, account: String)
    case randomUnavailable
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .signingPrerequisitesMissing(let detail):
            "Ambulando Agent Host's encrypted local vault requires stable Mac code signing and isolated Data Protection Keychain entitlements (\(detail)). Existing agent keys and state have been kept untouched."
        case .serviceNotAllowed(let service, let domain):
            "Credential service '\(service)' is not allowed in agent host vault domain '\(domain)'."
        case .wrappingKeyUnavailable(let status):
            "The Agent Host Data Protection Keychain wrapping key is unavailable (OSStatus \(status))."
        case .keychainLocked:
            "The Mac Keychain is locked or interaction is not allowed right now."
        case .corruptedVault(let detail):
            "The Agent Host encrypted local vault could not be verified (\(detail)). It has been left untouched."
        case .authenticationFailed:
            "The Agent Host encrypted secret could not be authenticated for its domain, service, and account."
        case .entryAlreadyExists(let service, let account):
            "Secret already exists for \(service)/\(account); existing identity is never overwritten."
        case .randomUnavailable:
            "System secure random generator is unavailable."
        case .ioFailed(let detail):
            "Could not safely persist the Agent Host encrypted vault (\(detail))."
        }
    }
}

public enum AgentVaultSigningStatus: Sendable, Equatable {
    case ready(teamIdentifier: String, bundleIdentifier: String, accessGroup: String)
    case unavailable(reason: String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

public protocol AgentVaultSigningPrerequisiteChecker: Sendable {
    func check(expectedBundleIdentifier: String, forbiddenAccessGroupSuffixes: [String]) -> AgentVaultSigningStatus
}

/// Inspects the helper process's code signature and entitlements to ensure Data Protection Keychain
/// prerequisites are explicitly satisfied and isolated from the human Mac app.
public struct MacAgentSigningPrerequisiteChecker: AgentVaultSigningPrerequisiteChecker {
    public init() {}

    public func check(expectedBundleIdentifier: String, forbiddenAccessGroupSuffixes: [String]) -> AgentVaultSigningStatus {
        var code: SecCode?
        let selfStatus = SecCodeCopySelf(SecCSFlags(), &code)
        guard selfStatus == errSecSuccess, let code else {
            return .unavailable(reason: "cannot inspect helper code signature (OSStatus \(selfStatus))")
        }
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return .unavailable(reason: "cannot read helper static code signature (OSStatus \(staticStatus))")
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSDynamicInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, flags, &infoRef)
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
            return .unavailable(reason: "cannot read helper signing information (OSStatus \(infoStatus))")
        }
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let signingID = info[kSecCodeInfoIdentifier as String] as? String
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        let appID = entitlements["com.apple.application-identifier"] as? String
        let groups = entitlements["keychain-access-groups"] as? [String] ?? []
        return Self.evaluate(
            teamIdentifier: teamID,
            signingIdentifier: signingID,
            applicationIdentifier: appID,
            keychainAccessGroups: groups,
            expectedBundleIdentifier: expectedBundleIdentifier,
            forbiddenAccessGroupSuffixes: forbiddenAccessGroupSuffixes
        )
    }

    public static func evaluate(
        teamIdentifier: String?,
        signingIdentifier: String?,
        applicationIdentifier: String?,
        keychainAccessGroups: [String],
        expectedBundleIdentifier: String,
        forbiddenAccessGroupSuffixes: [String]
    ) -> AgentVaultSigningStatus {
        let trimmedTeam = teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedTeam.isEmpty else {
            return .unavailable(reason: "ad-hoc or unsigned helper build (missing Apple Developer Team ID; sign AmbulandoAgentHost.app with Apple Development or Developer ID Application plus its own provisioning profile)")
        }
        if let signingIdentifier, !signingIdentifier.isEmpty, signingIdentifier != expectedBundleIdentifier {
            return .unavailable(reason: "helper code signing identifier '\(signingIdentifier)' does not match expected '\(expectedBundleIdentifier)'")
        }
        let expectedGroup = "\(trimmedTeam).\(expectedBundleIdentifier)"
        let normalizedGroups = keychainAccessGroups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for group in normalizedGroups {
            for forbidden in forbiddenAccessGroupSuffixes where group.hasSuffix(forbidden) && group != expectedGroup {
                return .unavailable(reason: "helper keychain-access-groups contains forbidden personal-app group '\(group)'")
            }
        }
        let authorizedByGroups = normalizedGroups.contains(expectedGroup)
        let authorizedByAppID = applicationIdentifier == expectedGroup
        guard authorizedByGroups || authorizedByAppID else {
            return .unavailable(reason: "helper missing provisioning-backed entitlement for keychain access group '\(expectedGroup)'")
        }
        return .ready(teamIdentifier: trimmedTeam, bundleIdentifier: expectedBundleIdentifier, accessGroup: expectedGroup)
    }
}

public protocol AgentVaultWrappingKeyStore: Sendable {
    func signingStatus() -> AgentVaultSigningStatus
    func loadKey() throws -> Data?
    func loadOrCreateKey() throws -> Data
    func clearCachedKey()
}

/// Device-only random 256-bit wrapping key stored in the macOS Data Protection Keychain exclusively for
/// `AmbulandoAgentHost.app` (`studio.otherstuff.ambulando.mac.agent-host`). Never accesses human app groups.
public final class AgentDataProtectionWrappingKeyStore: AgentVaultWrappingKeyStore, @unchecked Sendable {
    public static let helperBundleIdentifier = "studio.otherstuff.ambulando.mac.agent-host"
    public static let defaultService = "studio.otherstuff.ambulando.mac.agent-host.vault-wrapping-key.v1"
    public static let defaultAccount = "local-vault-wrapping-key"
    public static let forbiddenHumanAccessGroupSuffixes = [
        ".studio.otherstuff.ambulando.mac",
        ".studio.otherstuff.ambulando.mac.debug",
        ".studio.otherstuff.ambulando.mac.test",
        ".studio.otherstuff.ambulando.native",
    ]

    public let service: String
    public let account: String
    public let bundleIdentifier: String
    public let forbiddenAccessGroupSuffixes: [String]
    private let prerequisiteChecker: AgentVaultSigningPrerequisiteChecker
    private let lock = NSLock()
    private var cachedKey: Data?

    public init(
        service: String = AgentDataProtectionWrappingKeyStore.defaultService,
        account: String = AgentDataProtectionWrappingKeyStore.defaultAccount,
        bundleIdentifier: String = AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
        forbiddenAccessGroupSuffixes: [String] = AgentDataProtectionWrappingKeyStore.forbiddenHumanAccessGroupSuffixes,
        prerequisiteChecker: AgentVaultSigningPrerequisiteChecker = MacAgentSigningPrerequisiteChecker()
    ) {
        self.service = service
        self.account = account
        self.bundleIdentifier = bundleIdentifier
        self.forbiddenAccessGroupSuffixes = forbiddenAccessGroupSuffixes
        self.prerequisiteChecker = prerequisiteChecker
    }

    deinit {
        clearCachedKey()
    }

    public func signingStatus() -> AgentVaultSigningStatus {
        prerequisiteChecker.check(
            expectedBundleIdentifier: bundleIdentifier,
            forbiddenAccessGroupSuffixes: forbiddenAccessGroupSuffixes
        )
    }

    public func clearCachedKey() {
        lock.lock()
        defer { lock.unlock() }
        if cachedKey != nil {
            cachedKey!.resetBytes(in: 0..<cachedKey!.count)
            cachedKey = nil
        }
    }

    private func requireAccessGroup() throws -> String {
        switch signingStatus() {
        case .ready(_, _, let accessGroup):
            return accessGroup
        case .unavailable(let reason):
            throw AgentVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func baseQuery(accessGroup: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public func loadKey() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return Data(cachedKey) }
        return try loadKeyLocked()
    }

    private func loadKeyLocked() throws -> Data? {
        let accessGroup = try requireAccessGroup()
        var query = baseQuery(accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement {
            throw AgentVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected helper entitlements with errSecMissingEntitlement (-34018) for '\(accessGroup)'")
        }
        if status == errSecInteractionNotAllowed {
            throw AgentVaultError.keychainLocked
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKey = Data(data)
        return data
    }

    public func loadOrCreateKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return Data(cachedKey) }
        if let existing = try loadKeyLocked() { return existing }
        let accessGroup = try requireAccessGroup()
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw AgentVaultError.randomUnavailable
        }
        var created = Data(bytes)
        _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        defer { created.resetBytes(in: 0..<created.count) }

        var query = baseQuery(accessGroup: accessGroup)
        query[kSecValueData as String] = created
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            if let existing = try loadKeyLocked() { return existing }
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        if status == errSecMissingEntitlement {
            throw AgentVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected helper entitlements with errSecMissingEntitlement (-34018) for '\(accessGroup)'")
        }
        if status == errSecInteractionNotAllowed {
            throw AgentVaultError.keychainLocked
        }
        guard status == errSecSuccess else {
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKey = Data(created)
        return Data(created)
    }
}

public enum AgentLegacyReadResult: Sendable, Equatable {
    case found(Data)
    case notFound
    case interactionDenied(OSStatus)
    case failed(OSStatus)
}

public protocol AgentLegacySecretReader: Sendable {
    func readLegacySecret(service: String, account: String) -> AgentLegacyReadResult
}

/// Read-only reader for legacy agent-host login Keychain items during one-time verified migration.
/// Explicitly rejects non-agent-host services and never modifies or deletes legacy items.
public struct MacLegacyAgentKeychainReader: AgentLegacySecretReader {
    public init() {}

    public func readLegacySecret(service: String, account: String) -> AgentLegacyReadResult {
        guard EncryptedLocalAgentSecretStore.allowedServices.contains(service) else {
            return .failed(errSecParam)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failed(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            return .interactionDenied(status)
        default:
            return .failed(status)
        }
    }
}

public struct AgentLegacyMigrationSlot: Sendable {
    public let service: String
    public let account: String
    public let validator: (@Sendable (Data) throws -> [String: String])?

    public init(service: String, account: String, validator: (@Sendable (Data) throws -> [String: String])? = nil) {
        self.service = service
        self.account = account
        self.validator = validator
    }
}

public enum AgentSlotMigrationDisposition: String, Codable, Sendable, Equatable {
    case migrated
    case absent
    case preservedExisting
    case writtenDirect
    case cleared
}

public struct AgentLegacyMigrationReport: Sendable, Equatable {
    public var migratedCount = 0
    public var absentCount = 0
    public var skippedCount = 0
    public var failedSlots: [String: String] = [:]
    public var pausedReason: String?
    public var completed = false

    public init() {}
}

/// Encrypted local secret vault for `AmbulandoAgentHost`.
///
/// Strictly separated from the human Mac app:
/// - Only allows agent-host credential services (identity, provider keys, receipt encryption keys, IPC).
/// - Explicitly refuses any human/personal vault, session, or background-read service.
/// - Wraps all entries with one device-only random 256-bit key in the helper's own Data Protection Keychain group.
/// - Authenticates every entry with HKDF-SHA256 + AES-256-GCM binding `(version, domain, service, account, metadata)`.
/// - Status checks (`hasSecret`) inspect only the non-secret slot index (0 Keychain reads, 0 decryptions).
public final class EncryptedLocalAgentSecretStore: LocalAgentSecretStore, @unchecked Sendable {
    public static let domain = "ambulando.agent-host.v1:studio.otherstuff.ambulando.mac.agent-host"
    public static let allowedServices: Set<String> = [
        KeychainLocalAgentSecretStore.identityService,
        KeychainLocalAgentSecretStore.providerService,
        LocalAgentHostEngine.receiptService,
        KeychainLocalAgentSecretStore.controlTokenService,
    ]
    static let currentFormatVersion = 1

    struct VaultDocument: Codable {
        var version: Int
        var domain: String
        var migration: MigrationLedger
        var entries: [String: VaultEntry]

        static func empty(domain: String) -> VaultDocument {
            VaultDocument(version: EncryptedLocalAgentSecretStore.currentFormatVersion, domain: domain, migration: MigrationLedger(), entries: [:])
        }
    }

    struct MigrationLedger: Codable {
        var version = 1
        var slots: [String: SlotRecord] = [:]
        var completedAt: Date?
    }

    struct SlotRecord: Codable {
        var disposition: AgentSlotMigrationDisposition
        var updatedAt: Date
    }

    struct VaultEntry: Codable {
        var service: String
        var account: String
        var salt: Data
        var ciphertext: Data
        var metadata: [String: String]
        var updatedAt: Date
    }

    public let url: URL
    public let domain: String
    public let wrappingKeys: AgentVaultWrappingKeyStore
    private let lock = NSRecursiveLock()
    private let lockFileURL: URL
    private var migrationPausedReason: String?

    public static func vaultURL(hostRoot: URL) -> URL {
        hostRoot
            .appendingPathComponent("vault", isDirectory: true)
            .appendingPathComponent("agent-secrets-vault.v1.json")
    }

    public init(
        hostRoot: URL,
        domain: String = EncryptedLocalAgentSecretStore.domain,
        wrappingKeys: AgentVaultWrappingKeyStore = AgentDataProtectionWrappingKeyStore()
    ) {
        let vaultURL = Self.vaultURL(hostRoot: hostRoot)
        self.url = vaultURL
        self.domain = domain
        self.wrappingKeys = wrappingKeys
        self.lockFileURL = URL(fileURLWithPath: vaultURL.path + ".lock")
    }

    public init(
        vaultURL: URL,
        domain: String = EncryptedLocalAgentSecretStore.domain,
        wrappingKeys: AgentVaultWrappingKeyStore = AgentDataProtectionWrappingKeyStore()
    ) {
        self.url = vaultURL
        self.domain = domain
        self.wrappingKeys = wrappingKeys
        self.lockFileURL = URL(fileURLWithPath: vaultURL.path + ".lock")
    }

    public func signingStatus() -> AgentVaultSigningStatus {
        wrappingKeys.signingStatus()
    }

    public func clearCachedWrappingKey() {
        wrappingKeys.clearCachedKey()
    }

    public func resetMigrationCircuitBreaker() {
        lock.lock()
        defer { lock.unlock() }
        migrationPausedReason = nil
    }

    /// Non-secret presence check (0 Keychain calls, 0 decryptions).
    public func hasSecret(service: String, account: String) -> Bool {
        guard Self.allowedServices.contains(service) else { return false }
        return (try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let doc = try loadDocumentLocked()
            return doc.entries[Self.slotKey(service: service, account: account)] != nil
        }) ?? false
    }

    /// Non-secret metadata lookup (0 Keychain calls, 0 decryptions).
    public func metadata(service: String, account: String) -> [String: String]? {
        guard Self.allowedServices.contains(service) else { return nil }
        return try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            return doc.entries[Self.slotKey(service: service, account: account)]?.metadata
        }
    }

    public func read(service: String, account: String) throws -> Data? {
        try validateService(service)
        return try withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            let key = Self.slotKey(service: service, account: account)
            guard let entry = doc.entries[key] else { return nil }
            guard var wrappingKey = try wrappingKeys.loadKey() else {
                throw AgentVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            return try open(entry: entry, expectedService: service, expectedAccount: account, wrappingKey: wrappingKey)
        }
    }

    public func insert(service: String, account: String, data: Data) throws {
        try write(service: service, account: account, plaintext: data, metadata: [:], allowOverwrite: false)
    }

    public func upsert(service: String, account: String, data: Data) throws {
        try write(service: service, account: account, plaintext: data, metadata: [:], allowOverwrite: true)
    }

    public func write(
        service: String,
        account: String,
        plaintext: Data,
        metadata: [String: String] = [:],
        allowOverwrite: Bool
    ) throws {
        try validateService(service)
        try withExclusiveFileLock {
            var doc = try loadDocumentLocked()
            let key = Self.slotKey(service: service, account: account)
            if !allowOverwrite, doc.entries[key] != nil {
                throw AgentVaultError.entryAlreadyExists(service: service, account: account)
            }
            var wrappingKey = try wrappingKeys.loadOrCreateKey()
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            let entry = try seal(plaintext: plaintext, service: service, account: account, metadata: metadata, wrappingKey: wrappingKey)
            doc.entries[key] = entry
            doc.migration.slots[key] = SlotRecord(disposition: .writtenDirect, updatedAt: Date())
            try saveDocumentLocked(doc)
        }
    }

    public func delete(service: String, account: String) throws {
        try validateService(service)
        try withExclusiveFileLock {
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            var doc = try loadDocumentLocked()
            let key = Self.slotKey(service: service, account: account)
            let hadEntry = doc.entries.removeValue(forKey: key) != nil
            let hadCleared = doc.migration.slots[key]?.disposition == .cleared
            guard fileExists || hadEntry || !hadCleared else { return }
            doc.migration.slots[key] = SlotRecord(disposition: .cleared, updatedAt: Date())
            try saveDocumentLocked(doc)
        }
    }

    /// Safe, resumable, verified migration for explicit legacy agent-host slots.
    /// Never touches legacy Keychain unless Data Protection Keychain prerequisites succeed first;
    /// never deletes legacy Keychain items (preserving legacy recovery); trips a per-process circuit breaker
    /// on interaction denial to avoid prompt loops.
    @discardableResult
    public func migrateLegacySlots(
        _ slots: [AgentLegacyMigrationSlot],
        from reader: AgentLegacySecretReader = MacLegacyAgentKeychainReader()
    ) -> AgentLegacyMigrationReport {
        var report = AgentLegacyMigrationReport()
        lock.lock()
        if let paused = migrationPausedReason {
            lock.unlock()
            report.pausedReason = paused
            return report
        }
        lock.unlock()

        var wrappingKey: Data
        do {
            wrappingKey = try wrappingKeys.loadOrCreateKey()
        } catch {
            let reason = error.localizedDescription
            lock.lock()
            migrationPausedReason = reason
            lock.unlock()
            report.pausedReason = reason
            return report
        }
        defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }

        var allTerminal = true

        for slot in slots {
            guard Self.allowedServices.contains(slot.service) else {
                let key = Self.slotKey(service: slot.service, account: slot.account)
                report.failedSlots[key] = AgentVaultError.serviceNotAllowed(service: slot.service, domain: domain).localizedDescription
                allTerminal = false
                continue
            }
            let key = Self.slotKey(service: slot.service, account: slot.account)

            enum Precheck {
                case alreadyDone
                case verifyExisting(VaultEntry)
                case needsLegacyRead
                case failed(String)
            }
            let precheck: Precheck = {
                do {
                    return try withExclusiveFileLock {
                        let doc = try loadDocumentLocked()
                        if doc.migration.slots[key] != nil {
                            return .alreadyDone
                        }
                        if let existing = doc.entries[key] {
                            return .verifyExisting(existing)
                        }
                        return .needsLegacyRead
                    }
                } catch {
                    return .failed(error.localizedDescription)
                }
            }()

            switch precheck {
            case .alreadyDone:
                report.skippedCount += 1
                continue
            case .verifyExisting(let existing):
                do {
                    var opened = try open(entry: existing, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: wrappingKey)
                    defer { opened.resetBytes(in: 0..<opened.count) }
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        doc.migration.slots[key] = SlotRecord(disposition: .preservedExisting, updatedAt: Date())
                        try saveDocumentLocked(doc)
                    }
                    report.skippedCount += 1
                } catch {
                    report.failedSlots[key] = error.localizedDescription
                    allTerminal = false
                }
                continue
            case .failed(let detail):
                report.failedSlots[key] = detail
                allTerminal = false
                continue
            case .needsLegacyRead:
                break
            }

            switch reader.readLegacySecret(service: slot.service, account: slot.account) {
            case .notFound:
                do {
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        if doc.entries[key] == nil {
                            doc.migration.slots[key] = SlotRecord(disposition: .absent, updatedAt: Date())
                            try saveDocumentLocked(doc)
                        }
                    }
                    report.absentCount += 1
                } catch {
                    report.failedSlots[key] = error.localizedDescription
                    allTerminal = false
                }

            case .interactionDenied(let status):
                let reason = "Legacy agent Keychain read canceled or denied (OSStatus \(status)); paused to avoid prompt loops."
                lock.lock()
                migrationPausedReason = reason
                lock.unlock()
                report.pausedReason = reason
                allTerminal = false
                return report

            case .failed(let status):
                report.failedSlots[key] = "Legacy agent Keychain read failed (OSStatus \(status))."
                allTerminal = false

            case .found(var legacyBytes):
                defer { legacyBytes.resetBytes(in: 0..<legacyBytes.count) }
                do {
                    let metadata = try slot.validator?(legacyBytes) ?? [:]
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        if let existingRecord = doc.migration.slots[key],
                           existingRecord.disposition == .writtenDirect || existingRecord.disposition == .cleared {
                            return
                        }
                        if doc.entries[key] != nil {
                            doc.migration.slots[key] = SlotRecord(disposition: .preservedExisting, updatedAt: Date())
                            try saveDocumentLocked(doc)
                            return
                        }
                        let entry = try seal(plaintext: legacyBytes, service: slot.service, account: slot.account, metadata: metadata, wrappingKey: wrappingKey)
                        doc.entries[key] = entry
                        try saveDocumentLocked(doc)

                        // Verified read-back directly from disk before recording `.migrated`.
                        let reloaded = try loadDocumentLocked()
                        guard let persisted = reloaded.entries[key] else {
                            throw AgentVaultError.ioFailed("migrated agent entry missing on read-back")
                        }
                        var verified = try open(entry: persisted, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: wrappingKey)
                        defer { verified.resetBytes(in: 0..<verified.count) }
                        guard verified == legacyBytes else {
                            var rollback = reloaded
                            rollback.entries.removeValue(forKey: key)
                            try? saveDocumentLocked(rollback)
                            throw AgentVaultError.authenticationFailed
                        }
                        var finalized = reloaded
                        finalized.migration.slots[key] = SlotRecord(disposition: .migrated, updatedAt: Date())
                        try saveDocumentLocked(finalized)
                    }
                    report.migratedCount += 1
                } catch {
                    report.failedSlots[key] = error.localizedDescription
                    allTerminal = false
                }
            }
        }

        if allTerminal && report.pausedReason == nil && report.failedSlots.isEmpty {
            do {
                try withExclusiveFileLock {
                    var doc = try loadDocumentLocked()
                    if doc.migration.completedAt == nil {
                        doc.migration.completedAt = Date()
                        try saveDocumentLocked(doc)
                    }
                }
                report.completed = true
            } catch {
                report.failedSlots["_completion"] = error.localizedDescription
            }
        }

        return report
    }

    /// Discovers existing agent records under `hostRoot` and safely migrates only their legacy agent-host slots
    /// (identity, OpenRouter provider key, and encrypted settings receipt key).
    @discardableResult
    public func migrateLegacyAgents(
        hostRoot: URL,
        reader: AgentLegacySecretReader = MacLegacyAgentKeychainReader()
    ) -> AgentLegacyMigrationReport {
        let fm = FileManager.default
        let registryURL = hostRoot.appendingPathComponent("agents.json")
        var targets: [(agentKey: String, dbRoot: URL)] = []
        if fm.fileExists(atPath: registryURL.path),
           let data = try? Data(contentsOf: registryURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let records = try? decoder.decode([LocalAgentRecord].self, from: data) {
                for record in records {
                    let key = record.id == "primary" ? "primary" : record.id
                    let dbRoot: URL
                    if record.id == "primary" {
                        dbRoot = hostRoot
                    } else if record.separateState == true {
                        dbRoot = hostRoot.appendingPathComponent("agents").appendingPathComponent(record.id)
                    } else if let base = record.baseFolder {
                        dbRoot = URL(fileURLWithPath: base).appendingPathComponent(".ambulando-agent")
                    } else {
                        continue
                    }
                    targets.append((key, dbRoot))
                }
            }
        }
        if targets.isEmpty, fm.fileExists(atPath: hostRoot.appendingPathComponent("local-agent.sqlite").path) {
            targets.append(("primary", hostRoot))
        }
        guard !targets.isEmpty else {
            var report = AgentLegacyMigrationReport()
            report.completed = true
            return report
        }

        var slots: [AgentLegacyMigrationSlot] = []
        for target in targets {
            let dbPath = target.dbRoot.appendingPathComponent("local-agent.sqlite").path
            let persistedNpub: String?
            let hasReceiptBlob: Bool
            if fm.fileExists(atPath: dbPath), let db = try? LocalAgentDatabase(path: dbPath) {
                persistedNpub = try? db.getSetting("agent_npub")
                hasReceiptBlob = (try? db.getSetting("account-settings-v1")) != nil
            } else {
                persistedNpub = nil
                hasReceiptBlob = false
            }
            let expectedPubHex = persistedNpub.flatMap { NostrKeys.publicKeyHex(npub: $0) }
            let identityAccount = target.agentKey == "primary" ? "agent-primary" : "agent-\(target.agentKey)"
            let providerAccount = target.agentKey == "primary" ? "openrouter" : "openrouter-\(target.agentKey)"

            slots.append(AgentLegacyMigrationSlot(
                service: KeychainLocalAgentSecretStore.identityService,
                account: identityAccount
            ) { data in
                guard data.count == 32 else {
                    throw AgentVaultError.corruptedVault("legacy agent key length \(data.count) != 32")
                }
                let key = try P256K.Schnorr.PrivateKey(dataRepresentation: data)
                let pubHex = Data(key.xonly.bytes).hexString
                if let expectedPubHex, pubHex != expectedPubHex {
                    throw AgentVaultError.corruptedVault("legacy agent key does not match persisted agent_npub")
                }
                return ["publicKeyHex": pubHex]
            })

            slots.append(AgentLegacyMigrationSlot(
                service: KeychainLocalAgentSecretStore.providerService,
                account: providerAccount
            ) { data in
                guard !data.isEmpty else {
                    throw AgentVaultError.corruptedVault("legacy provider key is empty")
                }
                return [:]
            })

            if let expectedPubHex, hasReceiptBlob {
                slots.append(AgentLegacyMigrationSlot(
                    service: LocalAgentHostEngine.receiptService,
                    account: expectedPubHex
                ) { data in
                    guard data.count == 32 else {
                        throw AgentVaultError.corruptedVault("legacy agent settings key length \(data.count) != 32")
                    }
                    return [:]
                })
            }
        }
        return migrateLegacySlots(slots, from: reader)
    }

    public func diagnosticsSummary() -> String {
        let signing: String = switch signingStatus() {
        case .ready: "ready"
        case .unavailable(let reason): "unavailable(\(reason))"
        }
        lock.lock()
        let paused = migrationPausedReason
        lock.unlock()
        let fileSummary: String = (try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return "file=absent entries=0 migration=pending"
            }
            let doc = try loadDocumentLocked()
            let state = doc.migration.completedAt != nil ? "completed" : "partial(\(doc.migration.slots.count))"
            return "file=present entries=\(doc.entries.count) migration=\(state)"
        }) ?? "file=corrupted"
        let pausedPart = paused.map { " paused=\($0)" } ?? ""
        return "Agent vault: signing=\(signing) \(fileSummary)\(pausedPart)"
    }

    // MARK: - Cryptography

    static func slotKey(service: String, account: String) -> String {
        "\(service)\u{0000}\(account)"
    }

    static func canonicalBinding(
        tag: String,
        version: Int,
        domain: String,
        service: String,
        account: String,
        metadata: [String: String] = [:]
    ) -> Data {
        var out = Data()
        func appendString(_ value: String) {
            let utf8 = Data(value.utf8)
            var length = UInt32(utf8.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(utf8)
        }
        func appendUInt32(_ value: UInt32) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        }
        appendString(tag)
        appendUInt32(UInt32(version))
        appendString(domain)
        appendString(service)
        appendString(account)
        appendUInt32(UInt32(metadata.count))
        for key in metadata.keys.sorted() {
            appendString(key)
            appendString(metadata[key] ?? "")
        }
        return out
    }

    private func deriveEntryKey(wrappingKey: Data, salt: Data, service: String, account: String) -> SymmetricKey {
        let info = Self.canonicalBinding(
            tag: "ambulando-agent-vault-kdf-v1",
            version: Self.currentFormatVersion,
            domain: domain,
            service: service,
            account: account
        )
        return HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: wrappingKey),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private func seal(
        plaintext: Data,
        service: String,
        account: String,
        metadata: [String: String],
        wrappingKey: Data
    ) throws -> VaultEntry {
        var saltBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else {
            throw AgentVaultError.randomUnavailable
        }
        let salt = Data(saltBytes)
        let entryKey = deriveEntryKey(wrappingKey: wrappingKey, salt: salt, service: service, account: account)
        let aad = Self.canonicalBinding(
            tag: "ambulando-agent-vault-aad-v1",
            version: Self.currentFormatVersion,
            domain: domain,
            service: service,
            account: account,
            metadata: metadata
        )
        let box = try AES.GCM.seal(plaintext, using: entryKey, authenticating: aad)
        guard let combined = box.combined else { throw AgentVaultError.authenticationFailed }
        return VaultEntry(
            service: service,
            account: account,
            salt: salt,
            ciphertext: combined,
            metadata: metadata,
            updatedAt: Date()
        )
    }

    private func open(
        entry: VaultEntry,
        expectedService: String,
        expectedAccount: String,
        wrappingKey: Data
    ) throws -> Data {
        guard entry.service == expectedService,
              entry.account == expectedAccount,
              entry.salt.count == 32 else {
            throw AgentVaultError.authenticationFailed
        }
        let entryKey = deriveEntryKey(wrappingKey: wrappingKey, salt: entry.salt, service: expectedService, account: expectedAccount)
        let aad = Self.canonicalBinding(
            tag: "ambulando-agent-vault-aad-v1",
            version: Self.currentFormatVersion,
            domain: domain,
            service: expectedService,
            account: expectedAccount,
            metadata: entry.metadata
        )
        do {
            let box = try AES.GCM.SealedBox(combined: entry.ciphertext)
            return try AES.GCM.open(box, using: entryKey, authenticating: aad)
        } catch {
            throw AgentVaultError.authenticationFailed
        }
    }

    // MARK: - Persistence & Locking

    private func validateService(_ service: String) throws {
        guard Self.allowedServices.contains(service) else {
            throw AgentVaultError.serviceNotAllowed(service: service, domain: domain)
        }
    }

    private func ensureDirectoryLocked() throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDir = dir
        try? mutableDir.setResourceValues(values)
    }

    private func withExclusiveFileLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectoryLocked()
        let fd = Darwin.open(lockFileURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw AgentVaultError.ioFailed("open lock file failed (errno \(errno))")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw AgentVaultError.ioFailed("flock failed (errno \(errno))")
        }
        return try body()
    }

    private func loadDocumentLocked() throws -> VaultDocument {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return VaultDocument.empty(domain: domain)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AgentVaultError.ioFailed(error.localizedDescription)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc: VaultDocument
        do {
            doc = try decoder.decode(VaultDocument.self, from: data)
        } catch {
            throw AgentVaultError.corruptedVault("invalid JSON structure")
        }
        guard doc.version == Self.currentFormatVersion else {
            throw AgentVaultError.corruptedVault("unsupported vault version \(doc.version)")
        }
        guard doc.domain == domain else {
            throw AgentVaultError.corruptedVault("vault domain mismatch '\(doc.domain)' != '\(domain)'")
        }
        return doc
    }

    private func saveDocumentLocked(_ doc: VaultDocument) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(doc)
        try writeFileAtomicallyLocked(encoded)
    }

    private func writeFileAtomicallyLocked(_ data: Data) throws {
        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw AgentVaultError.ioFailed("create temp vault file failed (errno \(errno))")
        }
        var closed = false
        defer {
            if !closed { Darwin.close(fd) }
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw AgentVaultError.ioFailed("write failed (errno \(errno))")
                    }
                    written += n
                }
            }
            if fsync(fd) != 0 {
                throw AgentVaultError.ioFailed("fsync failed (errno \(errno))")
            }
            if Darwin.close(fd) != 0 {
                closed = true
                throw AgentVaultError.ioFailed("close failed (errno \(errno))")
            }
            closed = true
            if rename(tempURL.path, url.path) != 0 {
                throw AgentVaultError.ioFailed("atomic rename failed (errno \(errno))")
            }
        } catch {
            _ = unlink(tempURL.path)
            throw error
        }
    }
}
