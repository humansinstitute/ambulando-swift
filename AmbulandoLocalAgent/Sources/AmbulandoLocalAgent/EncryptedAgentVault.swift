import CryptoKit
import Darwin
import Foundation
import P256K
import Security

/// Storage backend protecting the Agent Host vault's device-only 256-bit wrapping key.
public enum AgentVaultWrappingKeyBackend: String, Codable, Sendable, Equatable {
    case dataProtectionKeychain = "data_protection_keychain"
    case loginKeychain = "login_keychain"
}

/// Explicit errors for the Agent Host encrypted local vault. Never falls back to plaintext or insecure storage.
public enum AgentVaultError: LocalizedError, Equatable, Sendable {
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
            "Ambulando Agent Host's encrypted local vault cannot verify its code-signing boundary (\(detail)). Existing agent keys and state have been kept untouched."
        case .downgradeRefused(let detail):
            "The Agent Host encrypted local vault is protected by the macOS Data Protection Keychain and cannot be opened or downgraded by an ad-hoc or unprovisioned helper build (\(detail)). Reinstall a provisioned build to unlock it; existing agent keys and state have been left untouched."
        case .serviceNotAllowed(let service, let domain):
            "Credential service '\(service)' is not allowed in agent host vault domain '\(domain)'."
        case .wrappingKeyUnavailable(let status):
            "The Agent Host Mac Keychain wrapping key is unavailable (OSStatus \(status))."
        case .keychainLocked:
            "The Mac Keychain is locked or access was denied right now."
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
    case loginKeychainOnly(bundleIdentifier: String, reason: String)
    case unavailable(reason: String)

    public var isDataProtectionReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isReady: Bool {
        switch self {
        case .ready, .loginKeychainOnly: true
        case .unavailable: false
        }
    }

    public var preferredBackend: AgentVaultWrappingKeyBackend? {
        switch self {
        case .ready: .dataProtectionKeychain
        case .loginKeychainOnly: .loginKeychain
        case .unavailable: nil
        }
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
        if let signingIdentifier, !signingIdentifier.isEmpty, signingIdentifier != expectedBundleIdentifier {
            return .unavailable(reason: "helper code signing identifier '\(signingIdentifier)' does not match expected '\(expectedBundleIdentifier)'")
        }
        let expectedGroup = trimmedTeam.isEmpty ? nil : "\(trimmedTeam).\(expectedBundleIdentifier)"
        let normalizedGroups = keychainAccessGroups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for group in normalizedGroups where !group.isEmpty {
            for forbidden in forbiddenAccessGroupSuffixes where group.hasSuffix(forbidden) && group != expectedGroup {
                return .unavailable(reason: "helper keychain-access-groups contains forbidden personal-app group '\(group)'")
            }
        }
        guard let expectedGroup else {
            return .loginKeychainOnly(
                bundleIdentifier: expectedBundleIdentifier,
                reason: "ad-hoc or unsigned helper build (no Apple Developer Team ID); using separate agent key with personal unlock"
            )
        }
        let authorizedByGroups = normalizedGroups.contains(expectedGroup)
        let authorizedByAppID = applicationIdentifier == expectedGroup
        guard authorizedByGroups || authorizedByAppID else {
            return .loginKeychainOnly(
                bundleIdentifier: expectedBundleIdentifier,
                reason: "helper missing provisioning-backed entitlement for '\(expectedGroup)'; using separate agent key with personal unlock"
            )
        }
        return .ready(teamIdentifier: trimmedTeam, bundleIdentifier: expectedBundleIdentifier, accessGroup: expectedGroup)
    }
}

public protocol AgentVaultWrappingKeyStore: Sendable {
    func signingStatus() -> AgentVaultSigningStatus
    func loadKey(for backend: AgentVaultWrappingKeyBackend) throws -> Data?
    func loadOrCreateKey(for backend: AgentVaultWrappingKeyBackend) throws -> Data
    func clearCachedKey()
    func resetInteractionCircuitBreaker()
    var isInteractionDenied: Bool { get }
}

