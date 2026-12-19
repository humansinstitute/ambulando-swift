import CryptoKit
import Darwin
import Foundation
import Security

/// Storage backend protecting the vault's device-only 256-bit wrapping key.
public enum VaultWrappingKeyBackend: String, Codable, Sendable, Equatable {
    case dataProtectionKeychain = "data_protection_keychain"
    case loginKeychain = "login_keychain"
}

/// Errors from the Mac encrypted local secret vault. Never falls back to plaintext or insecure storage.
public enum LocalVaultError: LocalizedError, Equatable, Sendable {
    case signingPrerequisitesMissing(String)
    case downgradeRefused(String)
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
            "Ambulando's encrypted local vault cannot verify its code-signing boundary (\(detail)). Your identity and data have been kept untouched."
        case .downgradeRefused(let detail):
            "This encrypted local vault is protected by the macOS Data Protection Keychain and cannot be opened or downgraded by an ad-hoc or unprovisioned build (\(detail)). Reinstall a provisioned build to unlock it; your existing identity and data have been left untouched."
        case .serviceNotAllowed(let service, let domain):
            "Credential service '\(service)' is not allowed in vault domain '\(domain)'."
        case .wrappingKeyUnavailable(let status):
            "The Mac vault key is unavailable (OSStatus \(status)). Restore the original login Keychain and signing setup before retrying."
        case .keychainLocked:
            "Unlock the login Keychain and relaunch Ambulando with the original signed build. Existing keys have been kept."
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

/// Code-signing and entitlement readiness for macOS encrypted local vault wrapping keys.
public enum VaultSigningStatus: Sendable, Equatable {
    /// Stable Apple signing identity + provisioning-backed Data Protection Keychain entitlements verified.
    case ready(teamIdentifier: String, bundleIdentifier: String, accessGroup: String)
    /// Ad-hoc or unprovisioned local Mac build: Data Protection Keychain is unavailable, so the vault uses
    /// one isolated per-bundle wrapping key in the macOS login Keychain (default per-executable ACL).
    /// Never downgrades an existing Data Protection Keychain vault.
    case loginKeychainOnly(bundleIdentifier: String, reason: String)
    /// Cross-boundary entitlement/identifier violation or unreadable code signature; fails closed.
    case unavailable(reason: String)

    /// True only when macOS Data Protection Keychain prerequisites are fully satisfied.
    public var isDataProtectionReady: Bool {
        if case .ready = self { return true }
        return false
    }

    /// True when the process can safely operate an encrypted local vault (either Data Protection Keychain
    /// or isolated per-bundle login Keychain wrapping key).
    public var isReady: Bool {
        switch self {
        case .ready, .loginKeychainOnly: true
        case .unavailable: false
        }
    }

    public var preferredBackend: VaultWrappingKeyBackend? {
        switch self {
        case .ready: .dataProtectionKeychain
        case .loginKeychainOnly: .loginKeychain
        case .unavailable: nil
        }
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
        if let signingIdentifier, !signingIdentifier.isEmpty, signingIdentifier != expectedBundleIdentifier {
            return .unavailable(reason: "code signing identifier '\(signingIdentifier)' does not match expected bundle '\(expectedBundleIdentifier)'")
        }
        let expectedGroup = trimmedTeam.isEmpty ? nil : "\(trimmedTeam).\(expectedBundleIdentifier)"
        let normalizedGroups = keychainAccessGroups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for group in normalizedGroups where !group.isEmpty {
            for forbidden in forbiddenAccessGroupSuffixes where group.hasSuffix(forbidden) && group != expectedGroup {
                return .unavailable(reason: "keychain-access-groups contains forbidden cross-boundary group '\(group)'")
            }
        }
        guard let expectedGroup else {
            return .loginKeychainOnly(
                bundleIdentifier: expectedBundleIdentifier,
                reason: "ad-hoc or unsigned local build (no Apple Developer Team ID); using isolated per-bundle login Keychain wrapping key"
            )
        }
        let authorizedByGroups = normalizedGroups.contains(expectedGroup)
        let authorizedByAppID = applicationIdentifier == expectedGroup
        guard authorizedByGroups || authorizedByAppID else {
            return .loginKeychainOnly(
                bundleIdentifier: expectedBundleIdentifier,
                reason: "missing provisioning-backed entitlement for keychain access group '\(expectedGroup)'; using isolated per-bundle login Keychain wrapping key"
            )
        }
        return .ready(teamIdentifier: trimmedTeam, bundleIdentifier: expectedBundleIdentifier, accessGroup: expectedGroup)
    }
}

/// Process-wide, including replacement stores, duplicate-item races and cache eviction.
final class PersonalPromptBudget: @unchecked Sendable {
    static let shared = PersonalPromptBudget()
    private let lock = NSLock()
    private var available = true

