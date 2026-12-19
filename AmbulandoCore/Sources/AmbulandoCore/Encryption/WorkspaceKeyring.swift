import Foundation
import Security

/// Durable storage for workspace epoch keys. Entries are bound to server origin, signer and workspace so keys never
/// cross scopes. Historical epoch keys are retained so older records stay readable after a rotation.
public protocol WorkspaceKeyStorage: Sendable {
    func read(account: String) throws -> Data?
    func write(_ data: Data, account: String) throws
    func delete(account: String) throws
}

#if !os(macOS)
/// Device-only Keychain items, never synchronized, never readable while the device is locked.
public struct KeychainWorkspaceKeyStorage: WorkspaceKeyStorage {
    let service: String
    public init(service: String = "studio.otherstuff.ambulando.workspace-keys") { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }

    public func read(account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw IdentityError.keychainUnavailable }
        return data
    }

    public func write(_ data: Data, account: String) throws {
        let q = query(account)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw IdentityError.keychainUnavailable }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw IdentityError.keychainUnavailable }
    }

    public func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychainUnavailable }
    }
}

#endif

struct LegacyWorkspaceKeyDenied: LocalizedError {
    var errorDescription: String? {
        "Legacy key access denied. Reconnect with the same identity to receive verified workspace keys."
    }
}

/// Uses the app's existing vault. Legacy service/account pairs remain unchanged.
public struct WorkspaceVaultStorage: WorkspaceKeyStorage {
    static let keys = "studio.otherstuff.ambulando.workspace-keys"
    static let flags = "studio.otherstuff.ambulando.workspace-sync-flags"
    let service: String
    let vault: EncryptedLocalVault
    let reader: LegacyKeychainSecretReader

    static func validate(_ data: Data, service: String, account: String) throws {
        if service == flags {
            guard data == Data("1".utf8) else { throw SyncEncryptionError.invalidKey }
        } else if account.hasSuffix("|current") {
            guard let epoch = Int(String(decoding: data, as: UTF8.self)), epoch > 0 else {
                throw SyncEncryptionError.invalidKey
            }
        } else if data.count != 32 { throw SyncEncryptionError.invalidKey }
    }

    public func read(account: String) throws -> Data? {
        try vault.read(service: service, account: account, importing: reader)
    }

    public func write(_ data: Data, account: String) throws {
        try Self.validate(data, service: service, account: account)
        try vault.write(service: service, account: account, plaintext: data,
                        allowOverwrite: service == Self.flags || account.hasSuffix("|current"))
    }

    public func delete(account: String) throws {
        try vault.delete(service: service, account: account)
    }

    #if os(macOS)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bound: EncryptedLocalVault?
    nonisolated(unsafe) private static var usingFixtures = false

    public static func bind(_ vault: EncryptedLocalVault?) throws {
        try lock.withLock {
            if let bound, bound.url != vault?.url { throw LocalVaultError.authenticationFailed }
            usingFixtures = vault == nil
            bound = vault
        }
    }

    struct Default: WorkspaceKeyStorage {
        let service: String
        private let fixture = MemoryWorkspaceKeyStorage()
        private func storage() throws -> WorkspaceKeyStorage {
            let (vault, isFixture) = lock.withLock { (bound, usingFixtures) }
            if isFixture { return fixture }
            if let vault {
                return WorkspaceVaultStorage(service: service, vault: vault, reader: MacLegacyLoginKeychainReader())
            }
            #if DEBUG
            if NSClassFromString("XCTestCase") != nil {
                return fixture
            }
            #endif
            throw LocalVaultError.keychainLocked
        }
        func read(account: String) throws -> Data? { try storage().read(account: account) }
        func write(_ data: Data, account: String) throws { try storage().write(data, account: account) }
        func delete(account: String) throws { try storage().delete(account: account) }
    }
    #endif
}

#if os(macOS)
typealias DefaultWorkspaceStorage = WorkspaceVaultStorage.Default
#else
typealias DefaultWorkspaceStorage = KeychainWorkspaceKeyStorage
#endif

/// In-memory storage for isolated tests.
public final class MemoryWorkspaceKeyStorage: WorkspaceKeyStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func read(account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return items[account] }
    public func write(_ data: Data, account: String) throws { lock.lock(); items[account] = data; lock.unlock() }
    public func delete(account: String) throws { lock.lock(); items[account] = nil; lock.unlock() }
    public var accounts: [String] { lock.lock(); defer { lock.unlock() }; return Array(items.keys) }
}

/// Which workspace a key belongs to: server, signer and workspace.
public struct WorkspaceKeyScope: Sendable, Hashable {
    public let origin: String
    public let signerNpub: String
    public let workspaceId: String
    public init(origin: String, signerNpub: String, workspaceId: String) {
        self.origin = origin.lowercased(); self.signerNpub = signerNpub; self.workspaceId = workspaceId.lowercased()
    }
    var prefix: String { "\(origin)|\(signerNpub)|\(workspaceId)" }
}

