import CryptoKit
import Foundation

/// SecKey message signing returns DER.
protocol InstallationProver {
    func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void) throws -> Data
}

struct InstallationChallenge {
    static let suite = "p256-sha256-v2"
    let message: Data
    let intent: [String: String]
    let timestamp: Int64
    let nonce: String
    var proofID: String { "p256-v2." + SHA256Hex.of(message) }

    // The caller admits only fixed ASCII names, UUIDs, npubs, hex and one safe
    // integer. Lexical sorting here matches JS for this closed, flat intent.
    init(scope: RoutineAuthority, timestamp: Int64, nonce: Data,
         intent: [String: String], size: Int64?) throws {
        try self.init(service: scope.service, workspace: scope.workspace, app: scope.app, signer: scope.executor,
                      fingerprint: scope.fingerprint, timestamp: timestamp, nonce: nonce, intent: intent, size: size)
    }

    init(service: String, workspace: String, app: String, signer: String, fingerprint: String,
         timestamp: Int64, nonce: Data, intent: [String: String], size: Int64?) throws {
        guard nonce.count == 32, (1...9007199254740991).contains(timestamp) else {
            throw RoutineAuthentication.Failure.denied
        }
        self.intent = intent
        self.timestamp = timestamp
        self.nonce = nonce.hexString
        let prefix = ["nstack.execution.v2", Self.suite, service, workspace, app, signer, fingerprint].map { "\"\($0)\"" }.joined(separator: ",")
        var fields = intent.mapValues { "\"\($0)\"" }
        if let size { fields["size_bytes"] = String(size) }
        let object = fields.keys.sorted().map { "\"\($0)\":\(fields[$0]!)" }.joined(separator: ",")
        message = Data("[\(prefix),\(timestamp),\"\(self.nonce)\",{\(object)}]".utf8)
    }

    func proof(der: Data, key: P256.Signing.PublicKey) throws -> [String: Any] {
        let signature = try P256.Signing.ECDSASignature(derRepresentation: der)
        guard signature.derRepresentation == der else { throw RoutineAuthentication.Failure.denied }
        let raw = try Self.normalized(signature.rawRepresentation)
        let wire = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        guard key.isValidSignature(wire, for: message) else { throw RoutineAuthentication.Failure.denied }
        return ["device_suite": Self.suite, "created_at": timestamp, "nonce": nonce, "sig": raw.hexString]
    }

    static func normalized(_ raw: Data) throws -> Data {
        let order = Data(hexString: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")!
        let r = raw.prefix(32), s = raw.suffix(32)
        guard raw.count == 64, [r, s].allSatisfy({
            $0.contains(where: { $0 != 0 }) && $0.lexicographicallyPrecedes(order)
        }) else { throw RoutineAuthentication.Failure.denied }

        // ECDSA accepts both s and n-s. Emit only the smaller 32-byte scalar.
        var complement = order
        var borrow = 0
        for i in (0..<32).reversed() {
            let difference = Int(order[i]) - Int(s[s.startIndex + i]) - borrow
            complement[i] = UInt8(truncatingIfNeeded: difference)
            borrow = difference < 0 ? 1 : 0
        }
        return complement.lexicographicallyPrecedes(s) ? Data(r) + complement : raw
    }
}
