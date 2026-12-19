// Adapted from the NoteToSelf / In Dialogue native identity vault (sol/native).
import CommonCrypto
import CryptoKit
import Foundation
import P256K
import Security

public enum IdentityError: LocalizedError, Equatable, Sendable {
    case invalidNsec, invalidPIN, exists, missing, locked, keychainUnavailable, invalidVault, signerMismatch, accountMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidNsec: "Enter a valid Bech32 nsec with a 32-byte Nostr secret key."
        case .invalidPIN: "PIN must contain 4 to 12 digits."
        case .exists: "An identity already exists. Remove it explicitly before importing another."
        case .missing: "No identity has been imported into this app."
        case .locked: "Unlock your identity to sign."
        case .keychainUnavailable: "The Ambulando Keychain secret is unavailable. Your identity has been kept."
        case .invalidVault: "Incorrect PIN or damaged identity vault. Your identity has been kept."
        case .signerMismatch: "The unlocked identity is not the one this connection was made with."
        case .accountMismatch: "This key is not the identity this iPhone's Tower connection belongs to. Nothing was replaced; import that identity's key instead."
        }
    }
}

/// Holds the per-install secret that, combined with the PIN, derives the vault key.
public protocol VaultSecretStore: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

/// Device-only, non-synchronizable Keychain item owned by this app's bundle.
/// It never queries other services or access groups.
public struct KeychainVaultSecretStore: VaultSecretStore {
    let service: String
    public init(service: String = ProductionStorage.vaultSecretService) { self.service = service }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "device-secret",
         kSecAttrSynchronizable as String: false]
    }

    public func read() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = AppKeychain.perform { SecItemCopyMatching(q as CFDictionary, &result) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else { throw IdentityError.keychainUnavailable }
        return data
    }

    public func write(_ data: Data) throws {
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard AppKeychain.perform({ SecItemAdd(q as CFDictionary, nil) }) == errSecSuccess else { throw IdentityError.keychainUnavailable }
    }
}

/// PIN + per-install secret → PBKDF2-HMAC-SHA256 (210k) → AES-GCM sealed scalar.
/// Only the sealed envelope is written to disk; the scalar lives in memory while unlocked.
public final class IdentityVault {
    struct Envelope: Codable {
        var version = 1
        var iterations = 210_000
        let salt: Data
        let sealed: Data
        let publicKeyHex: String
    }

    public let url: URL
    private let secrets: VaultSecretStore
    private var clear: Data?
    public private(set) var publicKeyHex: String?
    /// Why an existing vault could not be read at the last attempt (nil when it was read).
    public private(set) var readProblem: VaultReadProblem?

    /// Public key only (no secret), kept beside the vault with protection that opens after the first unlock since boot,
    /// so a background launch on a locked iPhone still knows which identity the vault holds. It never unlocks anything;
    /// it lets the user-enabled background read credential be matched to this identity while the vault is sealed.
    var publicKeyHintURL: URL { url.deletingLastPathComponent().appendingPathComponent("vault.pub") }

    /// The vault's public key, or (while the vault cannot be read) the stored hint.
    public var knownPublicKeyHex: String? {
        if let publicKeyHex { return publicKeyHex }
        guard let text = try? String(contentsOf: publicKeyHintURL, encoding: .utf8) else { return nil }
        let hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return hex.count == 64 && Data(hex: hex) != nil ? hex : nil
    }

    public var isUnlocked: Bool { clear != nil }
    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    public init(url: URL, secrets: VaultSecretStore) {
        self.url = url
        self.secrets = secrets
        reload()
    }

