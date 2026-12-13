import CryptoKit
import Darwin
import Foundation
import Security

/// Errors from the Mac encrypted local secret vault. Never falls back to plaintext or insecure storage.
public enum LocalVaultError: LocalizedError, Equatable, Sendable {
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
            "Ambulando's encrypted local vault requires stable Mac code signing and Data Protection Keychain entitlements (\(detail)). Your identity and data have been kept untouched."
        case .serviceNotAllowed(let service, let domain):
            "Credential service '\(service)' is not allowed in vault domain '\(domain)'."
        case .wrappingKeyUnavailable(let status):
            "The Data Protection Keychain wrapping key is unavailable (OSStatus \(status)). Your identity has been kept."
        case .keychainLocked:
            "The Mac Keychain is locked or interaction is not allowed right now. Your identity has been kept."
        case .corruptedVault(let detail):
            "The local encrypted secret vault could not be verified (\(detail)). It has been left untouched."
        case .authenticationFailed:
            "The local encrypted secret could not be authenticated for its domain, service, and account."
        case .entryAlreadyExists(let service, let account):
            "A secret already exists for \(service)/\(account)."
        case .randomUnavailable:
            "System secure random generator is unavailable."
        case .ioFailed(let detail):
            "Could not safely persist the encrypted local vault (\(detail))."
        }
    }
}

/// Code-signing and entitlement readiness for macOS Data Protection Keychain wrapping keys.
public enum VaultSigningStatus: Sendable, Equatable {
    case ready(teamIdentifier: String, bundleIdentifier: String, accessGroup: String)
    case unavailable(reason: String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

public protocol VaultSigningPrerequisiteChecker: Sendable {
    func check(expectedBundleIdentifier: String, forbiddenAccessGroupSuffixes: [String]) -> VaultSigningStatus
}

/// Inspects the running process's code signature and entitlements to ensure Data Protection Keychain
/// prerequisites are explicitly satisfied and isolated between the Mac app and companion helper.
public struct MacCodeSigningPrerequisiteChecker: VaultSigningPrerequisiteChecker {
    public init() {}

    public func check(expectedBundleIdentifier: String, forbiddenAccessGroupSuffixes: [String]) -> VaultSigningStatus {
        #if os(macOS)
        var code: SecCode?
        let selfStatus = SecCodeCopySelf(SecCSFlags(), &code)
        guard selfStatus == errSecSuccess, let code else {
            return .unavailable(reason: "cannot inspect current code signature (OSStatus \(selfStatus))")
        }
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return .unavailable(reason: "cannot read static code signature (OSStatus \(staticStatus))")
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSDynamicInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, flags, &infoRef)
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
            return .unavailable(reason: "cannot read signing information (OSStatus \(infoStatus))")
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
        #else
        return .unavailable(reason: "Mac Data Protection Keychain checker is macOS-only")
        #endif
    }

    /// Pure evaluation of code-signing metadata for deterministic unit testing and runtime verification.
    public static func evaluate(
        teamIdentifier: String?,
        signingIdentifier: String?,
        applicationIdentifier: String?,
        keychainAccessGroups: [String],
        expectedBundleIdentifier: String,
        forbiddenAccessGroupSuffixes: [String]
    ) -> VaultSigningStatus {
        let trimmedTeam = teamIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedTeam.isEmpty else {
            return .unavailable(reason: "ad-hoc or unsigned build (missing Apple Developer Team ID; sign with Apple Development or Developer ID Application plus a provisioning profile)")
        }
        if let signingIdentifier, !signingIdentifier.isEmpty, signingIdentifier != expectedBundleIdentifier {
            return .unavailable(reason: "code signing identifier '\(signingIdentifier)' does not match expected bundle '\(expectedBundleIdentifier)'")
        }
        let expectedGroup = "\(trimmedTeam).\(expectedBundleIdentifier)"
        let normalizedGroups = keychainAccessGroups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for group in normalizedGroups {
            for forbidden in forbiddenAccessGroupSuffixes where group.hasSuffix(forbidden) && group != expectedGroup {
                return .unavailable(reason: "keychain-access-groups contains forbidden cross-boundary group '\(group)'")
            }
        }
        let authorizedByGroups = normalizedGroups.contains(expectedGroup)
        let authorizedByAppID = applicationIdentifier == expectedGroup
        guard authorizedByGroups || authorizedByAppID else {
            return .unavailable(reason: "missing provisioning-backed entitlement for keychain access group '\(expectedGroup)' (requires com.apple.application-identifier or keychain-access-groups)")
        }
        return .ready(teamIdentifier: trimmedTeam, bundleIdentifier: expectedBundleIdentifier, accessGroup: expectedGroup)
    }
}

/// Device-only 256-bit wrapping key storage backing an encrypted local vault.
public protocol VaultWrappingKeyStore: Sendable {
    func signingStatus() -> VaultSigningStatus
    func loadKey() throws -> Data?
    func loadOrCreateKey() throws -> Data
    func clearCachedKey()
}

/// Stores one random 32-byte device-only wrapping key in the macOS Data Protection Keychain.
/// Requires stable code signing and bundle-isolated keychain access group entitlements; never falls back to
/// plaintext, disk-stored keys, or the legacy file-based login keychain.
public final class DataProtectionKeychainWrappingKeyStore: VaultWrappingKeyStore, @unchecked Sendable {
    public let service: String
    public let account: String
    public let bundleIdentifier: String
    public let forbiddenAccessGroupSuffixes: [String]
    private let prerequisiteChecker: VaultSigningPrerequisiteChecker
    private let lock = NSLock()
    private var cachedKey: Data?