    func claim() -> Bool {
        lock.withLock {
            defer { available = false }
            return available
        }
    }
}

// File-based Keychain can ignore per-query UI flags. Serialize all app calls,
// including fixtures, and leave interaction disabled outside the single read.
enum AppKeychain {
    #if os(macOS)
    private static let lock = NSLock()
    #endif

    static func perform(personalUnlock: Bool = false, _ operation: () -> OSStatus) -> OSStatus {
        #if os(macOS)
        return lock.withLock {
            let interactive = personalUnlock && PersonalPromptBudget.shared.claim()
            guard SecKeychainSetUserInteractionAllowed(interactive) == errSecSuccess else {
                return errSecInteractionNotAllowed
            }
            defer {
                if interactive && SecKeychainSetUserInteractionAllowed(false) != errSecSuccess { exit(1) }
            }
            return operation()
        }
        #else
        return operation()
        #endif
    }
}

/// Device-only 256-bit wrapping key storage backing an encrypted local vault.
public protocol VaultWrappingKeyStore: Sendable {
    func signingStatus() -> VaultSigningStatus
    func loadKey(for backend: VaultWrappingKeyBackend) throws -> Data?
    func loadOrCreateKey(for backend: VaultWrappingKeyBackend) throws -> Data
    func clearCachedKey()
    func resetInteractionCircuitBreaker()
    var isInteractionDenied: Bool { get }
}

/// Stores one random 32-byte device-only wrapping key per bundle in either:
/// - macOS Data Protection Keychain (`kSecUseDataProtectionKeychain: true`, bundle-isolated access group) when
///   signed with a stable Apple identity and matching provisioning profile, OR
/// - macOS login Keychain (`kSecAttrSynchronizable: false`, `WhenUnlockedThisDeviceOnly`, default per-executable ACL,
///   NEVER unrestricted ACLs) for ordinary local ad-hoc / unprovisioned builds.
///
/// Never falls back to plaintext or disk-stored keys, and never creates a weaker login Keychain key from a
/// provisioned build.
public final class DataProtectionKeychainWrappingKeyStore: VaultWrappingKeyStore, @unchecked Sendable {
    public let service: String
    public let loginKeychainService: String
    public let loginKeychainLabel: String
    public let account: String
    public let bundleIdentifier: String
    public let forbiddenAccessGroupSuffixes: [String]
    private let prerequisiteChecker: VaultSigningPrerequisiteChecker
    private let lock = NSLock()
    private var cachedKeys: [VaultWrappingKeyBackend: Data] = [:]
    private var interactionDeniedBackend: VaultWrappingKeyBackend?

    public init(
        service: String,
        loginKeychainService: String? = nil,
        loginKeychainLabel: String = "Ambulando Personal Vault Key",
        account: String = "local-vault-wrapping-key",
        bundleIdentifier: String,
        forbiddenAccessGroupSuffixes: [String] = [".agent-host"],
        prerequisiteChecker: VaultSigningPrerequisiteChecker = MacCodeSigningPrerequisiteChecker()
    ) {
        self.service = service
        self.loginKeychainService = loginKeychainService ?? "\(bundleIdentifier).vault-wrapping-key.login.v1"
        self.loginKeychainLabel = loginKeychainLabel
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

    public var isInteractionDenied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return interactionDeniedBackend != nil
    }

    public func resetInteractionCircuitBreaker() {
        lock.lock()
        defer { lock.unlock() }
        interactionDeniedBackend = nil
    }

    public func clearCachedKey() {
        lock.lock()
        defer { lock.unlock() }
        for key in Array(cachedKeys.keys) {
            if var data = cachedKeys.removeValue(forKey: key) {
                data.resetBytes(in: 0..<data.count)
            }
        }
    }

