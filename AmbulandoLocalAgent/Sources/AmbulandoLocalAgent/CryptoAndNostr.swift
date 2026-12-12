import CryptoKit
import Foundation
import P256K

public enum LocalAgentError: LocalizedError, Sendable {
    case message(String)
    case httpError(status: Int, code: String?, body: String)
    case cursorGap(recoveryCursor: String?, message: String)
    case accessRevoked(code: String, message: String)
    case sourceGone(message: String)
    case subscriptionRevoked(workspaceId: String)

    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .httpError(let status, let code, let body):
            if let code, !code.isEmpty { return "HTTP \(status) (\(code)): \(body.prefix(240))" }
            return "HTTP \(status): \(body.prefix(240))"
        case .cursorGap(_, let message): return message
        case .accessRevoked(_, let message): return message
        case .sourceGone(let message): return message
        case .subscriptionRevoked:
            return "This agent's notification subscription for the workspace was revoked (subscription_revoked). Remove the enrolment, then enrol again to start a new one."
        }
    }
}

public func isLowercaseUUID(_ value: String) -> Bool {
    UUID(uuidString: value) != nil && value == value.lowercased()
}

public enum SHA256Hex {
    public static func of(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func of(_ string: String) -> String {
        of(Data(string.utf8))
    }

    public static func of(_ parts: [String]) -> String {
        of(parts.joined(separator: "\n"))
    }
}

public extension Data {
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            bytes.append((hi << 4) | lo)
            i += 2
        }
        self.init(bytes)
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public enum Bech32 {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let generator: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        var chk: UInt32 = 1
        for v in values {
            let b = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where ((b >> i) & 1) != 0 {
                chk ^= generator[i]
            }
        }
        return chk
    }

    private static func hrpExpand(_ hrp: String) -> [UInt8] {
        var out = [UInt8]()
        for c in hrp.utf8 { out.append(c >> 5) }
        out.append(0)
        for c in hrp.utf8 { out.append(c & 31) }
        return out
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int, pad: Bool) -> [UInt8]? {
        var acc = 0, bits = 0
        let maxv = (1 << to) - 1
        var out = [UInt8]()
        for value in data {
            if Int(value) >> from != 0 { return nil }
            acc = (acc << from) | Int(value)
            bits += from
            while bits >= to {
                bits -= to
                out.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 { out.append(UInt8((acc << (to - bits)) & maxv)) }
        } else if bits >= from || ((acc << (to - bits)) & maxv) != 0 {
            return nil
        }
        return out
    }

    public static func encode(hrp: String, data: Data) -> String? {
        guard let values = convertBits(Array(data), from: 8, to: 5, pad: true) else { return nil }
        let mod = polymod(hrpExpand(hrp) + values + [0, 0, 0, 0, 0, 0]) ^ 1
        var checksum = [UInt8]()
        for i in 0..<6 { checksum.append(UInt8((mod >> (5 * (5 - i))) & 31)) }
        return hrp + "1" + String((values + checksum).map { charset[Int($0)] })
    }

    public static func decode(_ string: String) -> (hrp: String, data: Data)? {
        let lower = string.lowercased()
        guard string == lower || string == string.uppercased(),
              let sep = lower.lastIndex(of: "1") else { return nil }
        let hrp = String(lower[..<sep])
        let dataPart = lower[lower.index(after: sep)...]
        guard !hrp.isEmpty, dataPart.count >= 6 else { return nil }
        var values = [UInt8]()
        for c in dataPart {
            guard let idx = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(idx))
        }
        guard polymod(hrpExpand(hrp) + values) == 1 else { return nil }
        let payload = Array(values.dropLast(6))
        guard let bytes = convertBits(payload, from: 5, to: 8, pad: false) else { return nil }
        return (hrp, Data(bytes))
    }
}

public enum NostrKeys {
    public static func npub(publicKeyHex: String) -> String? {
        guard let bytes = Data(hexString: publicKeyHex), bytes.count == 32 else { return nil }
        return Bech32.encode(hrp: "npub", data: bytes)
    }