/// Device-only random 256-bit wrapping key stored exclusively for `AmbulandoAgentHost.app`
/// (`studio.otherstuff.ambulando.mac.agent-host`) in either:
/// - macOS Data Protection Keychain (`<TeamID>.studio.otherstuff.ambulando.mac.agent-host`) when provisioned, OR
/// - macOS login Keychain (isolated helper service, `WhenUnlockedThisDeviceOnly`, `Synchronizable: false`, default
///   per-executable ACL, NEVER unrestricted ACLs) for ordinary local ad-hoc / unprovisioned builds.
/// Never accesses human app groups or services.
public final class AgentDataProtectionWrappingKeyStore: AgentVaultWrappingKeyStore, @unchecked Sendable {
    public static let helperBundleIdentifier = "studio.otherstuff.ambulando.mac.agent-host"
    public static let defaultService = "studio.otherstuff.ambulando.mac.agent-host.vault-wrapping-key.v1"
    public static let defaultLoginKeychainService = "studio.otherstuff.ambulando.mac.agent-host.vault-wrapping-key.login.v1"
    public static let defaultLoginKeychainLabel = "Ambulando Local Agent Vault Key"
    public static let defaultAccount = "local-vault-wrapping-key"
    public static let forbiddenHumanAccessGroupSuffixes = [
        ".studio.otherstuff.ambulando.mac",
        ".studio.otherstuff.ambulando.mac.debug",
        ".studio.otherstuff.ambulando.mac.test",
        ".studio.otherstuff.ambulando.native",
    ]

    public let service: String
    public let loginKeychainService: String
    public let loginKeychainLabel: String
    public let account: String
    public let bundleIdentifier: String
    public let forbiddenAccessGroupSuffixes: [String]
    private let prerequisiteChecker: AgentVaultSigningPrerequisiteChecker
    private let lock = NSLock()
    private var cachedKeys: [AgentVaultWrappingKeyBackend: Data] = [:]
    private var interactionDeniedBackend: AgentVaultWrappingKeyBackend?