    /// Reads the public key from the sealed envelope if it is not known yet. The envelope is written with complete file
    /// protection, so while the iPhone is locked (a background launch, or an install that launched the app on a locked
    /// phone) it exists but cannot be read. That is `unreadable`, never a missing identity; reading again once the
    /// iPhone is unlocked recovers it. Nothing here writes, moves or deletes the vault.
    public func reload() {
        guard publicKeyHex == nil, exists else { return }
        guard let bytes = try? Data(contentsOf: url) else { readProblem = .unreadable; return }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes), envelope.publicKeyHex.count == 64 else {
            readProblem = .damaged; return
        }
        publicKeyHex = envelope.publicKeyHex
        readProblem = nil
        writePublicKeyHint(envelope.publicKeyHex)
    }

    /// Writes the hint when missing or different (also brings installs from earlier builds up to date once readable).
    private func writePublicKeyHint(_ hex: String) {
        guard knownHint != hex else { return }
        #if os(iOS)
        try? Data(hex.utf8).write(to: publicKeyHintURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? Data(hex.utf8).write(to: publicKeyHintURL, options: [.atomic])
        #endif
    }

    private var knownHint: String? { (try? String(contentsOf: publicKeyHintURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A vault file exists but its public key could not be read (protected data unavailable, or damaged).
    public var unreadable: Bool { exists && publicKeyHex == nil }

    static func validPIN(_ pin: String) -> Bool { pin.range(of: "^[0-9]{4,12}$", options: .regularExpression) != nil }

    private func random(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw IdentityError.keychainUnavailable }
        return Data(bytes)
    }

    private func key(pin: String, secret: Data, salt: Data) throws -> SymmetricKey {
        guard Self.validPIN(pin) else { throw IdentityError.invalidPIN }
        let password = Array((pin + ":" + secret.base64EncodedString()).utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { p in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress!.assumingMemoryBound(to: Int8.self), password.count,
                                     s.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 210_000, &derived, 32)
            }
        }
        guard status == kCCSuccess else { throw IdentityError.keychainUnavailable }
        defer { for i in derived.indices { derived[i] = 0 } }
        return SymmetricKey(data: derived)
    }

    public func create(nsec: String, pin: String) throws {
        guard !exists else { throw IdentityError.exists }
        guard Self.validPIN(pin) else { throw IdentityError.invalidPIN }
        guard var scalar = NostrKeys.secretKey(nsec: nsec) else { throw IdentityError.invalidNsec }
        defer { scalar.resetBytes(in: 0..<scalar.count) }
        let pubkey = try Data(P256K.Schnorr.PrivateKey(dataRepresentation: scalar).xonly.bytes).hex
        let secret: Data
        if let existing = try secrets.read() { secret = existing } else {
            let created = try random(32)
            try secrets.write(created)
            secret = created
        }
        let salt = try random(16)
        guard let combined = try AES.GCM.seal(scalar, using: key(pin: pin, secret: secret, salt: salt)).combined else { throw IdentityError.invalidVault }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
        guard !exists else { throw IdentityError.exists }
        let envelope = Envelope(salt: salt, sealed: combined, publicKeyHex: pubkey)
        #if os(iOS)
        try JSONEncoder().encode(envelope).write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try JSONEncoder().encode(envelope).write(to: url, options: [.atomic])
        #endif
        clear = scalar
        publicKeyHex = pubkey
        readProblem = nil
        writePublicKeyHint(pubkey)
    }

    public func unlock(pin: String) throws {
        lock()
        guard exists else { throw IdentityError.missing }
        guard Self.validPIN(pin) else { throw IdentityError.invalidPIN }
        guard let secret = try secrets.read() else { throw IdentityError.keychainUnavailable }
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: url))
            guard envelope.version == 1, envelope.iterations == 210_000, envelope.salt.count == 16 else { throw IdentityError.invalidVault }
            let opened = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.sealed), using: key(pin: pin, secret: secret, salt: envelope.salt))
            guard opened.count == 32,
                  try Data(P256K.Schnorr.PrivateKey(dataRepresentation: opened).xonly.bytes).hex == envelope.publicKeyHex else { throw IdentityError.invalidVault }
            clear = opened
            publicKeyHex = envelope.publicKeyHex
        } catch { throw IdentityError.invalidVault }
    }

    public func lock() {
        if clear != nil { clear!.resetBytes(in: 0..<clear!.count) }
        clear = nil
    }

    /// Unlocks from a stored session key, only if it is this vault's key.
    func unlock(secretKey: Data) throws {
        guard exists, let expected = publicKeyHex, secretKey.count == 32,
              try Data(P256K.Schnorr.PrivateKey(dataRepresentation: secretKey).xonly.bytes).hex == expected else { throw IdentityError.invalidVault }
        lock()
        clear = Data(secretKey)
    }

    /// Removes only this app's sealed identity. The per-install secret is retained.
    public func remove() throws {
        lock()
        if exists { try FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: publicKeyHintURL)
        publicKeyHex = nil
        readProblem = nil
    }

    /// A copy of the unlocked key for the user-enabled background credential only.
    func secretCopy() throws -> Data {
        guard let clear else { throw IdentityError.locked }
        return Data(clear)
    }

    public func sign(_ template: NostrEventTemplate) throws -> NostrEvent {
        guard let clear else { throw IdentityError.locked }
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: clear)
        let pubkey = Data(key.xonly.bytes).hex
        let id = NostrSerialization.eventId(pubkey: pubkey, template: template)
        var digest = Array(Data(hex: id)!)
        var auxiliary = Array(try random(32))
        defer { for i in auxiliary.indices { auxiliary[i] = 0 } }
        let signature = try key.signature(message: &digest, auxiliaryRand: &auxiliary)
        return NostrEvent(id: id, pubkey: pubkey, created_at: template.createdAt, kind: template.kind,
                          tags: template.tags, content: template.content, sig: Data(signature.dataRepresentation).hex)
    }
}

