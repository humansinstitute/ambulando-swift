import CryptoKit
import Foundation

/// Optional workspace sync encryption, protocol `nstack-sync-v1` (contract `workspace-sync-encryption-v1`).
/// Fresh workspaces only: an absent or null `encryption_epoch` is a plaintext legacy workspace and never reaches this code.
/// One random 256-bit key per epoch; private content is sealed with AES-256-GCM (random 96-bit nonce) before it leaves
/// the process. Nothing here falls back to plaintext: every failure throws `SyncEncryptionError`.
public enum SyncEncryptionError: LocalizedError, Equatable, Sendable {
    /// No key for this epoch is on this device yet; the work waits and nothing is shown or sent in clear.
    case keyMissing(epoch: Int)
    case staleEpoch(envelope: Int, current: Int)
    case malformedEnvelope
    case authenticationFailed
    case invalidKey
    case wrapFailed
    /// The server refused a protected request; it must never be retried in plaintext.
    case checking
    case unsupported

    public var errorDescription: String? {
        switch self {
        case .keyMissing(let epoch): "The encryption key for epoch \(epoch) has not arrived on this device yet."
        case .staleEpoch(let envelope, let current): "Encryption epoch \(envelope) is no longer current (\(current))."
        case .malformedEnvelope: "A protected value is not a valid encrypted envelope."
        case .authenticationFailed: "A protected value failed authentication and was not used."
        case .invalidKey: "The workspace encryption key is invalid."
        case .wrapFailed: "The workspace key could not be wrapped or unwrapped."
        case .checking: "Waiting for NStack to confirm workspace encryption."
        case .unsupported: "This action is not available in an encrypted workspace yet."
        }
    }
}

/// Wire envelope: exactly `v`, `alg`, `epoch`, `nonce`, `ct` (base64url, unpadded; `ct` = ciphertext || 16-byte tag).
public struct SyncEnvelope: Sendable, Equatable {
    public let epoch: Int
    public let nonce: String
    public let ct: String

    public init(epoch: Int, nonce: String, ct: String) { self.epoch = epoch; self.nonce = nonce; self.ct = ct }

    /// Parses and structurally validates a server-provided envelope object.
    public init(json: Any?) throws {
        guard let o = json as? [String: Any], Set(o.keys) == ["v", "alg", "epoch", "nonce", "ct"],
              (o["v"] as? NSNumber)?.intValue == 1, o["alg"] as? String == "A256GCM",
              let epoch = (o["epoch"] as? NSNumber)?.intValue, epoch >= 1,
              let nonce = o["nonce"] as? String, let ct = o["ct"] as? String,
              SyncCipher.fromBase64url(nonce)?.count == SyncCipher.nonceBytes,
              (SyncCipher.fromBase64url(ct)?.count ?? 0) >= SyncCipher.tagBytes else { throw SyncEncryptionError.malformedEnvelope }
        self.init(epoch: epoch, nonce: nonce, ct: ct)
    }

    /// `{"v":1,"alg":"A256GCM","epoch":E,"nonce":"..","ct":".."}` in this key order with no whitespace.
    public var canonicalJSON: String { "{\"v\":1,\"alg\":\"A256GCM\",\"epoch\":\(epoch),\"nonce\":\"\(nonce)\",\"ct\":\"\(ct)\"}" }
    public var sha256Hex: String { SyncCryptoHex.encode(Data(SHA256.hash(data: Data(canonicalJSON.utf8)))) }
    /// The string the instruction signature covers in an encrypted workspace.
    public var signedBody: String { "nstack-sync-v1:" + sha256Hex }
    public var object: [String: Any] { ["v": 1, "alg": "A256GCM", "epoch": epoch, "nonce": nonce, "ct": ct] }
}

/// What a ciphertext is bound to: workspace, epoch, record type and stable context (protocol 2.2).
public struct SyncEncryptionContext: Sendable, Equatable {
    public let workspaceId: String
    public let epoch: Int
    public let type: String
    public let context: String

    public init(workspaceId: String, epoch: Int, type: String, context: String) {
        self.workspaceId = workspaceId.lowercased(); self.epoch = epoch; self.type = type; self.context = context.lowercased()
    }

    public static func message(workspaceId: String, epoch: Int, channelId: String, messageId: String) -> Self {
        .init(workspaceId: workspaceId, epoch: epoch, type: "message", context: "\(channelId):\(messageId)")
    }
    public static func file(workspaceId: String, epoch: Int, objectId: String) -> Self {
        .init(workspaceId: workspaceId, epoch: epoch, type: "file", context: objectId)
    }

    /// Record types NStack accepts (`SYNC_ENC_TYPES`).
    public static let types: Set<String> = ["message", "doc", "task", "file", "comment", "thread", "reaction", "profile", "filemeta", "folder"]

    /// Same checks as NStack `syncAad`: lowercase UUID workspace, known type, positive epoch, a context without newlines or NUL.
    var isValid: Bool {
        UUID(uuidString: workspaceId) != nil && workspaceId == workspaceId.lowercased() && Self.types.contains(type) && epoch >= 1
            && !context.isEmpty && !context.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" }
    }

    public var aad: Data { Data("nstack-sync-v1\n\(workspaceId)\n\(epoch)\n\(type)\n\(context)".utf8) }
}

public enum SyncCipher {
    public static let nonceBytes = 12
    public static let tagBytes = 16
    public static let blobMagic = Data("NSSYNC1".utf8) + Data([0])