    private func requireDPKAccessGroup() throws -> String {
        switch signingStatus() {
        case .ready(_, _, let accessGroup):
            return accessGroup
        case .loginKeychainOnly(_, let reason):
            throw LocalVaultError.signingPrerequisitesMissing(reason)
        case .unavailable(let reason):
            throw LocalVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func requireLoginKeychainReadable() throws {
        switch signingStatus() {
        case .ready, .loginKeychainOnly:
            return
        case .unavailable(let reason):
            throw LocalVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func baseQuery(for backend: VaultWrappingKeyBackend) throws -> [String: Any] {
        switch backend {
        case .dataProtectionKeychain:
            let accessGroup = try requireDPKAccessGroup()
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecAttrSynchronizable as String: false,
            ]
            #if os(macOS)
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            #endif
            return query
        case .loginKeychain:
            try requireLoginKeychainReadable()
            // Default macOS login Keychain ACL: restricts access strictly to the creating executable.
            // Never sets a custom unrestricted SecAccess list.
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: loginKeychainService,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false,
            ]
        }
    }

    public func loadKey(for backend: VaultWrappingKeyBackend) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedKeys[backend] { return Data(cached) }
        if interactionDeniedBackend == backend { throw LocalVaultError.keychainLocked }
        return try loadKeyLocked(for: backend)
    }

    // A PIN action retries here, synchronously under the store lock. Never leave
    // an interactive grant for a background reader to claim later.
    fileprivate func retryPersonalUnlock() throws {
        try lock.withLock {
            guard cachedKeys[.loginKeychain] == nil else { return }
            guard try loadKeyLocked(for: .loginKeychain) != nil else {
                throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
            }
            interactionDeniedBackend = nil
        }
    }

    private func loadKeyLocked(for backend: VaultWrappingKeyBackend) throws -> Data? {
        var query = try baseQuery(for: backend)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = AppKeychain.perform(personalUnlock: backend == .loginKeychain) { SecItemCopyMatching(query as CFDictionary, &result) }
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement {
            throw LocalVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected entitlements with errSecMissingEntitlement (-34018) for '\(bundleIdentifier)'")
        }
        if status == errSecInteractionNotAllowed || status == errSecUserCanceled || status == errSecAuthFailed {
            interactionDeniedBackend = backend
            throw LocalVaultError.keychainLocked
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKeys[backend] = Data(data)
        return data
    }

    public func loadOrCreateKey(for backend: VaultWrappingKeyBackend) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedKeys[backend] { return Data(cached) }
        if interactionDeniedBackend == backend { throw LocalVaultError.keychainLocked }
        if backend == .loginKeychain, signingStatus().isDataProtectionReady {
            throw LocalVaultError.signingPrerequisitesMissing("provisioned builds must create Data Protection Keychain wrapping keys rather than login Keychain keys")
        }
        if let existing = try loadKeyLocked(for: backend) { return existing }

        var query = try baseQuery(for: backend)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw LocalVaultError.randomUnavailable
        }
        var created = Data(bytes)
        _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        defer { created.resetBytes(in: 0..<created.count) }

        query[kSecValueData as String] = created
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if backend == .loginKeychain {
            query[kSecAttrLabel as String] = loginKeychainLabel
        }
        #if os(macOS)
        if backend == .loginKeychain { query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        #endif
        let status = AppKeychain.perform { SecItemAdd(query as CFDictionary, nil) }
        if status == errSecDuplicateItem {
            if let existing = try loadKeyLocked(for: backend) { return existing }
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
        }
        if status == errSecMissingEntitlement {
            throw LocalVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected entitlements with errSecMissingEntitlement (-34018) for '\(bundleIdentifier)'")
        }
        if status == errSecInteractionNotAllowed || status == errSecUserCanceled || status == errSecAuthFailed {
            interactionDeniedBackend = backend
            throw LocalVaultError.keychainLocked
        }
        guard status == errSecSuccess else {
            throw LocalVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKeys[backend] = Data(created)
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
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if os(macOS)
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        #endif
        var result: CFTypeRef?
        let status = AppKeychain.perform { SecItemCopyMatching(query as CFDictionary, &result) }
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
        /// Wrapping key backend protecting all entries in this document.
        /// Pre-267 (build 266) vault files omitted this key and were exclusively Data Protection Keychain backed;
        /// existing files on disk with `nil` are therefore treated as `.dataProtectionKeychain` (never downgraded).
        var wrappingKeyBackend: VaultWrappingKeyBackend?
        var migration: MigrationLedger
        var entries: [String: VaultEntry]

        static func empty(domain: String, backend: VaultWrappingKeyBackend? = nil) -> VaultDocument {
            VaultDocument(
                version: EncryptedLocalVault.currentFormatVersion,
                domain: domain,
                wrappingKeyBackend: backend,
                migration: MigrationLedger(),
                entries: [:]
            )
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

    public func retryPersonalUnlock() throws {
        if storedBackend() == .loginKeychain {
            try (wrappingKeys as? DataProtectionKeychainWrappingKeyStore)?.retryPersonalUnlock()
        }
    }

    public func clearCachedWrappingKey() {
        wrappingKeys.clearCachedKey()
    }

    /// Resets per-process circuit breakers (migration and Keychain interaction denial) after an explicit user retry.
    public func resetMigrationCircuitBreaker() {
        lock.lock()
        migrationPausedReason = nil
        lock.unlock()
        wrappingKeys.resetInteractionCircuitBreaker()
    }

    public var isInteractionDenied: Bool {
        wrappingKeys.isInteractionDenied
    }

    /// Non-secret compatibility check (0 Keychain calls, 0 decryptions).
    /// Fails closed if the process violates signing boundaries, the vault is corrupted, or an ad-hoc/unprovisioned
    /// build attempts to open an existing Data Protection Keychain vault (no silent downgrade).
    public func checkCompatibility() throws {
        try withExclusiveFileLock {
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            let doc = try loadDocumentLocked()
            _ = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
        }
    }

    /// Non-secret inspection of the persisted vault's wrapping-key backend (`nil` if no vault file exists yet).
    public func storedBackend() -> VaultWrappingKeyBackend? {
        try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            return doc.wrappingKeyBackend ?? .dataProtectionKeychain
        }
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
    /// Refuses silent downgrade if an existing Data Protection Keychain vault is opened by an unprovisioned build;
    /// safely upgrades an existing login-Keychain vault when opened by a provisioned build.
    public func read(service: String, account: String) throws -> Data? {
        try read(service: service, account: account, importing: nil)
    }

    // Workspace slots are discovered lazily. Keep lookup, import and readback under
    // the vault lock so a racing clear or install cannot resurrect or replace a key.
    func read(service: String, account: String, importing legacy: LegacyKeychainSecretReader?) throws -> Data? {
        try validateService(service)
        return try withExclusiveFileLock {
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            var doc = try loadDocumentLocked()
            var activeBackend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
            let key = Self.slotKey(service: service, account: account)
            let missing = doc.entries[key] == nil
            if missing {
                switch doc.migration.slots[key]?.disposition {
                case .migrated, .writtenDirect, .preservedExisting:
                    throw LocalVaultError.corruptedVault("Missing previously stored entry")
                case .absent, .cleared, .skippedRevoked: return nil
                case nil: if legacy == nil { return nil }
                }
            }
            var wrappingKey: Data
            if missing && doc.entries.isEmpty && activeBackend == wrappingKeys.signingStatus().preferredBackend {
                wrappingKey = try wrappingKeys.loadOrCreateKey(for: activeBackend)
            } else if activeBackend == .loginKeychain, wrappingKeys.signingStatus().isDataProtectionReady {
                let (upgraded, dpkKey) = try upgradeFromLoginKeychainToDPKLocked(doc: doc)
                doc = upgraded
                activeBackend = .dataProtectionKeychain
                wrappingKey = dpkKey
            } else {
                guard let loaded = try wrappingKeys.loadKey(for: activeBackend) else {
                    throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
                }
                wrappingKey = loaded
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            if missing, let legacy {
                let bytes: Data
                switch legacy.readLegacySecret(service: service, account: account) {
                case .notFound: return nil
                case .interactionDenied where service == WorkspaceVaultStorage.keys:
                    throw LegacyWorkspaceKeyDenied()
                case .interactionDenied, .failed: throw LocalVaultError.keychainLocked
                case .found(let value): bytes = value
                }
                try WorkspaceVaultStorage.validate(bytes, service: service, account: account)
                doc.entries[key] = try seal(plaintext: bytes, service: service, account: account,
                                            metadata: [:], wrappingKey: wrappingKey)
                doc.wrappingKeyBackend = activeBackend
                doc.migration.slots[key] = SlotRecord(disposition: .migrated, updatedAt: Date())
                try saveDocumentLocked(doc)
                guard let persisted = try loadDocumentLocked().entries[key],
                      try open(entry: persisted, expectedService: service, expectedAccount: account,
                               wrappingKey: wrappingKey) == bytes else { throw LocalVaultError.authenticationFailed }
                return bytes
            }
            guard let entry = doc.entries[key] else { return nil }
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
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            var doc = try loadDocumentLocked()
            var activeBackend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
            let key = Self.slotKey(service: service, account: account)
            if !allowOverwrite, doc.entries[key] != nil {
                throw LocalVaultError.entryAlreadyExists(service: service, account: account)
            }
            var wrappingKey: Data
            if fileExists, activeBackend == .loginKeychain, wrappingKeys.signingStatus().isDataProtectionReady {
                let (upgraded, dpkKey) = try upgradeFromLoginKeychainToDPKLocked(doc: doc)
                doc = upgraded
                activeBackend = .dataProtectionKeychain
                wrappingKey = dpkKey
            } else if !doc.entries.isEmpty {
                guard let existing = try wrappingKeys.loadKey(for: activeBackend) else {
                    throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
                }
                wrappingKey = existing
            } else {
                wrappingKey = try wrappingKeys.loadOrCreateKey(for: activeBackend)
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            let entry = try seal(plaintext: plaintext, service: service, account: account, metadata: metadata, wrappingKey: wrappingKey)
            doc.wrappingKeyBackend = activeBackend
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
            let activeBackend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
            let key = Self.slotKey(service: service, account: account)
            let hadEntry = doc.entries.removeValue(forKey: key) != nil
            let hadCleared = doc.migration.slots[key]?.disposition == .cleared
            guard fileExists || hadEntry || !hadCleared else { return }
            if doc.wrappingKeyBackend == nil {
                doc.wrappingKeyBackend = activeBackend
            }
            doc.migration.slots[key] = SlotRecord(disposition: .cleared, updatedAt: Date())
            try saveDocumentLocked(doc)
        }
    }

    /// Safe, resumable, verified one-time migration from legacy login Keychain slots into this encrypted vault.
    ///
    /// Guarantees:
    /// - Refuses silent downgrade if an existing Data Protection Keychain vault is opened by an unprovisioned build.
    /// - Safely upgrades an existing login-Keychain vault to Data Protection Keychain when opened by a provisioned build.
    /// - Never reads legacy Keychain unless wrapping-key prerequisites succeed first.
    /// - Never deletes or mutates legacy Keychain items (preserves legacy recovery).
    /// - Verifies each written entry by re-reading from disk and decrypting back to exact byte equality before marking complete.
    /// - Stops immediately and latches a per-process circuit breaker if Keychain interaction is denied (no prompt loops).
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

        // Step 0: Verify compatibility, safely upgrade login-Keychain vaults when provisioned,
        // and short-circuit with 0 Keychain reads when all slots are already terminal.
        var activeBackend: VaultWrappingKeyBackend
        var wrappingKey: Data? = nil
        do {
            enum InitOutcome {
                case alreadyComplete
                case ready(VaultWrappingKeyBackend, Data?)
            }
            let outcome: InitOutcome = try withExclusiveFileLock {
                let fileExists = FileManager.default.fileExists(atPath: url.path)
                var doc = try loadDocumentLocked()
                var backend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
                var preloadedKey: Data? = nil
                if fileExists, backend == .loginKeychain, wrappingKeys.signingStatus().isDataProtectionReady {
                    let (upgraded, dpkKey) = try upgradeFromLoginKeychainToDPKLocked(doc: doc)
                    doc = upgraded
                    backend = .dataProtectionKeychain
                    preloadedKey = dpkKey
                }
                let allAlreadyTerminal = doc.migration.completedAt != nil && slots.allSatisfy { slot in
                    guard allowedServices.contains(slot.service) else { return false }
                    let key = Self.slotKey(service: slot.service, account: slot.account)
                    guard let record = doc.migration.slots[key] else { return false }
                    switch record.disposition {
                    case .migrated, .absent, .preservedExisting, .writtenDirect, .cleared:
                        return true
                    case .skippedRevoked:
                        return slot.skipIfRevoked
                    }
                }
                if allAlreadyTerminal {
                    if var k = preloadedKey { k.resetBytes(in: 0..<k.count) }
                    return .alreadyComplete
                }
                if preloadedKey == nil && !doc.entries.isEmpty {
                    guard let key = try wrappingKeys.loadKey(for: backend) else {
                        throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
                    }
                    preloadedKey = key
                }
                return .ready(backend, preloadedKey)
            }
            switch outcome {
            case .alreadyComplete:
                report.skippedCount = slots.count
                report.completed = true
                return report
            case .ready(let backend, let preloaded):
                activeBackend = backend
                wrappingKey = preloaded
            }
            if wrappingKey == nil {
                wrappingKey = try wrappingKeys.loadOrCreateKey(for: activeBackend)
            }
        } catch {
            let reason = error.localizedDescription
            lock.lock()
            migrationPausedReason = reason
            lock.unlock()
            report.pausedReason = reason
            return report
        }
        guard var unwrappedKey = wrappingKey else { return report }
        defer { unwrappedKey.resetBytes(in: 0..<unwrappedKey.count) }
        let keyMaterial = unwrappedKey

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
                        if doc.wrappingKeyBackend == nil { doc.wrappingKeyBackend = activeBackend }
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
                    var opened = try open(entry: existing, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: keyMaterial)
                    defer { opened.resetBytes(in: 0..<opened.count) }
                    try withExclusiveFileLock {
                        var doc = try loadDocumentLocked()
                        if doc.wrappingKeyBackend == nil { doc.wrappingKeyBackend = activeBackend }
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
                            if doc.wrappingKeyBackend == nil { doc.wrappingKeyBackend = activeBackend }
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
                let reason = "Legacy Keychain access denied (OSStatus \(status)). Unlock the login Keychain and relaunch with the previously authorized build."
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
                            if doc.wrappingKeyBackend == nil { doc.wrappingKeyBackend = activeBackend }
                            doc.migration.slots[key] = SlotRecord(disposition: .preservedExisting, updatedAt: Date())
                            try saveDocumentLocked(doc)
                            return
                        }
                        let entry = try seal(plaintext: legacyBytes, service: slot.service, account: slot.account, metadata: metadata, wrappingKey: keyMaterial)
                        doc.wrappingKeyBackend = activeBackend
                        doc.entries[key] = entry
                        try saveDocumentLocked(doc)

                        // Verified read-back directly from disk before recording `.migrated`.
                        let reloaded = try loadDocumentLocked()
                        guard let persisted = reloaded.entries[key] else {
                            throw LocalVaultError.ioFailed("migrated entry missing on read-back")
                        }
                        var verified = try open(entry: persisted, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: keyMaterial)
                        defer { verified.resetBytes(in: 0..<verified.count) }
                        guard verified == legacyBytes else {
                            var rollback = reloaded
                            rollback.entries.removeValue(forKey: key)
                            try? saveDocumentLocked(rollback)
                            throw LocalVaultError.authenticationFailed
                        }
                        var finalized = reloaded
                        finalized.wrappingKeyBackend = activeBackend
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
                    if doc.wrappingKeyBackend == nil { doc.wrappingKeyBackend = activeBackend }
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
        case .ready(_, _, let group): "data_protection_ready(\(group))"
        case .loginKeychainOnly(_, let reason): "login_keychain_only(\(reason))"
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
            let backend = (doc.wrappingKeyBackend ?? .dataProtectionKeychain).rawValue
            let state = doc.migration.completedAt != nil ? "completed" : "partial(\(doc.migration.slots.count))"
            var compat = "ok"
            do {
                _ = try verifyCompatibilityLocked(doc: doc, fileExists: true)
            } catch {
                compat = "blocked(\(error.localizedDescription))"
            }
            return "file=present backend=\(backend) entries=\(doc.entries.count) migration=\(state) compatibility=\(compat)"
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

    // MARK: - Persistence, Compatibility & Locking

    private func verifyCompatibilityLocked(doc: VaultDocument, fileExists: Bool) throws -> VaultWrappingKeyBackend {
        let status = wrappingKeys.signingStatus()
        guard let preferred = status.preferredBackend else {
            if case .unavailable(let reason) = status {
                throw LocalVaultError.signingPrerequisitesMissing(reason)
            }
            throw LocalVaultError.signingPrerequisitesMissing("signing status unavailable")
        }
        guard fileExists else {
            return preferred
        }
        let existingBackend = doc.wrappingKeyBackend ?? .dataProtectionKeychain
        if existingBackend == .dataProtectionKeychain && preferred != .dataProtectionKeychain {
            let detail: String = if case .loginKeychainOnly(_, let reason) = status {
                reason
            } else {
                "Data Protection Keychain entitlements are not present in this build"
            }
            throw LocalVaultError.downgradeRefused(detail)
        }
        return existingBackend
    }

    /// Atomically upgrades an existing login-Keychain-wrapped vault to Data Protection Keychain protection with
    /// verified byte-for-byte read-back. Leaves the existing vault and old login-Keychain key untouched on any failure.
    private func upgradeFromLoginKeychainToDPKLocked(doc: VaultDocument) throws -> (VaultDocument, Data) {
        let dpkKey = try wrappingKeys.loadOrCreateKey(for: .dataProtectionKeychain)
        if doc.entries.isEmpty {
            var upgraded = doc
            upgraded.wrappingKeyBackend = .dataProtectionKeychain
            try saveDocumentLocked(upgraded)
            return (upgraded, dpkKey)
        }

        let originalBytes: Data
        do {
            originalBytes = try Data(contentsOf: url)
        } catch {
            throw LocalVaultError.ioFailed(error.localizedDescription)
        }

        guard var loginKey = try wrappingKeys.loadKey(for: .loginKeychain) else {
            throw LocalVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
        }
        defer { loginKey.resetBytes(in: 0..<loginKey.count) }

        var plaintexts: [String: Data] = [:]
        defer {
            for key in Array(plaintexts.keys) {
                if var data = plaintexts.removeValue(forKey: key) {
                    data.resetBytes(in: 0..<data.count)
                }
            }
        }

        var rewrappedEntries: [String: VaultEntry] = [:]
        for (slotKey, entry) in doc.entries {
            let expectedSlot = Self.slotKey(service: entry.service, account: entry.account)
            guard expectedSlot == slotKey else {
                throw LocalVaultError.authenticationFailed
            }
            let clear = try open(entry: entry, expectedService: entry.service, expectedAccount: entry.account, wrappingKey: loginKey)
            plaintexts[slotKey] = clear
            rewrappedEntries[slotKey] = try seal(
                plaintext: clear,
                service: entry.service,
                account: entry.account,
                metadata: entry.metadata,
                wrappingKey: dpkKey
            )
        }

        var upgraded = doc
        upgraded.wrappingKeyBackend = .dataProtectionKeychain
        upgraded.entries = rewrappedEntries
        try saveDocumentLocked(upgraded)

        do {
            let reloaded = try loadDocumentLocked()
            guard reloaded.wrappingKeyBackend == .dataProtectionKeychain,
                  reloaded.entries.count == plaintexts.count else {
                throw LocalVaultError.authenticationFailed
            }
            for (slotKey, expectedPlaintext) in plaintexts {
                guard let persisted = reloaded.entries[slotKey] else {
                    throw LocalVaultError.authenticationFailed
                }
                var verified = try open(
                    entry: persisted,
                    expectedService: persisted.service,
                    expectedAccount: persisted.account,
                    wrappingKey: dpkKey
                )
                defer { verified.resetBytes(in: 0..<verified.count) }
                guard verified == expectedPlaintext else {
                    throw LocalVaultError.authenticationFailed
                }
            }
            return (reloaded, dpkKey)
        } catch {
            try? writeFileAtomicallyLocked(originalBytes)
            throw error
        }
    }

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
    private static let agentService = "studio.otherstuff.ambulando.mac.personal.agent-envelope.v1"
    public func agentKey() throws -> Data? {
        try vault.read(service: Self.agentService, account: "agent-host")
    }

    public func preserveAgentKey(_ key: Data) throws {
        guard key.count == 32 else { throw LocalVaultError.authenticationFailed }
        try vault.write(service: Self.agentService, account: "agent-host", plaintext: key, allowOverwrite: false)
        guard try agentKey() == key else { throw LocalVaultError.authenticationFailed }
    }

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
            allowedServices: [vaultSecretService, sessionService, backgroundReadService, Self.agentService, WorkspaceVaultStorage.keys, WorkspaceVaultStorage.flags],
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
            do {
                try vault.checkCompatibility()
                report.completed = true
            } catch {
                report.pausedReason = error.localizedDescription
            }
            return report
        }
        if vault.isMigrationComplete() {
            var report = LegacyMigrationReport()
            do {
                try vault.checkCompatibility()
                // If an existing login-Keychain vault is opened by a provisioned build, trigger safe verified upgrade.
                if vault.storedBackend() == .loginKeychain, vault.signingStatus().isDataProtectionReady {
                    return vault.migrateLegacySlots([], from: reader)
                }
                report.completed = true
            } catch {
                report.pausedReason = error.localizedDescription
            }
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