public enum VaultReadProblem: Sendable, Equatable {
    /// The file exists but iOS has not made it readable (complete file protection while the iPhone is locked).
    case unreadable
    /// The file was read but is not a vault this app can open. It is kept as it is; nothing replaces it.
    case damaged
}

/// Signs and verifies events. Implementations must keep secret material inside.
public protocol EventSigner: Sendable {
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent
    func publicKeyHex() async throws -> String
}

public enum IdentityState: Sendable, Equatable {
    case none
    /// An identity vault is on this device but cannot be read right now (the iPhone is locked, or the file is damaged).
    /// It is never treated as `.none`: no import is offered, nothing is replaced, and it is read again when possible.
    case unavailable
    case locked(npub: String)
    case unlocked(npub: String)

    public var npub: String? {
        switch self {
        case .none, .unavailable: nil
        case .locked(let npub), .unlocked(let npub): npub
        }
    }
}

/// Actor isolating the vault: PBKDF2 and Schnorr signing never run on the main actor.
///
/// Two signing capabilities exist. The unlocked vault signs anything the app asks for. The optional background
/// credential (see `BackgroundReadCredential`) is used only when the vault is locked, and only for NIP-98 GETs its
/// policy allows; `state` still reports `.locked`, so the UI never treats it as an unlock.
public actor IdentityService: EventSigner {
    private let vault: IdentityVault
    private let backgroundStore: BackgroundCredentialStore?
    private var reader: BackgroundReader?
    /// Trusted-device session: the unlocked key kept in a device-only Keychain item readable only while the iPhone
    /// itself is unlocked, so the app stays unlocked across relaunch until Lock now / remove / disconnect.
    private let sessionStore: SessionKeyStore?
    private let sessionRevocationURL: URL
    /// Public record of how this identity came to be and which backups the user confirmed (never a secret).
    private let backupStore: IdentityBackupStore
    private var pending: PendingIdentity?
    /// Durable revocation marker, written before the Keychain item is deleted. While it exists the credential is never
    /// loaded or used, even if deleting the Keychain item failed (revocation fails closed).
    private let revocationURL: URL
    /// The last revocation could not delete the Keychain item; the marker still blocks it and deletion is retried.
    public private(set) var revocationIncomplete = false

    public init(vaultURL: URL, secrets: VaultSecretStore = KeychainVaultSecretStore(), background: BackgroundCredentialStore? = nil,
                session: SessionKeyStore? = nil) {
        vault = IdentityVault(url: vaultURL, secrets: secrets)
        backgroundStore = background
        sessionStore = session
        revocationURL = vaultURL.deletingLastPathComponent().appendingPathComponent("background-read.revoked")
        sessionRevocationURL = vaultURL.deletingLastPathComponent().appendingPathComponent("session.revoked")
        backupStore = IdentityBackupStore(url: vaultURL.deletingLastPathComponent().appendingPathComponent("identity-backup.json"))
    }

    private var sessionRevoked: Bool { FileManager.default.fileExists(atPath: sessionRevocationURL.path) }

    /// Writes the session revocation marker first, then deletes the Keychain item (fails closed like the background
    /// credential). Throws only if neither could be done.
    private func revokeSession() throws {
        guard let sessionStore else { return }
        var markerWritten = sessionRevoked
        if !markerWritten {
            try? FileManager.default.createDirectory(at: sessionRevocationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            markerWritten = (try? Data("revoked".utf8).write(to: sessionRevocationURL, options: [.atomic])) != nil
        }
        do { try sessionStore.delete() } catch {
            revocationIncomplete = true
            if !markerWritten { throw IdentityError.keychainUnavailable }
        }
    }

    /// Keeps the unlocked key for the trusted-device session (after a PIN unlock or import).
    private func storeSession() {
        guard let sessionStore, let hex = vault.publicKeyHex, let key = try? vault.secretCopy() else { return }
        guard (try? sessionStore.write(SessionKey(publicKeyHex: hex, secretKey: key))) != nil else { return }
        try? FileManager.default.removeItem(at: sessionRevocationURL)
    }

    /// Resumes the trusted-device session at launch: unlocked without the PIN only if a session key exists for this
    /// identity and was not revoked by Lock now, remove or disconnect. Returns whether the identity is now unlocked.
    @discardableResult public func resumeSession() -> Bool {
        if vault.isUnlocked { return true }
        vault.reload()
        guard let sessionStore else { return false }
        if sessionRevoked {
            if revocationIncomplete || sessionStore.hasStoredSession() { try? sessionStore.delete() }   // finish an earlier failed delete
            return false
        }
        guard sessionStore.hasStoredSession(),
              let stored = try? sessionStore.read(), stored.publicKeyHex == vault.publicKeyHex,
              (try? vault.unlock(secretKey: stored.secretKey)) != nil else {
            return false
        }
        return true
    }

    /// Ends the trusted-device session without locking the identity in memory (disconnect).
    public func endSession() throws { try revokeSession() }

    private var revoked: Bool { FileManager.default.fileExists(atPath: revocationURL.path) }

    /// Revokes the background credential: memory first, then the durable marker, then the Keychain item. Throws only
    /// if the marker could not be written either (nothing then guarantees revocation, so the caller must report it).
    private func revokeBackgroundRead() throws {
        reader = nil
        guard let backgroundStore else { return }
        var markerWritten = revoked
        if !markerWritten {
            try? FileManager.default.createDirectory(at: revocationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            markerWritten = (try? Data("revoked".utf8).write(to: revocationURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
            #else
            markerWritten = (try? Data("revoked".utf8).write(to: revocationURL, options: [.atomic])) != nil
            #endif
        }
        do {
            try backgroundStore.delete()
            revocationIncomplete = false
        } catch {
            revocationIncomplete = true
            if !markerWritten { throw IdentityError.keychainUnavailable }
        }
    }

    public var state: IdentityState {
        guard vault.exists else { return .none }
        vault.reload()
        guard let hex = vault.publicKeyHex, let npub = NostrKeys.npub(publicKeyHex: hex) else { return .unavailable }
        return vault.isUnlocked ? .unlocked(npub: npub) : .locked(npub: npub)
    }

    /// True while reads can be signed without the PIN (background credential loaded, matching, not revoked).
    public var canReadWhileLocked: Bool { reader != nil && !revoked }

    /// Whether a usable background credential is stored for this identity (it may not be loaded yet).
    public var backgroundReadEnabled: Bool {
        guard !revoked, let storedPublicKey = backgroundStore?.storedPublicKeyHex() else { return false }
        return storedPublicKey == vault.knownPublicKeyHex
    }

    /// Why the existing vault could not be read (nil when readable or absent).
    public var vaultProblem: VaultReadProblem? { vault.exists && vault.publicKeyHex == nil ? (vault.readProblem ?? .unreadable) : nil }

    /// Reads the vault and the trusted-device session again (scene became active, protected data became available).
    /// A launch while the iPhone was locked could read neither; this recovers both without the PIN when allowed.
    @discardableResult public func refreshAvailability() -> IdentityState {
        vault.reload()
        if vault.publicKeyHex != nil { resumeSession() }
        return state
    }

    /// Imports an identity. Refused while any vault file exists (readable or not), and, when the app already has a
    /// Tower connection, unless the key is that connection's identity: an import never replaces an account.
    @discardableResult public func importIdentity(nsec: String, pin: String, requiredNpub: String? = nil) throws -> IdentityState {
        if vault.exists { throw IdentityError.exists }
        if let requiredNpub {
            guard var scalar = NostrKeys.secretKey(nsec: nsec) else { throw IdentityError.invalidNsec }
            defer { scalar.resetBytes(in: 0..<scalar.count) }
            let hex = try Data(P256K.Schnorr.PrivateKey(dataRepresentation: scalar).xonly.bytes).hex
            guard NostrKeys.npub(publicKeyHex: hex) == requiredNpub else { throw IdentityError.accountMismatch }
        }
        try vault.create(nsec: nsec, pin: pin)
        storeSession()
        return state
    }

    @discardableResult public func unlock(pin: String) throws -> IdentityState {
        try vault.unlock(pin: pin)
        storeSession()
        return state
    }

    /// Manual lock. Also revokes the background credential: nothing is signed until the PIN is entered again. The
    /// vault is always locked; a revocation that could not be recorded at all is reported by `revocationIncomplete`.
    @discardableResult public func lock() -> IdentityState {
        vault.lock()
        do { try revokeSession() } catch { revocationIncomplete = true }
        do { try revokeBackgroundRead() } catch { revocationIncomplete = true }
        return state
    }

    @discardableResult public func remove() throws -> IdentityState {
        try revokeSession()
        try revokeBackgroundRead()
        try vault.remove()
        try? backupStore.remove()
        return state
    }

    // MARK: New identity and encrypted backup (NIP-49)

    /// A generated key waiting for its backup. It lives only in this actor's memory until `commitNewIdentity` stores it in the vault;
    /// the plaintext key is never returned, logged, written to a draft or sent anywhere.
    private struct PendingIdentity {
        var secret: Data
        var npub: String
        var backup: String?
        var exported = false
        var acknowledged = false
    }

    public struct NewIdentityPreview: Equatable, Sendable { public let npub: String }

    /// Starts (or restarts) creation of a new identity. Refused while any vault exists; never replaces one.
    public func beginNewIdentity() throws -> NewIdentityPreview {
        if vault.exists { throw IdentityError.exists }
        discardNewIdentity()
        let secret = try NewIdentity.generateSecret()
        let npub = try NewIdentity.npub(secret: secret)
        pending = PendingIdentity(secret: secret, npub: npub)
        return NewIdentityPreview(npub: npub)
    }

    /// Encrypts the pending key under `password` (NFKC, scrypt, XChaCha20-Poly1305) and returns the `ncryptsec` for the user to save.
    /// A new key that was never shown unencrypted is marked `safe`. Calling again replaces the backup and clears the acknowledgement.
    public func createPendingBackup(password: String, logN: UInt8 = NIP49.defaultLogN) async throws -> String {
        guard let current = pending else { throw IdentityError.missing }
        let backup = try await NIP49.encrypt(secretKey: current.secret, password: password, logN: logN, keySecurity: .safe)
        guard pending?.npub == current.npub else { throw IdentityError.missing }
        pending?.backup = backup; pending?.exported = false; pending?.acknowledged = false
        return backup
    }

    /// Called only after the user's own explicit copy or save of the backup actually succeeded.
    public func notePendingBackupExported() throws {
        guard pending?.backup != nil else { throw IdentityError.missing }
        pending?.exported = true
    }

    /// The user says they saved the backup and proves the password by decrypting it back to this identity. Only then may it be committed.
    public func acknowledgePendingBackup(password: String) async throws {
        guard let current = pending, let backup = current.backup, current.exported else { throw IdentityError.missing }
        var opened = try await NIP49.decrypt(backup, password: password).secretKey
        defer { opened.resetBytes(in: 0..<opened.count) }
        guard opened == current.secret, pending?.npub == current.npub, pending?.backup == backup, pending?.exported == true else { throw NIP49Error.wrongPasswordOrDamaged }
        pending?.acknowledged = true
    }

    public func discardNewIdentity() {
        if pending != nil { pending!.secret.resetBytes(in: 0..<pending!.secret.count) }
        pending = nil
    }

    public var hasPendingNewIdentity: Bool { pending != nil }

    /// Stores the pending key in the vault under `pin`. The public record is written first and removed again if the vault cannot be
    /// created, so there is never an identity on the device without its record. Any failure keeps the pending key in memory (the user's
    /// exported backup is unaffected) and creates no session, connection or payment.
    @discardableResult public func commitNewIdentity(pin: String, requiredNpub: String? = nil) throws -> IdentityState {
        guard let current = pending, current.acknowledged, current.exported, current.backup != nil else { throw IdentityError.missing }
        if vault.exists { throw IdentityError.exists }
        if requiredNpub != nil { throw IdentityError.accountMismatch }
        guard IdentityVault.validPIN(pin) else { throw IdentityError.invalidPIN }
        try backupStore.save(IdentityBackupRecord(npub: current.npub, origin: .created, localBackupConfirmedAt: Date()))
        do { try vault.create(nsec: Bech32.encode(hrp: "nsec", data: current.secret), pin: pin) }
        catch { try? backupStore.remove(); throw error }
        storeSession()
        discardNewIdentity()
        return state
    }

    /// Imports a key from an `ncryptsec` and its password. Same refusals as `importIdentity`; a wrong password or damaged backup
    /// imports nothing. An imported identity is not forced through the new-identity backup gate.
    @discardableResult public func importBackup(ncryptsec: String, password: String, pin: String, requiredNpub: String? = nil) async throws -> IdentityState {
        if vault.exists { throw IdentityError.exists }
        var opened = try await NIP49.decrypt(ncryptsec.trimmingCharacters(in: .whitespacesAndNewlines), password: password).secretKey
        defer { opened.resetBytes(in: 0..<opened.count) }
        return try importIdentity(nsec: Bech32.encode(hrp: "nsec", data: opened), pin: pin, requiredNpub: requiredNpub)
    }

    /// A password-protected backup of the unlocked identity, for an explicit user export. Keys created here were never shown
    /// unencrypted (`safe`); others are `untracked`, because this app cannot know how they were handled before import.
    public func exportBackup(password: String, logN: UInt8 = NIP49.defaultLogN) async throws -> String {
        guard vault.isUnlocked, let hex = vault.publicKeyHex, let npub = NostrKeys.npub(publicKeyHex: hex) else { throw IdentityError.locked }
        var secret = try vault.secretCopy()
        defer { secret.resetBytes(in: 0..<secret.count) }
        var security = NIP49.KeySecurity.untracked
        if case .record(let record) = backupStore.read(npub: npub), record.origin == .created { security = .safe }
        return try await NIP49.encrypt(secretKey: secret, password: password, logN: logN, keySecurity: security)
    }

    /// The public backup record of the identity on this device, if it was created here and the record is readable.
    public func backupRecord() -> IdentityBackupRecord? {
        guard let hex = vault.knownPublicKeyHex, let npub = NostrKeys.npub(publicKeyHex: hex), case .record(let record) = backupStore.read(npub: npub) else { return nil }
        return record
    }

    /// Durably stages the exact hosted upload before it is sent.
    public func stageHostedAttempt(_ attempt: IdentityBackupRecord.HostedAttempt, expectedNpub: String) throws {
        guard case .unlocked(let current) = state else { throw IdentityError.locked }
        guard current == expectedNpub else { throw IdentityError.accountMismatch }
        guard var record = backupRecord(), record.origin == .created else { throw IdentityError.missing }
        record.hostedAttempt = attempt
        try backupStore.save(record)
    }

    /// Records the hosted copy as confirmed (only after the caller has read it back and decrypted it to this identity).
    public func confirmHostedBackup(username: String, revision: String, origin: String, expectedNpub: String) throws {
        guard case .unlocked(let current) = state else { throw IdentityError.locked }
        guard current == expectedNpub else { throw IdentityError.accountMismatch }
        guard var record = backupRecord(), record.origin == .created else { throw IdentityError.missing }
        record.hostedUsername = username; record.hostedRevision = revision; record.hostedAttempt = nil
        record.hostedOrigin = origin
        record.hostedBackupConfirmedAt = Date()
        try backupStore.save(record)
    }

    /// Whether paid setup is allowed for the identity on this device. Unreadable records fail closed.
    public func paymentBackupGate(origin: TowerOrigin? = nil) -> PaymentBackupGate {
        guard let hex = vault.knownPublicKeyHex, let npub = NostrKeys.npub(publicKeyHex: hex) else { return .allowed }
        switch backupStore.read(npub: npub) {
        case .none: return .allowed
        case .record(let record): return origin.map { record.gate(for: $0.description) } ?? record.gate
        case .unreadable: return .localBackupRequired
        }
    }

    /// Stores the background credential for `origin` and the given workspaces. Requires the unlocked vault.
    public func enableBackgroundRead(origin: TowerOrigin, workspaceIds: [String]) throws {
        guard let backgroundStore else { throw IdentityError.keychainUnavailable }
        guard let hex = vault.publicKeyHex else { throw IdentityError.missing }
        let credential = BackgroundReadCredential(publicKeyHex: hex, secretKey: try vault.secretCopy(), origin: origin.description,
                                                  workspaceIds: workspaceIds.compactMap(lowerUUID).sorted(),
                                                  createdAt: ISO8601DateFormatter().string(from: Date()))
        try backgroundStore.write(credential)
        // The marker is removed only once the new credential is stored, so a failed enable never un-revokes an old one.
        try? FileManager.default.removeItem(at: revocationURL)
        guard !revoked else { throw IdentityError.keychainUnavailable }
        reader = BackgroundReader(credential: credential)
        revocationIncomplete = false
    }

    public func disableBackgroundRead() throws { try revokeBackgroundRead() }

    /// Updates the pinned workspaces (after discovery while unlocked). Only an existing credential is changed.
    public func updateBackgroundWorkspaces(origin: TowerOrigin, workspaceIds: [String]) throws {
        guard vault.isUnlocked, !revoked, let backgroundStore, backgroundStore.hasStoredCredential(),
              let stored = try backgroundStore.read(), stored.publicKeyHex == vault.publicKeyHex,
              stored.origin == origin.description else { return }
        let ids = workspaceIds.compactMap(lowerUUID).sorted()
        guard ids != stored.workspaceIds else { return }
        var updated = stored
        updated.workspaceIds = ids
        try backgroundStore.write(updated)
        reader = BackgroundReader(credential: updated)
    }

    /// Loads a stored background credential if it belongs to this identity (launch, including background launch).
    @discardableResult public func loadBackgroundRead() -> Bool {
        if revoked {
            // Revoked earlier: never load, and finish deleting the Keychain item if that failed before.
            reader = nil
            if revocationIncomplete || backgroundStore?.hasStoredCredential() == true { try? revokeBackgroundRead() }
            return false
        }
        guard reader == nil else { return true }
        guard backgroundStore?.hasStoredCredential() == true else { return false }
        // Matched against the vault's key, or (vault sealed while the iPhone is locked) the public-key hint. The state
        // stays locked/unavailable: this credential only signs the GETs its policy allows.
        guard let stored = try? backgroundStore?.read(), let known = vault.knownPublicKeyHex, stored.publicKeyHex == known else { return false }
        reader = BackgroundReader(credential: stored)
        return true
    }

    public func backgroundPolicy() -> ReadPolicy? { revoked ? nil : reader?.credential.policy }

    public func sign(_ template: NostrEventTemplate) throws -> NostrEvent {
        if vault.isUnlocked { return try vault.sign(template) }
        guard let reader, !revoked else { throw IdentityError.locked }
        return try reader.sign(template)
    }

    /// Browser signing must use the exact unlocked account approved by the user.
    public func signForBrowser(_ template: NostrEventTemplate, expectedPublicKey: String, window: NIP07Broker.Window? = nil) throws -> NostrEvent {
        guard vault.isUnlocked, let current = vault.publicKeyHex else { throw IdentityError.locked }
        guard current == expectedPublicKey else { throw IdentityError.signerMismatch }
        guard window?.active(at: Date()) != false else { throw NIP07Error.denied }
        return try vault.sign(template)
    }

    /// Relay self-index crypto is available only while the user's vault is unlocked.
    private func workspaceIndexKey() throws -> Data {
        guard vault.isUnlocked else { throw IdentityError.locked }
        var secret = try vault.secretCopy()
        defer { secret.resetBytes(in: 0..<secret.count) }
        let key = try P256K.KeyAgreement.PrivateKey(dataRepresentation: secret)
        let peer = try P256K.KeyAgreement.PublicKey(dataRepresentation: Data([2]) + Data(hex: try publicKeyHex())!, format: .compressed)
        let shared = key.sharedSecretFromKeyAgreement(with: peer)
        return NIP44.hmac(Data("nip44-v2".utf8), Data(shared.bytes).suffix(32))
    }
    public func decryptWorkspaceIndex(_ ciphertext: String) throws -> Data {
        var key = try workspaceIndexKey()
        defer { key.resetBytes(in: 0..<key.count) }
        return try NIP44.decrypt(ciphertext, key: key)
    }
    public func encryptWorkspaceIndex(_ plaintext: Data) throws -> String {
        var key = try workspaceIndexKey()
        defer { key.resetBytes(in: 0..<key.count) }
        return try NIP44.encrypt(plaintext, key: key)
    }

    /// NIP-44 for `window.nostr.nip44`. Only the unlocked identity, and only if it is still `expectedPublicKey` (the key
    /// the user approved the request for). The conversation key is derived and wiped here; the secret never leaves.
    public func nip44(_ operation: NIP44Operation, expectedPublicKey: String, window: NIP07Broker.Window? = nil) throws -> String {
        guard vault.isUnlocked, let current = vault.publicKeyHex else { throw IdentityError.locked }
        guard current == expectedPublicKey else { throw IdentityError.signerMismatch }
        guard window?.active(at: Date()) != false else { throw NIP07Error.denied }
        var secret = try vault.secretCopy()
        defer { secret.resetBytes(in: 0..<secret.count) }
        var key = try NIP44.conversationKey(secret: secret, peer: operation.peer)
        defer { key.resetBytes(in: 0..<key.count) }
        switch operation {
        case .encrypt(_, let plaintext): return try NIP44.encryptStrict(plaintext, key: key)
        case .decrypt(_, let payload): return try NIP44.decryptStrict(payload, key: key)
        }
    }

    public func publicKeyHex() throws -> String {
        if vault.isUnlocked, let hex = vault.publicKeyHex { return hex }
        if let reader, !revoked { return reader.credential.publicKeyHex }
        throw IdentityError.locked
    }

    /// Throws unless the unlocked identity is exactly `npub` (connection binding). Required for every write.
    public func requireSigner(npub: String) throws {
        guard case .unlocked(let current) = state else { throw IdentityError.locked }
        guard current == npub else { throw IdentityError.signerMismatch }
    }

    /// Like `requireSigner`, but also satisfied by the background credential of the same identity. For read jobs only;
    /// the credential's policy still refuses anything but GETs on its pinned origin and workspaces.
    public func requireReader(npub: String) throws {
        if case .unlocked = state { return try requireSigner(npub: npub) }
        guard let reader, !revoked else { throw IdentityError.locked }
        guard reader.npub == npub else { throw IdentityError.signerMismatch }
    }
}

public enum SignatureVerifier {
    /// BIP-340 verification of a NIP-01 event (id recomputed from content).
    public static func verify(_ event: NostrEvent) -> Bool {
        let template = NostrEventTemplate(kind: event.kind, tags: event.tags, content: event.content, createdAt: event.created_at)
        guard NostrSerialization.eventId(pubkey: event.pubkey, template: template) == event.id,
              let pub = Data(hex: event.pubkey), pub.count == 32, let sig = Data(hex: event.sig), sig.count == 64,
              var digest = Data(hex: event.id).map({ Array($0) }),
              let signature = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: sig) else { return false }
        return P256K.Schnorr.XonlyKey(dataRepresentation: pub).isValid(signature, for: &digest)
    }
}