    public static func nsec(secretKey: Data) -> String? {
        guard secretKey.count == 32 else { return nil }
        return Bech32.encode(hrp: "nsec", data: secretKey)
    }

    public static func publicKeyHex(npub: String) -> String? {
        guard let decoded = Bech32.decode(npub), decoded.hrp == "npub", decoded.data.count == 32 else { return nil }
        return decoded.data.hexString
    }

    public static func secretKey(nsec: String) -> Data? {
        guard let decoded = Bech32.decode(nsec), decoded.hrp == "nsec", decoded.data.count == 32 else { return nil }
        return decoded.data
    }

    public static func isValidNpub(_ npub: String) -> Bool {
        publicKeyHex(npub: npub) != nil
    }
}

public struct NostrEventTemplate: Sendable {
    public let kind: Int
    public let tags: [[String]]
    public let content: String
    public let createdAt: Int64

    public init(kind: Int, tags: [[String]], content: String, createdAt: Int64 = Int64(Date().timeIntervalSince1970)) {
        self.kind = kind
        self.tags = tags
        self.content = content
        self.createdAt = createdAt
    }
}

public struct NostrEvent: Codable, Sendable, Equatable {
    public let id: String
    public let pubkey: String
    public let created_at: Int64
    public let kind: Int
    public let tags: [[String]]
    public let content: String
    public let sig: String

    public init(id: String, pubkey: String, created_at: Int64, kind: Int, tags: [[String]], content: String, sig: String) {
        self.id = id
        self.pubkey = pubkey
        self.created_at = created_at
        self.kind = kind
        self.tags = tags
        self.content = content
        self.sig = sig
    }

    public var jsonObject: [String: Any] {
        [
            "id": id,
            "pubkey": pubkey,
            "created_at": created_at,
            "kind": kind,
            "tags": tags,
            "content": content,
            "sig": sig,
        ]
    }
}

public enum NostrSerialization {
    private static func escape(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x00..<0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    public static func canonicalPayload(pubkey: String, template: NostrEventTemplate) -> String {
        let encodedTags = "[" + template.tags.map { tag in
            "[" + tag.map(escape).joined(separator: ",") + "]"
        }.joined(separator: ",") + "]"
        return "[0,\(escape(pubkey)),\(template.createdAt),\(template.kind),\(encodedTags),\(escape(template.content))]"
    }

    public static func eventId(pubkey: String, template: NostrEventTemplate) -> String {
        SHA256Hex.of(canonicalPayload(pubkey: pubkey, template: template))
    }

    public static func sign(template: NostrEventTemplate, secretScalar: Data) throws -> NostrEvent {
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: secretScalar)
        let pubkeyHex = Data(key.xonly.bytes).hexString
        let id = eventId(pubkey: pubkeyHex, template: template)
        guard let idBytes = Data(hexString: id) else { throw LocalAgentError.message("Invalid Nostr event id.") }
        var digest = Array(idBytes)
        var aux = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &aux) == errSecSuccess else {
            throw LocalAgentError.message("Secure random generator unavailable.")
        }
        defer { _ = aux.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let signature = try key.signature(message: &digest, auxiliaryRand: &aux)
        return NostrEvent(
            id: id,
            pubkey: pubkeyHex,
            created_at: template.createdAt,
            kind: template.kind,
            tags: template.tags,
            content: template.content,
            sig: Data(signature.dataRepresentation).hexString
        )
    }

    public static func verify(_ event: NostrEvent) -> Bool {
        let template = NostrEventTemplate(kind: event.kind, tags: event.tags, content: event.content, createdAt: event.created_at)
        guard eventId(pubkey: event.pubkey, template: template) == event.id,
              let idBytes = Data(hexString: event.id),
              let sigBytes = Data(hexString: event.sig),
              let pubBytes = Data(hexString: event.pubkey),
              pubBytes.count == 32,
              let sig = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: sigBytes) else {
            return false
        }
        var digest = Array(idBytes)
        return P256K.Schnorr.XonlyKey(dataRepresentation: pubBytes).isValid(sig, for: &digest)
    }
}