    public init(
        service: String = AgentDataProtectionWrappingKeyStore.defaultService,
        loginKeychainService: String = AgentDataProtectionWrappingKeyStore.defaultLoginKeychainService,
        loginKeychainLabel: String = AgentDataProtectionWrappingKeyStore.defaultLoginKeychainLabel,
        account: String = AgentDataProtectionWrappingKeyStore.defaultAccount,
        bundleIdentifier: String = AgentDataProtectionWrappingKeyStore.helperBundleIdentifier,
        forbiddenAccessGroupSuffixes: [String] = AgentDataProtectionWrappingKeyStore.forbiddenHumanAccessGroupSuffixes,
        prerequisiteChecker: AgentVaultSigningPrerequisiteChecker = MacAgentSigningPrerequisiteChecker()
    ) {
        self.service = service
        self.loginKeychainService = loginKeychainService
        self.loginKeychainLabel = loginKeychainLabel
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
            throw AgentVaultError.signingPrerequisitesMissing(reason)
        case .unavailable(let reason):
            throw AgentVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func requireLoginKeychainReadable() throws {
        switch signingStatus() {
        case .ready, .loginKeychainOnly:
            return
        case .unavailable(let reason):
            throw AgentVaultError.signingPrerequisitesMissing(reason)
        }
    }

    private func baseQuery(for backend: AgentVaultWrappingKeyBackend) throws -> [String: Any] {
        switch backend {
        case .dataProtectionKeychain:
            let accessGroup = try requireDPKAccessGroup()
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecAttrSynchronizable as String: false,
                kSecUseDataProtectionKeychain as String: true,
            ]
        case .loginKeychain:
            try requireLoginKeychainReadable()
            // Default macOS login Keychain ACL: restricts access strictly to the creating helper executable.
            // Never sets a custom unrestricted SecAccess list.
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: loginKeychainService,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false,
            ]
        }
    }

    public func loadKey(for backend: AgentVaultWrappingKeyBackend) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedKeys[backend] { return Data(cached) }
        if interactionDeniedBackend == backend { throw AgentVaultError.keychainLocked }
        return try loadKeyLocked(for: backend)
    }

    func acceptAgentKey(_ key: Data) throws {
        try lock.withLock {
            guard key.count == 32, cachedKeys[.loginKeychain].map({ $0 == key }) ?? true else {
                throw AgentVaultError.authenticationFailed
            }
            cachedKeys[.loginKeychain] = key
            interactionDeniedBackend = nil
        }
    }

    // Explicit retries may recover an already authorized item, never request UI.
    func importIndependentKey() throws -> Data? {
        try lock.withLock {
            if let key = cachedKeys[.loginKeychain] { return key }
            return try loadKeyLocked(for: .loginKeychain)
        }
    }

    private func loadKeyLocked(for backend: AgentVaultWrappingKeyBackend) throws -> Data? {
        var query = try baseQuery(for: backend)
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecMissingEntitlement {
            throw AgentVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected helper entitlements with errSecMissingEntitlement (-34018) for '\(bundleIdentifier)'")
        }
        if status == errSecInteractionNotAllowed || status == errSecUserCanceled || status == errSecAuthFailed {
            interactionDeniedBackend = backend
            throw AgentVaultError.keychainLocked
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKeys[backend] = Data(data)
        return data
    }

    public func loadOrCreateKey(for backend: AgentVaultWrappingKeyBackend) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedKeys[backend] { return Data(cached) }
        if interactionDeniedBackend == backend { throw AgentVaultError.keychainLocked }
        if backend == .loginKeychain, signingStatus().isDataProtectionReady {
            throw AgentVaultError.signingPrerequisitesMissing("provisioned helper builds must create Data Protection Keychain wrapping keys rather than login Keychain keys")
        }
        if let existing = try loadKeyLocked(for: backend) { return existing }

        var query = try baseQuery(for: backend)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw AgentVaultError.randomUnavailable
        }
        var created = Data(bytes)
        _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        defer { created.resetBytes(in: 0..<created.count) }

        query[kSecValueData as String] = created
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if backend == .loginKeychain {
            query[kSecAttrLabel as String] = loginKeychainLabel
        }
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            if let existing = try loadKeyLocked(for: backend) { return existing }
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        if status == errSecMissingEntitlement {
            throw AgentVaultError.signingPrerequisitesMissing("Data Protection Keychain rejected helper entitlements with errSecMissingEntitlement (-34018) for '\(bundleIdentifier)'")
        }
        if status == errSecInteractionNotAllowed || status == errSecUserCanceled || status == errSecAuthFailed {
            interactionDeniedBackend = backend
            throw AgentVaultError.keychainLocked
        }
        guard status == errSecSuccess else {
            throw AgentVaultError.wrappingKeyUnavailable(status: status)
        }
        cachedKeys[backend] = Data(created)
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
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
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
    let required: Bool
    var legacyAccount: String?
    public let validator: (@Sendable (Data) throws -> [String: String])?

    public init(service: String, account: String, required: Bool = false, validator: (@Sendable (Data) throws -> [String: String])? = nil) {
        self.service = service
        self.account = account
        self.required = required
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
    public var pausedError: AgentVaultError?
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
        /// Wrapping key backend protecting all entries in this document.
        /// Pre-267 (build 266) vault files omitted this key and were exclusively Data Protection Keychain backed;
        /// existing files on disk with `nil` are therefore treated as `.dataProtectionKeychain` (never downgraded).
        var wrappingKeyBackend: AgentVaultWrappingKeyBackend?
        var migration: MigrationLedger
        var entries: [String: VaultEntry]

        static func empty(domain: String, backend: AgentVaultWrappingKeyBackend? = nil) -> VaultDocument {
            VaultDocument(
                version: EncryptedLocalAgentSecretStore.currentFormatVersion,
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
        migrationPausedReason = nil
        lock.unlock()
        wrappingKeys.resetInteractionCircuitBreaker()
    }

    public var isInteractionDenied: Bool {
        wrappingKeys.isInteractionDenied
    }

    /// Authenticate every installed slot before accepting or exporting a key.
    func verifyAgentKey(_ key: Data) throws {
        try withExclusiveFileLock {
            let doc = try loadDocumentLocked()
            guard key.count == 32,
                  try verifyCompatibilityLocked(doc: doc, fileExists: FileManager.default.fileExists(atPath: url.path)) == .loginKeychain
            else { throw AgentVaultError.authenticationFailed }
            for (slot, entry) in doc.entries {
                try validateService(entry.service)
                guard slot == Self.slotKey(service: entry.service, account: entry.account) else {
                    throw AgentVaultError.authenticationFailed
                }
                _ = try open(entry: entry, expectedService: entry.service, expectedAccount: entry.account, wrappingKey: key)
            }
        }
    }

    public func checkCompatibility() throws {
        try withExclusiveFileLock {
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            let doc = try loadDocumentLocked()
            _ = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
        }
    }

    public func isReadyForVaultOperations() -> Bool {
        (try? checkCompatibility()) != nil
    }

    public func storedBackend() -> AgentVaultWrappingKeyBackend? {
        try? withExclusiveFileLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = try loadDocumentLocked()
            return doc.wrappingKeyBackend ?? .dataProtectionKeychain
        }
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

    private func writingKey(for backend: AgentVaultWrappingKeyBackend, empty: Bool) throws -> Data {
        if empty { return try wrappingKeys.loadOrCreateKey(for: backend) }
        guard let key = try wrappingKeys.loadKey(for: backend) else {
            throw AgentVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
        }
        return key
    }

    public func read(service: String, account: String) throws -> Data? {
        try validateService(service)
        return try withExclusiveFileLock {
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            var doc = try loadDocumentLocked()
            var activeBackend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
            guard fileExists else { return nil }

            let key = Self.slotKey(service: service, account: account)
            guard doc.entries[key] != nil else { return nil }
            var wrappingKey: Data
            if activeBackend == .loginKeychain, wrappingKeys.signingStatus().isDataProtectionReady {
                let (upgraded, dpkKey) = try upgradeFromLoginKeychainToDPKLocked(doc: doc)
                doc = upgraded
                activeBackend = .dataProtectionKeychain
                wrappingKey = dpkKey
            } else {
                guard let loaded = try wrappingKeys.loadKey(for: activeBackend) else {
                    throw AgentVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
                }
                wrappingKey = loaded
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            guard let entry = doc.entries[key] else { return nil }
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
            let fileExists = FileManager.default.fileExists(atPath: url.path)
            var doc = try loadDocumentLocked()
            var activeBackend = try verifyCompatibilityLocked(doc: doc, fileExists: fileExists)
            let key = Self.slotKey(service: service, account: account)
            if !allowOverwrite, doc.entries[key] != nil {
                throw AgentVaultError.entryAlreadyExists(service: service, account: account)
            }
            var wrappingKey: Data
            if fileExists, activeBackend == .loginKeychain, wrappingKeys.signingStatus().isDataProtectionReady {
                let (upgraded, dpkKey) = try upgradeFromLoginKeychainToDPKLocked(doc: doc)
                doc = upgraded
                activeBackend = .dataProtectionKeychain
                wrappingKey = dpkKey
            } else {
                wrappingKey = try writingKey(for: activeBackend, empty: doc.entries.isEmpty)
            }
            defer { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
            let entry = try seal(plaintext: plaintext, service: service, account: account, metadata: metadata, wrappingKey: wrappingKey)
            doc.wrappingKeyBackend = activeBackend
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

    /// Safe, resumable, verified migration for explicit legacy agent-host slots.
    /// Refuses silent downgrade from Data Protection Keychain; safely upgrades login-Keychain vaults when provisioned;
    /// never touches legacy Keychain unless wrapping-key prerequisites succeed first; never deletes legacy items;
    /// trips a per-process circuit breaker on interaction denial to avoid prompt loops.
    @discardableResult
    public func migrateLegacySlots(
        _ slots: [AgentLegacyMigrationSlot],
        from reader: AgentLegacySecretReader = MacLegacyAgentKeychainReader()
    ) -> AgentLegacyMigrationReport {
        // A previous "not found" is not final when SQLite still refers to the secret.
        // Never resurrect an explicitly cleared slot.
        func terminal(_ doc: VaultDocument, _ slot: AgentLegacyMigrationSlot, _ key: String) -> Bool {
            guard let record = doc.migration.slots[key] else { return false }
            return record.disposition != .absent || !slot.required || doc.entries[key] != nil
        }
        var report = AgentLegacyMigrationReport()
        lock.lock()
        if let paused = migrationPausedReason {
            lock.unlock()
            report.pausedReason = paused
            return report
        }
        lock.unlock()

        var activeBackend: AgentVaultWrappingKeyBackend
        var wrappingKey: Data? = nil
        do {
            enum InitOutcome {
                case alreadyComplete
                case ready(AgentVaultWrappingKeyBackend, Data?)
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
                    guard Self.allowedServices.contains(slot.service) else { return false }
                    let key = Self.slotKey(service: slot.service, account: slot.account)
                    return terminal(doc, slot, key)
                }
                if allAlreadyTerminal {
                    if var k = preloadedKey { k.resetBytes(in: 0..<k.count) }
                    return .alreadyComplete
                }
                return .ready(backend, try preloadedKey ?? writingKey(for: backend, empty: doc.entries.isEmpty))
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
        } catch {
            let reason = error.localizedDescription
            lock.lock()
            migrationPausedReason = reason
            lock.unlock()
            report.pausedReason = reason
            report.pausedError = error as? AgentVaultError
            return report
        }
        guard var unwrappedKey = wrappingKey else { return report }
        defer { unwrappedKey.resetBytes(in: 0..<unwrappedKey.count) }
        let keyMaterial = unwrappedKey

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
                        if terminal(doc, slot, key) {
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

            switch reader.readLegacySecret(service: slot.service, account: slot.legacyAccount ?? slot.account) {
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
                let reason = "Legacy agent Keychain read canceled or denied (OSStatus \(status)); paused to avoid prompt loops."
                lock.lock()
                migrationPausedReason = reason
                lock.unlock()
                report.pausedReason = reason
                report.pausedError = .keychainLocked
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
                            throw AgentVaultError.ioFailed("migrated agent entry missing on read-back")
                        }
                        var verified = try open(entry: persisted, expectedService: slot.service, expectedAccount: slot.account, wrappingKey: keyMaterial)
                        defer { verified.resetBytes(in: 0..<verified.count) }
                        guard verified == legacyBytes else {
                            var rollback = reloaded
                            rollback.entries.removeValue(forKey: key)
                            try? saveDocumentLocked(rollback)
                            throw AgentVaultError.authenticationFailed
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
            do {
                try checkCompatibility()
                if storedBackend() == .loginKeychain, signingStatus().isDataProtectionReady {
                    return migrateLegacySlots([], from: reader)
                }
                report.completed = true
            } catch {
                report.pausedReason = error.localizedDescription
                report.pausedError = error as? AgentVaultError
            }
            return report
        }

        do {
            return try migrateInstalled(targets, reader: reader)
        } catch {
            var report = AgentLegacyMigrationReport()
            report.pausedReason = "Cannot verify the saved agent identity and bindings. Existing data preserved."
            report.pausedError = error as? AgentVaultError
            return report
        }
    }

    private func migrateInstalled(_ targets: [(agentKey: String, dbRoot: URL)],
                                  reader: AgentLegacySecretReader) throws -> AgentLegacyMigrationReport {
        var slots: [AgentLegacyMigrationSlot] = []
        var recoveries: [() throws -> Void] = []
        let service = KeychainLocalAgentSecretStore.identityService
        for target in targets {
            let dbPath = target.dbRoot.appendingPathComponent("local-agent.sqlite").path
            let db = FileManager.default.fileExists(atPath: dbPath) ? try LocalAgentDatabase(path: dbPath) : nil
            let saved = try db?.getSetting("agent_npub")
            let hasReceiptBlob = try db?.getSetting("account-settings-v1") != nil
            let bindings = Set(try db?.listBindings().map(\.agentNpub) ?? [])
            let expected = bindings.first ?? saved
            let expectedPubHex = expected.flatMap { NostrKeys.publicKeyHex(npub: $0) }
            guard bindings.count <= 1, expected == nil || expectedPubHex != nil else {
                throw LocalAgentError.message("Cannot verify saved agent identity.")
            }
            let original = "agent-" + target.agentKey
            var identityAccount = try db.map { try LocalAgentHostEngine.identitySlot(db: $0, agentKey: target.agentKey) } ?? original
            var recoveryDB: LocalAgentDatabase?
            if let db, let saved, let expected, saved != expected, let hex = expectedPubHex {
                let direct = try withExclusiveFileLock {
                    try loadDocumentLocked().migration.slots[Self.slotKey(service: service, account: original)]?.disposition == .writtenDirect
                }
                guard hasReceiptBlob, direct, identityAccount == original else {
                    throw LocalAgentError.message("Agent bindings disagree with the saved identity.")
                }
                _ = try LocalAgentIdentity.loadOrCreate(existingNpub: saved, secretStore: self, account: original)
                let recovered = original + "-recovered-" + expected
                identityAccount = recovered
                recoveryDB = db
                recoveries.append {
                    _ = try LocalAgentIdentity.loadOrCreate(existingNpub: expected, secretStore: self, account: recovered)
                    guard var key = try self.read(service: LocalAgentHostEngine.receiptService, account: hex) else {
                        throw LocalAgentError.message("Original settings key unavailable.")
                    }
                    defer { key.resetBytes(in: 0..<key.count) }
                    try LocalAgentHostEngine.selectRecovery(db: db, npub: expected, previous: saved, receiptKey: key)
                }
            }
            let providerAccount = target.agentKey == "primary" ? "openrouter" : "openrouter-\(target.agentKey)"

            var identitySlot = AgentLegacyMigrationSlot(
                service: service, account: identityAccount, required: expected != nil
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
            }
            if recoveryDB != nil { identitySlot.legacyAccount = original }
            slots.append(identitySlot)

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
                    account: expectedPubHex, required: true
                ) { [recoveryDB] data in
                    if let recoveryDB, let expected {
                        try LocalAgentHostEngine.verifyRecovery(db: recoveryDB, npub: expected, receiptKey: data)
                    }
                    guard data.count == 32 else {
                        throw AgentVaultError.corruptedVault("legacy agent settings key length \(data.count) != 32")
                    }
                    return [:]
                })
            }
        }
        let report = migrateLegacySlots(slots, from: reader)
        if report.completed {
            for recover in recoveries { try recover() }
        }
        return report
    }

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
                var compat = "ok"
                do {
                    _ = try verifyCompatibilityLocked(doc: VaultDocument.empty(domain: domain), fileExists: false)
                } catch {
                    compat = "blocked(\(error.localizedDescription))"
                }
                return "file=absent entries=0 migration=pending compatibility=\(compat)"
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

    // MARK: - Persistence, Compatibility & Locking

    private func verifyCompatibilityLocked(doc: VaultDocument, fileExists: Bool) throws -> AgentVaultWrappingKeyBackend {
        let status = wrappingKeys.signingStatus()
        guard let preferred = status.preferredBackend else {
            if case .unavailable(let reason) = status {
                throw AgentVaultError.signingPrerequisitesMissing(reason)
            }
            throw AgentVaultError.signingPrerequisitesMissing("helper signing status unavailable")
        }
        guard fileExists else {
            return preferred
        }
        let existingBackend = doc.wrappingKeyBackend ?? .dataProtectionKeychain
        if existingBackend == .dataProtectionKeychain && preferred != .dataProtectionKeychain {
            let detail: String = if case .loginKeychainOnly(_, let reason) = status {
                reason
            } else {
                "Data Protection Keychain entitlements are not present in this helper build"
            }
            throw AgentVaultError.downgradeRefused(detail)
        }
        return existingBackend
    }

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
            throw AgentVaultError.ioFailed(error.localizedDescription)
        }

        guard var loginKey = try wrappingKeys.loadKey(for: .loginKeychain) else {
            throw AgentVaultError.wrappingKeyUnavailable(status: errSecItemNotFound)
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
                throw AgentVaultError.authenticationFailed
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
                throw AgentVaultError.authenticationFailed
            }
            for (slotKey, expectedPlaintext) in plaintexts {
                guard let persisted = reloaded.entries[slotKey] else {
                    throw AgentVaultError.authenticationFailed
                }
                var verified = try open(
                    entry: persisted,
                    expectedService: persisted.service,
                    expectedAccount: persisted.account,
                    wrappingKey: dpkKey
                )
                defer { verified.resetBytes(in: 0..<verified.count) }
                guard verified == expectedPlaintext else {
                    throw AgentVaultError.authenticationFailed
                }
            }
            return (reloaded, dpkKey)
        } catch {
            try? writeFileAtomicallyLocked(originalBytes)
            throw error
        }
    }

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
