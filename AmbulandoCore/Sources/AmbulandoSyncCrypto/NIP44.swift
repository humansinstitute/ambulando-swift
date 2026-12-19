import CryptoKit
import Foundation
import P256K
import Security

/// Failures from NIP-44 v2 key derivation, encryption, or authenticated decryption.
public enum NIP44Error: LocalizedError, Equatable, Sendable {
    case malformed(String)
    case randomUnavailable

    public var errorDescription: String? {
        switch self {
        case .malformed(let detail): detail
        case .randomUnavailable: "Secure random generator unavailable."
        }
    }
}

/// What a page may ask `window.nostr.nip44` to do. The page's values are untrusted: pubkeys and payloads are checked
/// against the NIP-44 v2 limits before any key material is touched.
public enum NIP44Operation: Equatable, Sendable {
    case encrypt(peer: String, plaintext: String)
    case decrypt(peer: String, payload: String)

    public var peer: String {
        switch self {
        case .encrypt(let peer, _), .decrypt(let peer, _): peer
        }
    }
}

/// NIP-44 v2, shared wire behavior with Deets and AmbulandoLocalAgent. Keys remain inside the owning identity service.
public enum NIP44 {
    /// NIP-44 v2 limits: plaintext 1…65535 bytes, payload 132…87472 base64 characters.
    public static let maxPlaintextBytes = 65535
    public static let payloadLengthRange = 132...87472