    public static func randomKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    /// `nonce` is for fixed-vector tests only; production callers never pass one.
    public static func seal(_ plaintext: Data, key: Data, context: SyncEncryptionContext, nonce: Data? = nil) throws -> SyncEnvelope {
        let (n, combined) = try sealRaw(plaintext, key: key, context: context, nonce: nonce)
        return SyncEnvelope(epoch: context.epoch, nonce: base64url(n), ct: base64url(combined))
    }

    public static func open(_ envelope: SyncEnvelope, key: Data, context: SyncEncryptionContext) throws -> Data {
        guard envelope.epoch == context.epoch, let nonce = fromBase64url(envelope.nonce), let ct = fromBase64url(envelope.ct) else { throw SyncEncryptionError.authenticationFailed }
        return try openRaw(nonce: nonce, ciphertextAndTag: ct, key: key, context: context)
    }

    static func sealRaw(_ plaintext: Data, key: Data, context: SyncEncryptionContext, nonce: Data?) throws -> (nonce: Data, ciphertextAndTag: Data) {
        guard key.count == 32, context.epoch >= 1 else { throw SyncEncryptionError.invalidKey }
        guard context.isValid else { throw SyncEncryptionError.malformedEnvelope }
        do {
            let gcmNonce = try nonce.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: gcmNonce, authenticating: context.aad)
            return (Data(box.nonce), box.ciphertext + box.tag)
        } catch { throw SyncEncryptionError.invalidKey }
    }

    static func openRaw(nonce: Data, ciphertextAndTag: Data, key: Data, context: SyncEncryptionContext) throws -> Data {
        guard key.count == 32 else { throw SyncEncryptionError.invalidKey }
        guard context.isValid else { throw SyncEncryptionError.malformedEnvelope }
        guard nonce.count == nonceBytes, ciphertextAndTag.count >= tagBytes else { throw SyncEncryptionError.malformedEnvelope }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertextAndTag.dropLast(tagBytes), tag: ciphertextAndTag.suffix(tagBytes))
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: context.aad)
        } catch { throw SyncEncryptionError.authenticationFailed }
    }

    // MARK: Blob container (protocol 2.4)

    public static func sealBlob(_ bytes: Data, key: Data, workspaceId: String, epoch: Int, objectId: String, nonce: Data? = nil) throws -> Data {
        let ctx = SyncEncryptionContext.file(workspaceId: workspaceId, epoch: epoch, objectId: objectId)
        let (n, ct) = try sealRaw(bytes, key: key, context: ctx, nonce: nonce)
        var head = Data()
        withUnsafeBytes(of: UInt32(epoch).bigEndian) { head.append(contentsOf: $0) }
        return blobMagic + head + n + ct
    }

    /// Epoch named by a blob, without opening it.
    public static func blobEpoch(_ blob: Data) throws -> Int {
        let b = Data(blob)
        guard b.count >= 24 + tagBytes, b.prefix(8) == blobMagic else { throw SyncEncryptionError.malformedEnvelope }
        let epoch = b[8..<12].reduce(0) { $0 << 8 | Int($1) }
        guard epoch >= 1 else { throw SyncEncryptionError.malformedEnvelope }
        return epoch
    }

    public static func openBlob(_ blob: Data, key: Data, workspaceId: String, objectId: String) throws -> Data {
        let b = Data(blob)
        let epoch = try blobEpoch(b)
        return try openRaw(nonce: b[12..<24], ciphertextAndTag: b[24...], key: key, context: .file(workspaceId: workspaceId, epoch: epoch, objectId: objectId))
    }

    // MARK: Key wrap plaintext (protocol 2.3)

    public static func wrapPlaintext(workspaceId: String, epoch: Int, key: Data) -> String {
        "nstack-sync-v1-key\n\(workspaceId.lowercased())\n\(epoch)\n\(base64url(key))"
    }

    /// Verifies workspace id and epoch inside an unwrapped plaintext and returns the key.
    public static func parseWrapPlaintext(_ text: String, workspaceId: String, epoch: Int) throws -> Data {
        let lines = text.components(separatedBy: "\n")
        guard lines.count == 4, lines[0] == "nstack-sync-v1-key", lines[1] == workspaceId.lowercased(), lines[2] == String(epoch),
              let key = fromBase64url(lines[3]), key.count == 32 else { throw SyncEncryptionError.wrapFailed }
        return key
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Canonical unpadded base64url only (as NStack `b64urlDecode`): no padding, no standard alphabet, no stray trailing bits.
    static func fromBase64url(_ text: String) -> Data? {
        guard !text.isEmpty, text.count % 4 != 1, text.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else { return nil }
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let data = Data(base64Encoded: value), base64url(data) == text else { return nil }
        return data
    }
}

/// Plaintext payloads (protocol 2.2 table): UTF-8 JSON with `v: 1`.
public enum SyncPayload {
    /// `{"v":1,"body":"..","metadata":{..}}`, in this key order like the shared vectors (metadata keys sorted).
    public static func message(body: String, metadata: [String: Any] = [:]) throws -> Data {
        func fragment(_ value: Any) throws -> String {
            let wrapped = try JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .withoutEscapingSlashes])
            return String(decoding: wrapped.dropFirst().dropLast(), as: UTF8.self)
        }
        return Data("{\"v\":1,\"body\":\(try fragment(body)),\"metadata\":\(try fragment(metadata))}".utf8)
    }

    public static func parseMessage(_ data: Data) throws -> (body: String, metadata: [String: Any]) {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], (o["v"] as? NSNumber)?.intValue == 1,
              let body = o["body"] as? String else { throw SyncEncryptionError.malformedEnvelope }
        return (body, o["metadata"] as? [String: Any] ?? [:])
    }
}