/// Epoch keys for every workspace of this device. Writes use the workspace's current epoch only; reads use the epoch an
/// envelope names. A missing key throws `keyMissing`, which callers treat as "wait": pending work stays queued and no
/// cleartext is produced.
public actor WorkspaceKeyring {
    private let storage: WorkspaceKeyStorage

    public init(storage: WorkspaceKeyStorage) { self.storage = storage }

    private func account(_ scope: WorkspaceKeyScope, epoch: Int) -> String { "\(scope.prefix)|epoch|\(epoch)" }
    private func currentAccount(_ scope: WorkspaceKeyScope) -> String { "\(scope.prefix)|current" }

    /// Stores the key for an epoch. A different key for an epoch that already has one is refused, so a replayed or
    /// forged delivery can neither replace a key nor rewrite history.
    public func install(key: Data, epoch: Int, scope: WorkspaceKeyScope) throws {
        guard key.count == 32, epoch >= 1 else { throw SyncEncryptionError.invalidKey }
        if let existing = try storage.read(account: account(scope, epoch: epoch)) {
            guard existing == key else { throw SyncEncryptionError.invalidKey }
        } else {
            try storage.write(key, account: account(scope, epoch: epoch))
        }
    }

    /// Only called after authenticating the server envelope for this scope and epoch.
    func installVerifiedDelivery(key: Data, epoch: Int, scope: WorkspaceKeyScope) throws {
        do { try install(key: key, epoch: epoch, scope: scope) }
        catch is LegacyWorkspaceKeyDenied {
            // Vault writes for epoch keys are insert-only. Leave the inaccessible item intact.
            try storage.write(key, account: account(scope, epoch: epoch))
        }
    }

    func recoverCurrent(epoch: Int, scope: WorkspaceKeyScope) throws {
        do { _ = try noteCurrent(epoch: epoch, scope: scope) }
        catch is LegacyWorkspaceKeyDenied {
            try storage.write(Data(String(epoch).utf8), account: currentAccount(scope))
        }
    }

    /// Removes a key that was staged for an epoch the server did not accept (a refused rotation). Never used for a
    /// published epoch: those are history.
    public func discard(epoch: Int, scope: WorkspaceKeyScope) throws {
        guard try currentEpoch(scope: scope).map({ epoch > $0 }) ?? true else { throw SyncEncryptionError.invalidKey }
        try storage.delete(account: account(scope, epoch: epoch))
    }

    public func key(epoch: Int, scope: WorkspaceKeyScope) throws -> Data {
        guard let key = try storage.read(account: account(scope, epoch: epoch)), key.count == 32 else { throw SyncEncryptionError.keyMissing(epoch: epoch) }
        return key
    }

    /// The server-reported current epoch (monotonic: a lower value is ignored so a stale response cannot roll it back).
    @discardableResult public func noteCurrent(epoch: Int, scope: WorkspaceKeyScope) throws -> Int {
        let known = try currentEpoch(scope: scope) ?? 0
        guard epoch > known else { return known }
        try storage.write(Data(String(epoch).utf8), account: currentAccount(scope))
        return epoch
    }

    public func currentEpoch(scope: WorkspaceKeyScope) throws -> Int? {
        try storage.read(account: currentAccount(scope)).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int.init)
    }

    public func hasKey(epoch: Int, scope: WorkspaceKeyScope) -> Bool { ((try? storage.read(account: account(scope, epoch: epoch))) ?? nil) != nil }

    /// Seals at the workspace's current epoch. No key for it means wait (`keyMissing`), never plaintext.
    public func seal(_ plaintext: Data, type: String, context: String, scope: WorkspaceKeyScope) throws -> SyncEnvelope {
        guard let epoch = try currentEpoch(scope: scope) else { throw SyncEncryptionError.keyMissing(epoch: 0) }
        let key = try key(epoch: epoch, scope: scope)
        return try SyncCipher.seal(plaintext, key: key, context: SyncEncryptionContext(workspaceId: scope.workspaceId, epoch: epoch, type: type, context: context))
    }

    public func open(_ envelope: SyncEnvelope, type: String, context: String, scope: WorkspaceKeyScope) throws -> Data {
        let key = try key(epoch: envelope.epoch, scope: scope)
        return try SyncCipher.open(envelope, key: key, context: SyncEncryptionContext(workspaceId: scope.workspaceId, epoch: envelope.epoch, type: type, context: context))
    }

    public func sealBlob(_ bytes: Data, objectId: String, scope: WorkspaceKeyScope) throws -> Data {
        guard let epoch = try currentEpoch(scope: scope) else { throw SyncEncryptionError.keyMissing(epoch: 0) }
        return try SyncCipher.sealBlob(bytes, key: try key(epoch: epoch, scope: scope), workspaceId: scope.workspaceId, epoch: epoch, objectId: objectId)
    }

    public func openBlob(_ blob: Data, objectId: String, scope: WorkspaceKeyScope) throws -> Data {
        let epoch = try SyncCipher.blobEpoch(blob)
        return try SyncCipher.openBlob(blob, key: try key(epoch: epoch, scope: scope), workspaceId: scope.workspaceId, objectId: objectId)
    }

    /// Writes must use the current epoch; a queued envelope from an older epoch is rejected and must be re-sealed.
    public func requireCurrent(epoch: Int, scope: WorkspaceKeyScope) throws {
        guard let current = try currentEpoch(scope: scope) else { throw SyncEncryptionError.keyMissing(epoch: 0) }
        guard epoch == current else { throw SyncEncryptionError.staleEpoch(envelope: epoch, current: current) }
    }

    /// Forgets every key of one scope (workspace removed or account signed out).
    public func forget(scope: WorkspaceKeyScope, epochs: [Int]) throws {
        for epoch in epochs { try storage.delete(account: account(scope, epoch: epoch)) }
        try storage.delete(account: currentAccount(scope))
    }
}