    public init(
        service: String,
        account: String = "local-vault-wrapping-key",
        bundleIdentifier: String,
        forbiddenAccessGroupSuffixes: [String] = [".agent-host"],
        prerequisiteChecker: VaultSigningPrerequisiteChecker = MacCodeSigningPrerequisiteChecker()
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

    public func signingStatus() -> VaultSigningStatus {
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
            throw LocalVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func baseQuery(accessGroup: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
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
            throw LocalVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected entitlements with errSecMissingEntitlement (-34018) for access group '\(accessGroup)'")
        }
        if status == errSecInteractionNotAllowed {
            throw LocalVaultError.keychainLocked
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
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
            throw LocalVaultError.randomUnavailable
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
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
        }
        if status == errSecMissingEntitlement {
            throw LocalVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected entitlements with errSecMissingEntitlement (-34018) for access group '\(accessGroup)'")
        }
        if status == errSecInteractionNotAllowed {
            throw LocalVaultError.keychainLocked
        }
        guard status == errSecSuccess else {
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKey = Data(created)
        return Data(created)
    }
}

/// Outcome of reading one slot from the legacy macOS login Keychain during one-time migration.
public enum LegacySecretReadResult: Sendable, Equatable {
    case found(Data)
    case notFound
    case interactionDenied(OSStatus)
    case failed(OSStatus)
}

/// Read-only interface to legacy macOS login Keychain items for safe, verified one-time migration.
/// Migration never modifies or deletes legacy items, preserving legacy recovery.
public protocol LegacyKeychainSecretReader: Sendable {
    func readLegacySecret(service: String, account: String) -> LegacySecretReadResult
}

/// Reads legacy file-based login Keychain generic passwords (without `kSecUseDataProtectionKeychain`).
public struct MacLegacyLoginKeychainReader: LegacyKeychainSecretReader {
    public init() {}

    public func readLegacySecret(service: String, account: String) -> LegacySecretReadResult {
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

/// Describes one legacy credential slot eligible for safe, resumable, verified migration.
public struct LegacyMigrationSlot: Sendable {
    public let service: String
    public let account: String
    public let skipIfRevoked: Bool
    /// Validates legacy plaintext and extracts non-secret AAD-bound status metadata (never secrets).
    public let validator: (@Sendable (Data) throws -> [String: String])?

    public init(
        service: String,
        account: String,
        skipIfRevoked: Bool = false,
        validator: (@Sendable (Data) throws -> [String: String])? = nil
    ) {
        self.service = service
        self.account = account
        self.skipIfRevoked = skipIfRevoked
        self.validator = validator
    }
}

public enum LegacySlotMigrationDisposition: String, Codable, Sendable, Equatable {
    case migrated
    case absent
    case preservedExisting
    case writtenDirect
    case skippedRevoked
    case cleared
}

public struct LegacyMigrationReport: Sendable, Equatable {
    public var migratedCount = 0
    public var absentCount = 0
    public var skippedCount = 0
    public var failedSlots: [String: String] = [:]
    public var pausedReason: String?
    public var completed = false

    public init() {}
}

/// Domain-isolated, AES-256-GCM authenticated local secret vault wrapped by a device-only random key.
///
/// Security properties:
/// - Every entry uses a fresh 32-byte random salt + HKDF-SHA256 subkey bound to `(version, domain, service, account)`.
/// - Every entry seals plaintext with AES-256-GCM (fresh 96-bit nonce) authenticating canonical length-delimited
///   `(version, domain, service, account, non-secret metadata)`.
/// - Service allowlist prevents cross-domain credential access (human Mac app vs agent host).
/// - Non-secret status queries (`hasEntry`, `metadata`) read only the unencrypted index, avoiding Keychain reads.
/// - Files are written atomically with `0600` permissions, `fsync`, `rename`, and serialized via `flock` + lock.
/// - Corrupted vault files or domain mismatches fail closed without overwriting existing data.
public final class EncryptedLocalVault: @unchecked Sendable {
    static let currentFormatVersion = 1

    struct VaultDocument: Codable {
        var version: Int
        var domain: String
        var migration: MigrationLedger
        var entries: [String: VaultEntry]

        static func empty(domain: String) -> VaultDocument {
            VaultDocument(version: EncryptedLocalVault.currentFormatVersion, domain: domain, migration: MigrationLedger(), entries: [:])
        }
    }

    struct MigrationLedger: Codable {
        var version = 1
        var slots: [String: SlotRecord] = [:]
        var completedAt: Date?
    }

    struct SlotRecord: Codable {
        var disposition: LegacySlotMigrationDisposition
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
    public let allowedServices: Set<String>
    public let wrappingKeys: VaultWrappingKeyStore

    private let lock = NSRecursiveLock()
    private let lockFileURL: URL
    private var migrationPausedReason: String?

    public init(
        url: URL,
        domain: String,
        allowedServices: Set<String>,
        wrappingKeys: VaultWrappingKeyStore
    ) {
        self.url = url
        self.domain = domain
        self.allowedServices = allowedServices
        self.wrappingKeys = wrappingKeys
        self.lockFileURL = URL(fileURLWithPath: url.path + ".lock")
    }

    public func signingStatus() -> VaultSigningStatus {
        wrappingKeys.signingStatus()
    }

    public func clearCachedWrappingKey() {
        wrappingKeys.clearCachedKey()
    }

    /// Resets the per-process migration circuit breaker (e.g. after an explicit user retry).
    public func resetMigrationCircuitBreaker() {
        lock.lock()
        defer { lock.unlock() }
        migrationPausedReason = nil
    }

    /// Non-secret presence check: inspects only the local vault index (0 Keychain calls, 0 decryptions).
    public func hasEntry(service: String, account: String) -> Bool {
        guard allowedServices.contains(service) else { return false }
        return (try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let doc = try loadDocumentLocked()
            return doc.entries[Self.slotKey(service: service, account: account)] != nil
        }) ?? false
    }

    /// Non-secret metadata check: reads only AAD-bound non-secret metadata (0 Keychain calls, 0 decryptions).
    public func metadata(service: String, account: String) -> [String: String]? {
        guard allowedServices.contains(service) else { return nil }
        return try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            return doc.entries[Self.slotKey(service: service, account: account)]?.metadata
        }
    }

    /// Non-secret migration completion check (0 Keychain calls).
    public func isMigrationComplete() -> Bool {
        (try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            return try loadDocumentLocked().migration.completedAt != nil
        }) ?? false
    }

    /// Reads and authenticates one secret entry. Returns `nil` without touching Keychain when the slot is absent.
    public func read(service: String, account: String) throws -> Data? {
        try validateService(service)
        return try withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            let key = Self.slotKey(service: service, account: account)
            guard let entry = doc.entries[key] else { return nil }
            guard var wrappingKey = try wrappingKeys.loadKey() else {
                throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            return try open(entry: entry, expectedService: service, expectedAccount: account, wrappingKey: wrappingKey)
        }
    }

    /// Encrypts and atomically persists one secret entry, binding `(domain, service, account, metadata)`.
    public func write(
        service: String,
        account: String,
        plaintext: Data,
        metadata: [String: String] = [:],
        allowOverwrite: Bool = true
    ) throws {
        try validateService(service)
        try withExclusiveFileLock {
            var doc = try loadDocumentLocked()
            let key = Self.slotKey(service: service, account: account)
            if !allowOverwrite, doc.entries[key] != nil {
                throw LocalVaultError.entryAlreadyExists(service: service, account: account)
            }
            var wrappingKey = try wrappingKeys.loadOrCreateKey()
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            let entry = try seal(plaintext: plaintext, service: service, account: account, metadata: metadata, wrappingKey: wrappingKey)
            doc.entries[key] = entry
            doc.migration.slots[key] = SlotRecord(disposition: .writtenDirect, updatedAt: Date())
            try saveDocumentLocked(doc)
        }
    }

    /// Deletes one entry from the local vault and marks the slot `.cleared` so preserved legacy items never resurrect.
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

    /// Safe, resumable, verified one-time migration from legacy login Keychain slots into this encrypted vault.
    ///
    /// Guarantees:
    /// - Never reads legacy Keychain unless Data Protection Keychain prerequisites and wrapping key succeed first.
    /// - Never deletes or mutates legacy Keychain items (preserves legacy recovery).
    /// - Verifies each written entry by re-reading from disk and decrypting back to exact byte equality before marking complete.
    /// - Stops immediately and latches a per-process circuit breaker if legacy Keychain interaction is denied (no prompt loops).
    /// - Safe to call repeatedly; already-migrated, absent, cleared, or direct-written slots are skipped with 0 legacy reads.
    @discardableResult
    public func migrateLegacySlots(
        _ slots: [LegacyMigrationSlot],
        from reader: LegacyKeychainSecretReader
    ) -> LegacyMigrationReport {
        var report = LegacyMigrationReport()
        lock.lock()
        if let paused = migrationPausedReason {
            lock.unlock()
            report.pausedReason = paused
            return report
        }
        lock.unlock()

        // Step 0: Ensure the Data Protection Keychain wrapping key is usable BEFORE touching legacy Keychain.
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
            guard allowedServices.contains(slot.service) else {
                let key = Self.slotKey(service: slot.service, account: slot.account)
                report.failedSlots[key] = LocalVaultError.serviceNotAllowed(service: slot.service, domain: domain).localizedDescription
                allTerminal = false
                continue
            }
            let key = Self.slotKey(service: slot.service, account: slot.account)

            // Inspect current vault state under exclusive lock before any legacy read.
            enum Precheck {
                case alreadyDone
                case skipRevoked
                case verifyExisting(VaultEntry)
                case needsLegacyRead
                case failed(String)
            }
            let precheck: Precheck = {
                do {
                    return try withExclusiveFileLock {
                        let doc = try loadDocumentLocked()
                        if let record = doc.migration.slots[key] {
                            switch record.disposition {
                            case .migrated, .absent, .preservedExisting, .writtenDirect, .cleared:
                                return .alreadyDone
                            case .skippedRevoked:
                                if slot.skipIfRevoked { return .alreadyDone }
                            }
                        }
                        if slot.skipIfRevoked {
                            return .skipRevoked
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
            case .skipRevoked:
                do {
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        doc.migration.slots[key] = SlotRecord(disposition: .skippedRevoked, updatedAt: Date())
                        try saveDocumentLocked(doc)
                    }
                    report.skippedCount += 1
                } catch {
                    report.failedSlots[key] = error.localizedDescription
                    allTerminal = false
                }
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

            // Read legacy Keychain item (never deleting or mutating it).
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
                let reason = "Legacy Keychain read canceled or denied (OSStatus \(status)); paused to avoid prompt loops."
                lock.lock()
                migrationPausedReason = reason
                lock.unlock()
                report.pausedReason = reason
                allTerminal = false
                return report

            case .failed(let status):
                report.failedSlots[key] = "Legacy Keychain read failed (OSStatus \(status))."
                allTerminal = false

            case .found(var legacyBytes):
                defer { legacyBytes.resetBytes(in: 0..<legacyBytes.count) }
                do {
                    let metadata = try slot.validator?(legacyBytes) ?? [:]
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        // Respect concurrent direct write/delete that happened while we read legacy.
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
                            throw LocalVaultError.ioFailed("migrated entry missing on read-back")
                        }
                        var verified = try open(entry: persisted, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: wrappingKey)
                        defer { verified.resetBytes(in: 0..<verified.count) }
                        guard verified == legacyBytes else {
                            var rollback = reloaded
                            rollback.entries.removeValue(forKey: key)
                            try? saveDocumentLocked(rollback)
                            throw LocalVaultError.authenticationFailed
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

    /// Non-secret diagnostic summary (counts and status only; never includes secrets or account identifiers).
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
        return "Local vault: signing=\(signing) \(fileSummary)\(pausedPart)"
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
            tag: "ambulando-local-vault-kdf-v1",
            version: Self.currentFormatVersion,
            domain: domain,
            service: service,
            account: account
        )
        return HKDF<SHA256>.deriveKey(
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
            throw LocalVaultError.randomUnavailable
        }
        let salt = Data(saltBytes)
        let entryKey = deriveEntryKey(wrappingKey: wrappingKey, salt: salt, service: service, account: account)
        let aad = Self.canonicalBinding(
            tag: "ambulando-local-vault-aad-v1",
            version: Self.currentFormatVersion,
            domain: domain,
            service: service,
            account: account,
            metadata: metadata
        )
        let box = try AES.GCM.seal(plaintext, using: entryKey, authenticating: aad)
        guard let combined = box.combined else { throw LocalVaultError.authenticationFailed }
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
            throw LocalVaultError.authenticationFailed
        }
        let entryKey = deriveEntryKey(wrappingKey: wrappingKey, salt: entry.salt, service: expectedService, account: expectedAccount)
        let aad = Self.canonicalBinding(
            tag: "ambulando-local-vault-aad-v1",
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
            throw LocalVaultError.authenticationFailed
        }
    }

    // MARK: - Persistence & Locking

    private func validateService(_ service: String) throws {
        guard allowedServices.contains(service) else {
            throw LocalVaultError.serviceNotAllowed(service: service, domain: domain)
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
            throw LocalVaultError.ioFailed("open lock file failed (errno \(errno))")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw LocalVaultError.ioFailed("flock failed (errno \(errno))")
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
            throw LocalVaultError.ioFailed(error.localizedDescription)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc: VaultDocument
        do {
            doc = try decoder.decode(VaultDocument.self, from: data)
        } catch {
            throw LocalVaultError.corruptedVault("invalid JSON structure")
        }
        guard doc.version == Self.currentFormatVersion else {
            throw LocalVaultError.corruptedVault("unsupported vault version \(doc.version)")
        }
        guard doc.domain == domain else {
            throw LocalVaultError.corruptedVault("vault domain mismatch '\(doc.domain)' != '\(domain)'")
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
            throw LocalVaultError.ioFailed("create temp vault file failed (errno \(errno))")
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
                        throw LocalVaultError.ioFailed("write failed (errno \(errno))")
                    }
                    written += n
                }
            }
            if fsync(fd) != 0 {
                throw LocalVaultError.ioFailed("fsync failed (errno \(errno))")
            }
            if Darwin.close(fd) != 0 {
                closed = true
                throw LocalVaultError.ioFailed("close failed (errno \(errno))")
            }
            closed = true
            if rename(tempURL.path, url.path) != 0 {
                throw LocalVaultError.ioFailed("atomic rename failed (errno \(errno))")
            }
        } catch {
            _ = unlink(tempURL.path)
            throw error
        }
    }
}

// MARK: - Mac App Vault Adapters for IdentityService

/// Factory and migration coordinator for the Mac app's human-identity encrypted local vault.
/// Strictly isolated from `studio.otherstuff.ambulando.mac.agent-host.*` services.
public final class MacIdentityVaultStore: Sendable {
    public let vault: EncryptedLocalVault
    public let vaultSecretService: String
    public let sessionService: String
    public let backgroundReadService: String

    public init(
        vaultURL: URL,
        bundleIdentifier: String,
        vaultSecretService: String,
        sessionService: String,
        backgroundReadService: String,
        wrappingKeys: VaultWrappingKeyStore? = nil
    ) {
        self.vaultSecretService = vaultSecretService
        self.sessionService = sessionService
        self.backgroundReadService = backgroundReadService
        let wrapping = wrappingKeys ?? DataProtectionKeychainWrappingKeyStore(
            service: "\(bundleIdentifier).vault-wrapping-key.v1",
            account: "local-vault-wrapping-key",
            bundleIdentifier: bundleIdentifier,
            forbiddenAccessGroupSuffixes: [".agent-host"]
        )
        self.vault = EncryptedLocalVault(
            url: vaultURL,
            domain: "ambulando.mac-app.v1:\(bundleIdentifier)",
            allowedServices: [vaultSecretService, sessionService, backgroundReadService],
            wrappingKeys: wrapping
        )
    }

    public var vaultSecrets: VaultSecretStore {
        EncryptedVaultSecretStore(vault: vault, service: vaultSecretService)
    }

    public var sessionKeys: SessionKeyStore {
        EncryptedVaultSessionKeyStore(vault: vault, service: sessionService)
    }

    public var backgroundCredentials: BackgroundCredentialStore {
        EncryptedVaultBackgroundCredentialStore(vault: vault, service: backgroundReadService)
    }

    /// Runs safe, resumable, verified migration from legacy Mac login Keychain items when an existing
    /// `Identity/vault.json` is present. Respects `session.revoked` and `background-read.revoked` markers.
    @discardableResult
    public func migrateLegacyIfNeeded(
        identityDirectory: URL,
        reader: LegacyKeychainSecretReader = MacLegacyLoginKeychainReader()
    ) -> LegacyMigrationReport {
        let vaultFile = identityDirectory.appendingPathComponent("vault.json")
        guard FileManager.default.fileExists(atPath: vaultFile.path) else {
            var report = LegacyMigrationReport()
            report.completed = true
            return report
        }
        if vault.isMigrationComplete() {
            var report = LegacyMigrationReport()
            report.completed = true
            return report
        }
        let sessionRevoked = FileManager.default.fileExists(atPath: identityDirectory.appendingPathComponent("session.revoked").path)
        let backgroundRevoked = FileManager.default.fileExists(atPath: identityDirectory.appendingPathComponent("background-read.revoked").path)

        let slots: [LegacyMigrationSlot] = [
            LegacyMigrationSlot(service: vaultSecretService, account: "device-secret", skipIfRevoked: false) { data in
                guard data.count == 32 else { throw LocalVaultError.corruptedVault("legacy device-secret length \(data.count) != 32") }
                return [:]
            },
            LegacyMigrationSlot(service: sessionService, account: "session", skipIfRevoked: sessionRevoked) { data in
                let decoded = try JSONDecoder().decode(SessionKey.self, from: data)
                guard decoded.secretKey.count == 32, decoded.publicKeyHex.count == 64 else {
                    throw LocalVaultError.corruptedVault("invalid legacy session credential")
                }
                return ["publicKeyHex": decoded.publicKeyHex]
            },
            LegacyMigrationSlot(service: backgroundReadService, account: "reader", skipIfRevoked: backgroundRevoked) { data in
                let decoded = try JSONDecoder().decode(BackgroundReadCredential.self, from: data)
                guard decoded.secretKey.count == 32, decoded.publicKeyHex.count == 64 else {
                    throw LocalVaultError.corruptedVault("invalid legacy background-read credential")
                }
                return ["publicKeyHex": decoded.publicKeyHex]
            },
        ]
        return vault.migrateLegacySlots(slots, from: reader)
    }
}

public struct EncryptedVaultSecretStore: VaultSecretStore {
    let vault: EncryptedLocalVault
    let service: String

    public init(vault: EncryptedLocalVault, service: String) {
        self.vault = vault
        self.service = service
    }

    public func read() throws -> Data? {
        guard let data = try vault.read(service: service, account: "device-secret") else { return nil }
        guard data.count == 32 else { throw IdentityError.keychainUnavailable }
        return data
    }

    public func write(_ data: Data) throws {
        guard data.count == 32 else { throw IdentityError.keychainUnavailable }
        try vault.write(service: service, account: "device-secret", plaintext: data, allowOverwrite: false)
    }
}

public struct EncryptedVaultSessionKeyStore: SessionKeyStore {
    let vault: EncryptedLocalVault
    let service: String

    public init(vault: EncryptedLocalVault, service: String) {
        self.vault = vault
        self.service = service
    }

    public func hasStoredSession() -> Bool {
        vault.hasEntry(service: service, account: "session")
    }

    public func read() throws -> SessionKey? {
        guard let data = try vault.read(service: service, account: "session") else { return nil }
        return try? JSONDecoder().decode(SessionKey.self, from: data)
    }

    public func write(_ key: SessionKey) throws {
        let encoded = try JSONEncoder().encode(key)
        try vault.write(service: service, account: "session", plaintext: encoded, metadata: ["publicKeyHex": key.publicKeyHex], allowOverwrite: true)
    }

    public func delete() throws {
        try vault.delete(service: service, account: "session")
    }
}

public struct EncryptedVaultBackgroundCredentialStore: BackgroundCredentialStore {
    let vault: EncryptedLocalVault
    let service: String

    public init(vault: EncryptedLocalVault, service: String) {
        self.vault = vault
        self.service = service
    }

    public func hasStoredCredential() -> Bool {
        vault.hasEntry(service: service, account: "reader")
    }

    public func storedPublicKeyHex() -> String? {
        vault.metadata(service: service, account: "reader")?["publicKeyHex"]
    }

    public func read() throws -> BackgroundReadCredential? {
        guard let data = try vault.read(service: service, account: "reader") else { return nil }
        return try? JSONDecoder().decode(BackgroundReadCredential.self, from: data)
    }

    public func write(_ credential: BackgroundReadCredential) throws {
        let encoded = try JSONEncoder().encode(credential)
        try vault.write(service: service, account: "reader", plaintext: encoded, metadata: ["publicKeyHex": credential.publicKeyHex], allowOverwrite: true)
    }

    public func delete() throws {
        try vault.delete(service: service, account: "reader")
    }
}