    static func random(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw NIP44Error.randomUnavailable
        }
        return Data(bytes)
    }

    public static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<CryptoKit.SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func keys(_ key: Data, _ nonce: Data) -> Data {
        var result = Data()
        var last = Data()
        for i in 1...3 {
            last = hmac(key, last + nonce + Data([UInt8(i)]))
            result += last
        }
        return result.prefix(76)
    }

    public static func paddedLength(_ size: Int) -> Int {
        if size <= 32 { return 32 }
        let next = 1 << (Int.bitWidth - (size - 1).leadingZeroBitCount)
        let chunk = next <= 256 ? 32 : next / 8
        return chunk * ((size - 1) / chunk + 1)
    }

    /// A 32-byte x-only public key as 64 lowercase hex characters (NIP-01).
    public static func isHexPublicKey(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// The conversation key for `secret` and an x-only `peer` public key (shared x coordinate run through HKDF-extract
    /// with the `nip44-v2` salt). Throws if the peer is not a point on the curve or the secret is not a valid scalar.
    public static func conversationKey(secret: Data, peer: String) throws -> Data {
        guard isHexPublicKey(peer), let x = SyncCryptoHex.decode(peer) else {
            throw NIP44Error.malformed("Invalid public key.")
        }
        let privateKey = try P256K.KeyAgreement.PrivateKey(dataRepresentation: secret)
        let publicKey: P256K.KeyAgreement.PublicKey
        do {
            publicKey = try P256K.KeyAgreement.PublicKey(dataRepresentation: Data([2]) + x, format: .compressed)
        } catch {
            throw NIP44Error.malformed("Invalid public key.")
        }
        let shared = privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return hmac(Data("nip44-v2".utf8), Data(shared.bytes).suffix(32))
    }

    public static func encrypt(_ plaintext: Data, key: Data, nonce: Data? = nil) throws -> String {
        guard (1...16 * 1024 * 1024).contains(plaintext.count), key.count == 32 else {
            throw NIP44Error.malformed("Invalid encrypted payload size.")
        }
        let nonce = try nonce ?? random(32)
        guard nonce.count == 32 else { throw NIP44Error.malformed("Invalid encryption nonce.") }
        let size = plaintext.count
        let prefix =
            size >= 65536
            ? Data([
                0, 0, UInt8(truncatingIfNeeded: size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size),
            ]) : Data([UInt8(size >> 8), UInt8(size & 255)])
        var padded = prefix + plaintext
        padded += Data(repeating: 0, count: paddedLength(size) - size)
        let material = keys(key, nonce)
        let cipher = chacha(padded, key: material.prefix(32), nonce: material.subdata(in: 32..<44))
        return (Data([2]) + nonce + cipher + hmac(material.suffix(32), nonce + cipher))
            .base64EncodedString()
    }

    public static func decrypt(_ payload: String, key: Data) throws -> Data {
        guard payload.utf8.count <= 24 * 1024 * 1024, let data = Data(base64Encoded: payload),
              data.count >= 99, data.first == 2, key.count == 32
        else { throw NIP44Error.malformed("Invalid NIP-44 payload.") }
        let nonce = data.subdata(in: 1..<33)
        let cipher = data.subdata(in: 33..<(data.count - 32))
        let material = keys(key, nonce)
        let expected = hmac(material.suffix(32), nonce + cipher)
        let actual = data.suffix(32)
        guard zip(expected, actual).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else {
            throw NIP44Error.malformed("Encrypted payload authentication failed.")
        }
        let padded = chacha(cipher, key: material.prefix(32), nonce: material.subdata(in: 32..<44))
        var size = Int(padded[0]) * 256 + Int(padded[1])
        var prefix = 2
        if size == 0 {
            guard padded.count >= 6 else { throw NIP44Error.malformed("Invalid extended padding.") }
            size = Int(padded[2]) << 24 | Int(padded[3]) << 16 | Int(padded[4]) << 8 | Int(padded[5])
            prefix = 6
            guard size >= 65536 else { throw NIP44Error.malformed("Invalid extended length.") }
        }
        guard size > 0, size <= 16 * 1024 * 1024, size + prefix <= padded.count,
              padded.count == paddedLength(size) + prefix
        else { throw NIP44Error.malformed("Invalid encrypted padding.") }
        let clear = padded.subdata(in: prefix..<(prefix + size))
        guard String(data: clear, encoding: .utf8) != nil else {
            throw NIP44Error.malformed("Invalid encrypted text.")
        }
        return clear
    }

    /// Spec-strict encryption for pages: refuses the larger payloads the internal index format allows.
    public static func encryptStrict(_ plaintext: String, key: Data, nonce: Data? = nil) throws -> String {
        let data = Data(plaintext.utf8)
        guard (1...maxPlaintextBytes).contains(data.count) else {
            throw NIP44Error.malformed("Invalid encrypted payload size.")
        }
        return try encrypt(data, key: key, nonce: nonce)
    }

    /// Spec-strict decryption for pages: no `#` future-version marker, bounded length, plaintext at most 65535 bytes.
    public static func decryptStrict(_ payload: String, key: Data) throws -> String {
        guard payloadLengthRange.contains(payload.utf8.count), !payload.hasPrefix("#") else {
            throw NIP44Error.malformed("Invalid NIP-44 payload.")
        }
        let clear = try decrypt(payload, key: key)
        guard clear.count <= maxPlaintextBytes, let text = String(data: clear, encoding: .utf8) else {
            throw NIP44Error.malformed("Invalid encrypted text.")
        }
        return text
    }

    static func chacha(_ data: Data, key: Data, nonce: Data) -> Data {
        func words(_ d: Data) -> [UInt32] {
            let b = Array(d)
            return stride(from: 0, to: b.count, by: 4).map { index in
                let low = UInt32(b[index]) | (UInt32(b[index + 1]) << 8)
                let high = (UInt32(b[index + 2]) << 16) | (UInt32(b[index + 3]) << 24)
                return low | high
            }
        }
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        func quarter(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]
            s[d] = rotate(s[d] ^ s[a], 16)
            s[c] = s[c] &+ s[d]
            s[b] = rotate(s[b] ^ s[c], 12)
            s[a] = s[a] &+ s[b]
            s[d] = rotate(s[d] ^ s[a], 8)
            s[c] = s[c] &+ s[d]
            s[b] = rotate(s[b] ^ s[c], 7)
        }
        var state: [UInt32] =
            [0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574] + words(key) + [0] + words(nonce)
        var output = Data()
        let input = Array(data)
        for start in stride(from: 0, to: input.count, by: 64) {
            var s = state
            for _ in 0..<10 {
                quarter(&s, 0, 4, 8, 12)
                quarter(&s, 1, 5, 9, 13)
                quarter(&s, 2, 6, 10, 14)
                quarter(&s, 3, 7, 11, 15)
                quarter(&s, 0, 5, 10, 15)
                quarter(&s, 1, 6, 11, 12)
                quarter(&s, 2, 7, 8, 13)
                quarter(&s, 3, 4, 9, 14)
            }
            var block = [UInt8]()
            for i in 0..<16 {
                let w = s[i] &+ state[i]
                block += (0..<4).map { UInt8(truncatingIfNeeded: w >> ($0 * 8)) }
            }
            for i in 0..<min(64, input.count - start) { output.append(input[start + i] ^ block[i]) }
            state[12] &+= 1
        }
        return output
    }
}

enum SyncCryptoHex {
    static func encode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}
