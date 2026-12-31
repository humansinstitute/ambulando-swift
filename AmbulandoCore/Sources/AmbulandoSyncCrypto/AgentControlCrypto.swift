import CryptoKit
import Foundation
import P256K
import Security

/// Errors produced by `nstack-agent-cp-v1` encryption, key wrapping, signing and verification.
/// Every failure is explicit and fails closed — never falls back to plaintext or skips verification.
public enum AgentControlCryptoError: LocalizedError, Equatable, Sendable {
    case invalidKey
    case invalidNpub(String)
    case invalidSubject(String)
    case invalidRevision(Int64)
    case invalidEpoch(Int)
    case malformedEnvelope
    case envelopeTooLarge
    case authenticationFailed
    case wrapFailed
    case invalidSignature(String)
    case invalidPolicy(String)
    case rollbackDetected(field: String, incoming: Int64, floor: Int64)
    case randomUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidKey: "The agent control-plane key is invalid."
        case .invalidNpub(let detail): "Invalid npub: \(detail)"
        case .invalidSubject(let detail): "Invalid control-plane subject: \(detail)"
        case .invalidRevision(let rev): "Invalid control-plane revision: \(rev)"
        case .invalidEpoch(let epoch): "Invalid control-plane epoch: \(epoch)"
        case .malformedEnvelope: "Malformed encrypted control-plane envelope."
        case .envelopeTooLarge: "Encrypted control-plane envelope exceeds the 256 KiB limit."
        case .authenticationFailed: "Encrypted control-plane envelope failed authentication."
        case .wrapFailed: "Control-plane key wrap or unwrap failed."
        case .invalidSignature(let detail): "Invalid control-plane signature: \(detail)"
        case .invalidPolicy(let detail): "Invalid delegation policy: \(detail)"
        case .rollbackDetected(let field, let incoming, let floor):
            "Control-plane rollback refused for \(field): incoming \(incoming) < floor \(floor)."
        case .randomUnavailable: "Secure random generator unavailable."
        }
    }
}

public enum AgentControlSlot: String, Codable, Sendable, Equatable {
    case device
    case desired
    case reported
}

public enum AgentControlAgentState: String, Codable, Sendable, Equatable {
    case active
    case pendingOwnerApproval = "pending_owner_approval"
    case removed
}

public enum AgentControlDelegateScope: String, Codable, Sendable, Equatable, Hashable {
    case read
    case configure
    case createAgent = "create_agent"

    /// Canonical order per `agent-control-plane-v1` §2.3 (never alphabetical).
    public static let canonicalOrder: [AgentControlDelegateScope] = [.read, .configure, .createAgent]
}

/// Strengthened A desired-slot proof modes (`agent-control-plane-v1` §2.4).
public enum AgentControlDesiredProofMode: Sendable, Equatable {
    case standard(state: AgentControlAgentState? = nil)
    case reseal(state: AgentControlAgentState, originSignerNpub: String, originId: String)
    case approve(proposalId: String)
}

/// One delegate entry inside the owner-signed delegation policy (`agent-control-plane-v1` §2.3).
public struct AgentControlDelegateRule: Codable, Sendable, Equatable {
    public var npub: String
    public var scopes: [AgentControlDelegateScope]
    public var allowedDevices: [String]
    public var allowHostEscalation: Bool
    public var expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case npub
        case scopes
        case allowedDevices = "allowed_devices"
        case allowHostEscalation = "allow_host_escalation"
        case expiresAt = "expires_at"
    }

    public init(
        npub: String,
        scopes: [AgentControlDelegateScope],
        allowedDevices: [String] = ["*"],
        allowHostEscalation: Bool = false,
        expiresAt: String? = nil
    ) {
        self.npub = npub
        self.scopes = scopes
        self.allowedDevices = allowedDevices
        self.allowHostEscalation = allowHostEscalation
        self.expiresAt = expiresAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(npub, forKey: .npub)
        try container.encode(scopes, forKey: .scopes)
        try container.encode(allowedDevices, forKey: .allowedDevices)
        try container.encode(allowHostEscalation, forKey: .allowHostEscalation)
        if let expiresAt {
            try container.encode(expiresAt, forKey: .expiresAt)
        } else {
            try container.encodeNil(forKey: .expiresAt)
        }
    }

    public func hasScope(_ scope: AgentControlDelegateScope) -> Bool {
        if scopes.contains(scope) { return true }
        if scope == .read {
            return scopes.contains(.configure) || scopes.contains(.createAgent)
        }
        return false
    }

    public func permitsDevice(_ deviceNpub: String) -> Bool {
        allowedDevices.contains("*") || allowedDevices.contains(deviceNpub)
    }

    /// Fails closed: a non-nil unparseable timestamp is treated as expired.
    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        guard let date = AgentControlCrypto.parseStrictUTCSeconds(expiresAt) else { return true }
        return date <= now
    }
}

/// Owner-signed delegation policy stored in `agent_cp_accounts.delegation_policy_json`.
public struct AgentControlDelegationPolicy: Codable, Sendable, Equatable {
    public var v: Int
    public var ownerNpub: String
    public var policyRev: Int64
    public var delegates: [AgentControlDelegateRule]

    enum CodingKeys: String, CodingKey {
        case v
        case ownerNpub = "owner_npub"
        case policyRev = "policy_rev"
        case delegates
    }

    public init(v: Int = 1, ownerNpub: String, policyRev: Int64 = 1, delegates: [AgentControlDelegateRule] = []) {
        self.v = v
        self.ownerNpub = ownerNpub
        self.policyRev = policyRev
        self.delegates = delegates
    }

    /// Validates and returns a canonically sorted copy matching NStack `parseDelegationPolicy`:
    /// - delegates sorted by `npub` ASCII ascending (duplicates rejected)
    /// - scopes ordered `[read, configure, create_agent]` (present entries only; duplicates rejected)
    /// - allowed_devices sorted ASCII ascending, wildcard `"*"` alone (duplicates rejected)
    /// - expires_at `null` or strict UTC `YYYY-MM-DDTHH:mm:ssZ`
    public func normalized(expectedOwnerNpub: String? = nil) throws -> AgentControlDelegationPolicy {
        guard v == 1 else { throw AgentControlCryptoError.invalidPolicy("v must be 1") }
        guard policyRev >= 1 else { throw AgentControlCryptoError.invalidPolicy("policy_rev must be >= 1") }
        guard AgentControlBech32.isValidLowercaseNpub(ownerNpub) else {
            throw AgentControlCryptoError.invalidPolicy("owner_npub must be a valid lowercase npub")
        }
        if let expectedOwnerNpub, ownerNpub != expectedOwnerNpub {
            throw AgentControlCryptoError.invalidPolicy("owner_npub does not match expected owner")
        }
        guard delegates.count <= 100 else {
            throw AgentControlCryptoError.invalidPolicy("delegates exceeds maximum (100)")
        }

        var seenDelegates = Set<String>()
        var normalizedDelegates: [AgentControlDelegateRule] = []

        for delegate in delegates {
            guard AgentControlBech32.isValidLowercaseNpub(delegate.npub) else {
                throw AgentControlCryptoError.invalidPolicy("delegate npub is invalid")
            }
            guard delegate.npub != ownerNpub else {
                throw AgentControlCryptoError.invalidPolicy("owner cannot delegate to self")
            }
            guard seenDelegates.insert(delegate.npub).inserted else {
                throw AgentControlCryptoError.invalidPolicy("duplicate delegate npub")
            }
            guard !delegate.scopes.isEmpty else {
                throw AgentControlCryptoError.invalidPolicy("delegate scopes must be non-empty")
            }
            var seenScopes = Set<AgentControlDelegateScope>()
            for scope in delegate.scopes {
                guard seenScopes.insert(scope).inserted else {
                    throw AgentControlCryptoError.invalidPolicy("duplicate delegate scope")
                }
            }
            let orderedScopes = AgentControlDelegateScope.canonicalOrder.filter { seenScopes.contains($0) }

            guard !delegate.allowedDevices.isEmpty, delegate.allowedDevices.count <= 200 else {
                throw AgentControlCryptoError.invalidPolicy("delegate allowed_devices must be non-empty and <= 200")
            }
            var seenDevices = Set<String>()
            for dev in delegate.allowedDevices {
                guard dev == "*" || AgentControlBech32.isValidLowercaseNpub(dev) else {
                    throw AgentControlCryptoError.invalidPolicy("invalid allowed_devices entry")
                }
                guard seenDevices.insert(dev).inserted else {
                    throw AgentControlCryptoError.invalidPolicy("duplicate allowed_devices entry")
                }
            }
            if seenDevices.contains("*") && delegate.allowedDevices.count > 1 {
                throw AgentControlCryptoError.invalidPolicy("wildcard '*' in allowed_devices must appear alone")
            }
            let sortedDevices = delegate.allowedDevices.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }

            if let exp = delegate.expiresAt, AgentControlCrypto.parseStrictUTCSeconds(exp) == nil {
                throw AgentControlCryptoError.invalidPolicy("expires_at must be null or strict UTC YYYY-MM-DDTHH:mm:ssZ")
            }

            normalizedDelegates.append(AgentControlDelegateRule(
                npub: delegate.npub,
                scopes: orderedScopes,
                allowedDevices: sortedDevices,
                allowHostEscalation: delegate.allowHostEscalation,
                expiresAt: delegate.expiresAt
            ))
        }

        normalizedDelegates.sort { $0.npub.utf8.lexicographicallyPrecedes($1.npub.utf8) }
        return AgentControlDelegationPolicy(v: 1, ownerNpub: ownerNpub, policyRev: policyRev, delegates: normalizedDelegates)
    }

    public func validate(expectedOwnerNpub: String? = nil) throws {
        _ = try normalized(expectedOwnerNpub: expectedOwnerNpub)
    }

    /// Canonical UTF-8 compact JSON matching NStack `canonicalDelegationPolicyJson` (`agent-control-plane-v1` §2.3):
    /// exact top-level key order `v, owner_npub, policy_rev, delegates`;
    /// exact delegate key order `npub, scopes, allowed_devices, allow_host_escalation, expires_at`;
    /// delegates sorted by `npub` ASCII ascending, devices ASCII ascending, scopes in `read, configure, create_agent` order.
    public func canonicalJSON() throws -> String {
        let norm = try normalized()
        let encodedDelegates = norm.delegates.map { rule -> String in
            let scopesJSON = "[" + rule.scopes.map { AgentControlCrypto.quoteJSONString($0.rawValue) }.joined(separator: ",") + "]"
            let devicesJSON = "[" + rule.allowedDevices.map(AgentControlCrypto.quoteJSONString).joined(separator: ",") + "]"
            let expiresJSON = rule.expiresAt.map(AgentControlCrypto.quoteJSONString) ?? "null"
            return "{"
                + "\"npub\":\(AgentControlCrypto.quoteJSONString(rule.npub)),"
                + "\"scopes\":\(scopesJSON),"
                + "\"allowed_devices\":\(devicesJSON),"
                + "\"allow_host_escalation\":\(rule.allowHostEscalation ? "true" : "false"),"
                + "\"expires_at\":\(expiresJSON)"
                + "}"
        }.joined(separator: ",")
        return "{"
            + "\"v\":\(norm.v),"
            + "\"owner_npub\":\(AgentControlCrypto.quoteJSONString(norm.ownerNpub)),"
            + "\"policy_rev\":\(norm.policyRev),"
            + "\"delegates\":[\(encodedDelegates)]"
            + "}"
    }

    public func sha256Hex() throws -> String {
        let canonical = try canonicalJSON()
        return SyncCryptoHex.encode(Data(SHA256.hash(data: Data(canonical.utf8))))
    }

    public func signedContent() throws -> String {
        "\(AgentControlCrypto.protocolName):policy:\(try sha256Hex())"
    }

    public func proofTags() -> [[String]] {
        [
            ["protocol", AgentControlCrypto.protocolName],
            ["owner", ownerNpub],
            ["slot", "policy"],
            ["policy_rev", String(policyRev)],
        ]
    }

    public func activeDelegate(npub: String, at now: Date = Date()) -> AgentControlDelegateRule? {
        guard let rule = delegates.first(where: { $0.npub == npub }), !rule.isExpired(at: now) else {
            return nil
        }
        return rule
    }
}

/// NIP-01 Schnorr-signed proof event used for `nstack-agent-cp-v1` (kind `33362`).
/// Shared verbatim across `AmbulandoCore` and `AmbulandoLocalAgent`.
public struct AgentControlProofEvent: Codable, Sendable, Equatable {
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

    public var signerNpub: String? {
        AgentControlBech32.npub(publicKeyHex: pubkey)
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

/// Exact AAD tuple binding a ciphertext to `(owner_npub, epoch, slot_type, subject_id, rev)`.
public struct AgentControlAAD: Sendable, Equatable {
    public let ownerNpub: String
    public let epoch: Int
    public let slot: AgentControlSlot
    public let subjectId: String
    public let rev: Int64

    public init(ownerNpub: String, epoch: Int, slot: AgentControlSlot, subjectId: String, rev: Int64) throws {
        guard AgentControlBech32.isValidLowercaseNpub(ownerNpub) else {
            throw AgentControlCryptoError.invalidNpub("owner_npub")
        }
        guard epoch >= 1 else { throw AgentControlCryptoError.invalidEpoch(epoch) }
        guard rev >= 1 else { throw AgentControlCryptoError.invalidRevision(rev) }
        switch slot {
        case .device:
            guard AgentControlBech32.isValidLowercaseNpub(subjectId) else {
                throw AgentControlCryptoError.invalidSubject("device subject_id must be a lowercase npub")
            }
        case .desired, .reported:
            guard AgentControlCrypto.isLowercaseUUID(subjectId) else {
                throw AgentControlCryptoError.invalidSubject("agent subject_id must be a lowercase UUID")
            }
        }
        self.ownerNpub = ownerNpub
        self.epoch = epoch
        self.slot = slot
        self.subjectId = subjectId
        self.rev = rev
    }

    public var aadString: String {
        "\(AgentControlCrypto.protocolName)\n\(ownerNpub)\n\(epoch)\n\(slot.rawValue)\n\(subjectId):\(rev)"
    }

    public var aadData: Data { Data(aadString.utf8) }
}

/// Wire representation of `SyncEnvelope` with `Codable` conformance matching NStack's exact JSON shape.
public struct AgentControlEnvelope: Codable, Sendable, Equatable {
    public let v: Int
    public let alg: String
    public let epoch: Int
    public let nonce: String
    public let ct: String

    public init(v: Int = 1, alg: String = "A256GCM", epoch: Int, nonce: String, ct: String) {
        self.v = v
        self.alg = alg
        self.epoch = epoch
        self.nonce = nonce
        self.ct = ct
    }

    public init(_ syncEnvelope: SyncEnvelope) {
        self.init(v: 1, alg: "A256GCM", epoch: syncEnvelope.epoch, nonce: syncEnvelope.nonce, ct: syncEnvelope.ct)
    }

    public var syncEnvelope: SyncEnvelope {
        SyncEnvelope(epoch: epoch, nonce: nonce, ct: ct)
    }

    /// Canonical envelope JSON matching `canonicalEnvelopeJson` in NStack `src/crypto/sync-encryption.ts`.
    public var canonicalJSON: String {
        "{\"v\":\(v),\"alg\":\"\(alg)\",\"epoch\":\(epoch),\"nonce\":\"\(nonce)\",\"ct\":\"\(ct)\"}"
    }

    public var sha256Hex: String {
        SyncCryptoHex.encode(Data(SHA256.hash(data: Data(canonicalJSON.utf8))))
    }

    public var signedContent: String {
        "\(AgentControlCrypto.protocolName):\(sha256Hex)"
    }
}

/// Cryptographic primitives for NStack Encrypted Agent Control Plane (`nstack-agent-cp-v1`).
/// Reuses `nstack-sync-v1` AES-256-GCM envelopes, NIP-44 v2 key wraps, and NIP-01 Schnorr signatures (kind 33362).
public enum AgentControlCrypto {
    public static let protocolName = "nstack-agent-cp-v1"
    public static let keyWrapPrefix = "nstack-agent-cp-v1-key"
    public static let proofKind = 33362
    public static let maxCiphertextBytes = 256 * 1024
    public static let minWrappedKeyLength = 132
    public static let maxWrappedKeyLength = 4096

    public static func isLowercaseUUID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }

    public static func isEventIdHex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Strict UTC whole-second timestamp `YYYY-MM-DDTHH:mm:ssZ` per `agent-control-plane-v1` §2.3.
    public static func parseStrictUTCSeconds(_ value: String) -> Date? {
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#, options: .regularExpression) != nil else {
            return nil
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        guard let date = formatter.date(from: value),
              formatter.string(from: date) == value else {
            return nil
        }
        return date
    }

    public static func formatISO8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    // MARK: Key Wrap (NIP-44 v2)

    public static func wrapKeyPlaintext(ownerNpub: String, epoch: Int, key: Data) throws -> String {
        guard AgentControlBech32.isValidLowercaseNpub(ownerNpub) else {
            throw AgentControlCryptoError.invalidNpub("owner_npub")
        }
        guard epoch >= 1 else { throw AgentControlCryptoError.invalidEpoch(epoch) }
        guard key.count == 32 else { throw AgentControlCryptoError.invalidKey }
        return "\(keyWrapPrefix)\n\(ownerNpub)\n\(epoch)\n\(SyncCipher.base64url(key))"
    }

    public static func parseWrapKeyPlaintext(_ text: String, expectedOwnerNpub: String, expectedEpoch: Int) throws -> Data {
        let lines = text.components(separatedBy: "\n")
        guard lines.count == 4,
              lines[0] == keyWrapPrefix,
              lines[1] == expectedOwnerNpub,
              lines[2] == String(expectedEpoch),
              let key = SyncCipher.fromBase64url(lines[3]),
              key.count == 32 else {
            throw AgentControlCryptoError.wrapFailed
        }
        return key
    }

    /// Structural check matching NStack `assertNip44V2Payload`.
    public static func validateNip44V2Payload(_ payload: String) throws {
        guard (minWrappedKeyLength...maxWrappedKeyLength).contains(payload.utf8.count),
              payload.range(of: "^[A-Za-z0-9+/]+={0,2}$", options: .regularExpression) != nil,
              let bytes = Data(base64Encoded: payload),
              bytes.base64EncodedString() == payload,
              bytes.count >= 99,
              bytes.first == 2 else {
            throw AgentControlCryptoError.wrapFailed
        }
    }

    public static func wrapKey(
        key: Data,
        ownerNpub: String,
        epoch: Int,
        recipientNpub: String,
        wrapperSecret: Data,
        nonce: Data? = nil
    ) throws -> String {
        guard let peerHex = AgentControlBech32.publicKeyHex(npub: recipientNpub) else {
            throw AgentControlCryptoError.invalidNpub("recipient_npub")
        }
        let plain = try wrapKeyPlaintext(ownerNpub: ownerNpub, epoch: epoch, key: key)
        do {
            let conv = try NIP44.conversationKey(secret: wrapperSecret, peer: peerHex)
            return try NIP44.encryptStrict(plain, key: conv, nonce: nonce)
        } catch {
            throw AgentControlCryptoError.wrapFailed
        }
    }

    public static func unwrapKey(
        _ wrapped: String,
        ownerNpub: String,
        epoch: Int,
        wrapperNpub: String,
        recipientSecret: Data
    ) throws -> Data {
        try validateNip44V2Payload(wrapped)
        guard let peerHex = AgentControlBech32.publicKeyHex(npub: wrapperNpub) else {
            throw AgentControlCryptoError.invalidNpub("wrapper_npub")
        }
        let plain: String
        do {
            let conv = try NIP44.conversationKey(secret: recipientSecret, peer: peerHex)
            plain = try NIP44.decryptStrict(wrapped, key: conv)
        } catch {
            throw AgentControlCryptoError.wrapFailed
        }
        return try parseWrapKeyPlaintext(plain, expectedOwnerNpub: ownerNpub, expectedEpoch: epoch)
    }

    // MARK: Envelope Seal & Open (AES-256-GCM)

    public static func validateEnvelope(_ envelope: AgentControlEnvelope) throws -> (nonce: Data, ct: Data) {
        guard envelope.v == 1, envelope.alg == "A256GCM" else {
            throw AgentControlCryptoError.malformedEnvelope
        }
        guard envelope.epoch >= 1 else {
            throw AgentControlCryptoError.invalidEpoch(envelope.epoch)
        }
        guard let nonce = SyncCipher.fromBase64url(envelope.nonce), nonce.count == SyncCipher.nonceBytes,
              let ct = SyncCipher.fromBase64url(envelope.ct), ct.count >= SyncCipher.tagBytes + 1 else {
            throw AgentControlCryptoError.malformedEnvelope
        }
        guard ct.count <= maxCiphertextBytes else {
            throw AgentControlCryptoError.envelopeTooLarge
        }
        return (nonce, ct)
    }

    /// Seals plaintext with AES-256-GCM under `nstack-agent-cp-v1` AAD.
    /// `nonce` is for fixed-vector tests only; production callers pass `nil`.
    public static func seal(
        _ plaintext: Data,
        key: Data,
        aad: AgentControlAAD,
        nonce: Data? = nil
    ) throws -> AgentControlEnvelope {
        guard key.count == 32 else { throw AgentControlCryptoError.invalidKey }
        guard !plaintext.isEmpty else { throw AgentControlCryptoError.malformedEnvelope }
        let combinedCount = plaintext.count + SyncCipher.tagBytes
        guard combinedCount <= maxCiphertextBytes else { throw AgentControlCryptoError.envelopeTooLarge }
        do {
            let gcmNonce = try nonce.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: gcmNonce, authenticating: aad.aadData)
            let combined = box.ciphertext + box.tag
            return AgentControlEnvelope(
                epoch: aad.epoch,
                nonce: SyncCipher.base64url(Data(box.nonce)),
                ct: SyncCipher.base64url(combined)
            )
        } catch {
            throw AgentControlCryptoError.invalidKey
        }
    }

    public static func open(
        _ envelope: AgentControlEnvelope,
        key: Data,
        aad: AgentControlAAD
    ) throws -> Data {
        guard key.count == 32 else { throw AgentControlCryptoError.invalidKey }
        let (nonce, ct) = try validateEnvelope(envelope)
        guard envelope.epoch == aad.epoch else {
            throw AgentControlCryptoError.authenticationFailed
        }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonce),
                ciphertext: ct.dropLast(SyncCipher.tagBytes),
                tag: ct.suffix(SyncCipher.tagBytes)
            )
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad.aadData)
        } catch {
            throw AgentControlCryptoError.authenticationFailed
        }
    }

    // MARK: Kind 33362 Signed-Over-Ciphertext & Policy Proofs (Strengthened A)

    public static func slotProofTags(
        ownerNpub: String,
        slot: AgentControlSlot,
        subjectId: String,
        epoch: Int,
        rev: Int64,
        deviceNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil
    ) throws -> [[String]] {
        _ = try AgentControlAAD(ownerNpub: ownerNpub, epoch: epoch, slot: slot, subjectId: subjectId, rev: rev)
        var tags: [[String]] = [
            ["protocol", protocolName],
            ["owner", ownerNpub],
            ["slot", slot.rawValue],
            ["subject", subjectId],
            ["epoch", String(epoch)],
            ["rev", String(rev)],
        ]
        switch slot {
        case .device:
            if desiredMode != nil {
                throw AgentControlCryptoError.invalidSignature("device slot does not accept desiredMode")
            }
        case .reported:
            guard let deviceNpub, AgentControlBech32.isValidLowercaseNpub(deviceNpub) else {
                throw AgentControlCryptoError.invalidNpub("device_npub required for reported slot")
            }
            if desiredMode != nil {
                throw AgentControlCryptoError.invalidSignature("reported slot does not accept desiredMode")
            }
            tags.append(["device", deviceNpub])
        case .desired:
            guard let deviceNpub, AgentControlBech32.isValidLowercaseNpub(deviceNpub) else {
                throw AgentControlCryptoError.invalidNpub("device_npub required for desired slot")
            }
            tags.append(["device", deviceNpub])
            let mode = desiredMode ?? .standard(state: nil)
            switch mode {
            case .standard(let state):
                if state == .removed {
                    tags.append(["state", "removed"])
                }
            case .reseal(let state, let originSignerNpub, let originId):
                guard state == .active || state == .pendingOwnerApproval else {
                    throw AgentControlCryptoError.invalidSignature("reseal state must be active or pending_owner_approval")
                }
                guard AgentControlBech32.isValidLowercaseNpub(originSignerNpub) else {
                    throw AgentControlCryptoError.invalidSignature("invalid origin_signer npub")
                }
                guard isEventIdHex(originId) else {
                    throw AgentControlCryptoError.invalidSignature("origin_id must be 64 lowercase hex chars")
                }
                tags.append(["purpose", "reseal"])
                tags.append(["state", state.rawValue])
                tags.append(["origin_signer", originSignerNpub])
                tags.append(["origin_id", originId])
            case .approve(let proposalId):
                guard isEventIdHex(proposalId) else {
                    throw AgentControlCryptoError.invalidSignature("proposal_id must be 64 lowercase hex chars")
                }
                tags.append(["purpose", "approve"])
                tags.append(["proposal_id", proposalId])
            }
        }
        return tags
    }

    /// Inspects and strictly parses the exact Strengthened A tag mode from a desired proof event.
    /// Rejects missing, reordered, duplicate, or unknown tags.
    public static func parseDesiredProofMode(from event: AgentControlProofEvent) throws -> AgentControlDesiredProofMode {
        guard event.tags.count >= 7 else {
            throw AgentControlCryptoError.invalidSignature("desired proof missing base tags")
        }
        // Reject duplicate tag keys or malformed entries anywhere in the event.
        var seenKeys = Set<String>()
        for tag in event.tags {
            guard tag.count == 2, seenKeys.insert(tag[0]).inserted else {
                throw AgentControlCryptoError.invalidSignature("malformed or duplicate tag")
            }
        }
        let tail = Array(event.tags.dropFirst(7))
        switch tail.count {
        case 0:
            return .standard(state: nil)
        case 1:
            guard tail[0] == ["state", "removed"] else {
                throw AgentControlCryptoError.invalidSignature("unexpected single tail tag on desired proof")
            }
            return .standard(state: .removed)
        case 2:
            guard tail[0] == ["purpose", "approve"],
                  tail[1][0] == "proposal_id",
                  isEventIdHex(tail[1][1]) else {
                throw AgentControlCryptoError.invalidSignature("invalid approve tags on desired proof")
            }
            return .approve(proposalId: tail[1][1])
        case 4:
            guard tail[0] == ["purpose", "reseal"],
                  tail[1][0] == "state",
                  let resealState = AgentControlAgentState(rawValue: tail[1][1]),
                  resealState == .active || resealState == .pendingOwnerApproval,
                  tail[2][0] == "origin_signer",
                  AgentControlBech32.isValidLowercaseNpub(tail[2][1]),
                  tail[3][0] == "origin_id",
                  isEventIdHex(tail[3][1]) else {
                throw AgentControlCryptoError.invalidSignature("invalid reseal tags on desired proof")
            }
            return .reseal(state: resealState, originSignerNpub: tail[2][1], originId: tail[3][1])
        default:
            throw AgentControlCryptoError.invalidSignature("unexpected tag count on desired proof")
        }
    }

    public static func signProof(
        tags: [[String]],
        content: String,
        secretScalar: Data,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        auxRand: Data? = nil
    ) throws -> AgentControlProofEvent {
        let key: P256K.Schnorr.PrivateKey
        do {
            key = try P256K.Schnorr.PrivateKey(dataRepresentation: secretScalar)
        } catch {
            throw AgentControlCryptoError.invalidKey
        }
        let pubkeyHex = SyncCryptoHex.encode(Data(key.xonly.bytes))
        let id = eventId(pubkey: pubkeyHex, createdAt: createdAt, kind: proofKind, tags: tags, content: content)
        guard let idBytes = SyncCryptoHex.decode(id) else {
            throw AgentControlCryptoError.invalidSignature("event id decode failed")
        }
        var digest = Array(idBytes)
        var aux: [UInt8]
        if let auxRand {
            guard auxRand.count == 32 else { throw AgentControlCryptoError.invalidKey }
            aux = Array(auxRand)
        } else {
            aux = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &aux) == errSecSuccess else {
                throw AgentControlCryptoError.randomUnavailable
            }
        }
        defer { _ = aux.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let signature = try key.signature(message: &digest, auxiliaryRand: &aux)
        return AgentControlProofEvent(
            id: id,
            pubkey: pubkeyHex,
            created_at: createdAt,
            kind: proofKind,
            tags: tags,
            content: content,
            sig: SyncCryptoHex.encode(Data(signature.dataRepresentation))
        )
    }

    public static func signSlotProof(
        envelope: AgentControlEnvelope,
        ownerNpub: String,
        slot: AgentControlSlot,
        subjectId: String,
        rev: Int64,
        deviceNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil,
        secretScalar: Data,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        auxRand: Data? = nil
    ) throws -> AgentControlProofEvent {
        _ = try validateEnvelope(envelope)
        let tags = try slotProofTags(
            ownerNpub: ownerNpub,
            slot: slot,
            subjectId: subjectId,
            epoch: envelope.epoch,
            rev: rev,
            deviceNpub: deviceNpub,
            desiredMode: desiredMode
        )
        return try signProof(
            tags: tags,
            content: envelope.signedContent,
            secretScalar: secretScalar,
            createdAt: createdAt,
            auxRand: auxRand
        )
    }

    public static func signPolicyProof(
        policy: AgentControlDelegationPolicy,
        secretScalar: Data,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        auxRand: Data? = nil
    ) throws -> AgentControlProofEvent {
        let norm = try policy.normalized()
        let content = try norm.signedContent()
        return try signProof(
            tags: norm.proofTags(),
            content: content,
            secretScalar: secretScalar,
            createdAt: createdAt,
            auxRand: auxRand
        )
    }

    public static func verifyEventSignature(_ event: AgentControlProofEvent) -> Bool {
        let expectedId = eventId(
            pubkey: event.pubkey,
            createdAt: event.created_at,
            kind: event.kind,
            tags: event.tags,
            content: event.content
        )
        guard expectedId == event.id,
              let idBytes = SyncCryptoHex.decode(event.id),
              let sigBytes = SyncCryptoHex.decode(event.sig),
              let pubBytes = SyncCryptoHex.decode(event.pubkey),
              pubBytes.count == 32,
              let sig = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: sigBytes) else {
            return false
        }
        var digest = Array(idBytes)
        return P256K.Schnorr.XonlyKey(dataRepresentation: pubBytes).isValid(sig, for: &digest)
    }

    /// Verifies a kind `33362` slot proof with exact tag order and duplicate-key rejection,
    /// returning the verified signer's lowercase `npub`.
    @discardableResult
    public static func verifySlotProof(
        _ event: AgentControlProofEvent,
        envelope: AgentControlEnvelope,
        ownerNpub: String,
        slot: AgentControlSlot,
        subjectId: String,
        epoch: Int,
        rev: Int64,
        deviceNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil,
        expectedSignerNpub: String? = nil
    ) throws -> String {
        _ = try validateEnvelope(envelope)
        guard envelope.epoch == epoch else {
            throw AgentControlCryptoError.invalidSignature("envelope epoch mismatch")
        }
        guard event.kind == proofKind else {
            throw AgentControlCryptoError.invalidSignature("expected kind \(proofKind)")
        }
        guard verifyEventSignature(event) else {
            throw AgentControlCryptoError.invalidSignature("Schnorr signature invalid")
        }
        guard let signerNpub = event.signerNpub else {
            throw AgentControlCryptoError.invalidSignature("invalid signer pubkey")
        }
        if let expectedSignerNpub, signerNpub != expectedSignerNpub {
            throw AgentControlCryptoError.invalidSignature("signer mismatch")
        }
        guard event.content == envelope.signedContent else {
            throw AgentControlCryptoError.invalidSignature("envelope digest mismatch")
        }
        let expectedTags = try slotProofTags(
            ownerNpub: ownerNpub,
            slot: slot,
            subjectId: subjectId,
            epoch: epoch,
            rev: rev,
            deviceNpub: deviceNpub,
            desiredMode: desiredMode
        )
        guard event.tags == expectedTags else {
            throw AgentControlCryptoError.invalidSignature("proof tags mismatch")
        }
        return signerNpub
    }

    /// Verifies a `desired_origin_sig` carried alongside a rotated `purpose=reseal` desired row.
    /// Confirms valid Schnorr signature, exact kind 33362, exact base tags for `(owner, desired, agentId, deviceNpub)`,
    /// matching `originSignerNpub` and `originId`, and ensures the origin event itself is not a `reseal` or `removed`.
    public static func verifyOriginDesiredProof(
        _ originEvent: AgentControlProofEvent,
        ownerNpub: String,
        agentId: String,
        deviceNpub: String,
        expectedOriginSignerNpub: String,
        expectedOriginId: String
    ) throws {
        guard originEvent.kind == proofKind else {
            throw AgentControlCryptoError.invalidSignature("origin proof must be kind \(proofKind)")
        }
        guard verifyEventSignature(originEvent) else {
            throw AgentControlCryptoError.invalidSignature("origin proof Schnorr signature invalid")
        }
        guard originEvent.id == expectedOriginId else {
            throw AgentControlCryptoError.invalidSignature("origin_id mismatch")
        }
        guard originEvent.signerNpub == expectedOriginSignerNpub else {
            throw AgentControlCryptoError.invalidSignature("origin_signer mismatch")
        }
        guard originEvent.content.hasPrefix("\(protocolName):"),
              isEventIdHex(String(originEvent.content.dropFirst(protocolName.count + 1))) else {
            throw AgentControlCryptoError.invalidSignature("origin proof content malformed")
        }
        let mode = try parseDesiredProofMode(from: originEvent)
        switch mode {
        case .standard(let state):
            guard state != .removed else {
                throw AgentControlCryptoError.invalidSignature("origin proof cannot be removed")
            }
        case .approve:
            guard expectedOriginSignerNpub == ownerNpub else {
                throw AgentControlCryptoError.invalidSignature("approve origin proof must be owner-signed")
            }
        case .reseal:
            throw AgentControlCryptoError.invalidSignature("origin proof cannot itself be a reseal")
        }
        guard originEvent.tags.count >= 7,
              originEvent.tags[0] == ["protocol", protocolName],
              originEvent.tags[1] == ["owner", ownerNpub],
              originEvent.tags[2] == ["slot", "desired"],
              originEvent.tags[3] == ["subject", agentId],
              originEvent.tags[4][0] == "epoch", Int(originEvent.tags[4][1]).map({ $0 >= 1 }) == true,
              originEvent.tags[5][0] == "rev", Int64(originEvent.tags[5][1]).map({ $0 >= 1 }) == true,
              originEvent.tags[6] == ["device", deviceNpub] else {
            throw AgentControlCryptoError.invalidSignature("origin proof base tags mismatch")
        }
    }

    /// Verifies a kind `33362` owner-signed delegation policy proof.
    public static func verifyPolicyProof(
        _ event: AgentControlProofEvent,
        policy: AgentControlDelegationPolicy,
        expectedOwnerNpub: String
    ) throws {
        let norm = try policy.normalized(expectedOwnerNpub: expectedOwnerNpub)
        guard event.kind == proofKind else {
            throw AgentControlCryptoError.invalidSignature("expected kind \(proofKind)")
        }
        guard verifyEventSignature(event) else {
            throw AgentControlCryptoError.invalidSignature("policy Schnorr signature invalid")
        }
        guard event.signerNpub == expectedOwnerNpub else {
            throw AgentControlCryptoError.invalidSignature("policy must be signed by owner_npub")
        }
        guard event.content == (try norm.signedContent()) else {
            throw AgentControlCryptoError.invalidSignature("policy digest mismatch")
        }
        guard event.tags == norm.proofTags() else {
            throw AgentControlCryptoError.invalidSignature("policy proof tags mismatch")
        }
    }

    // MARK: NIP-01 Serialization

    public static func quoteJSONString(_ value: String) -> String {
        var out = "\""
        out.reserveCapacity(value.utf8.count + 2)
        for scalar in value.unicodeScalars {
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

    public static func eventId(pubkey: String, createdAt: Int64, kind: Int, tags: [[String]], content: String) -> String {
        let encodedTags = "[" + tags.map { tag in
            "[" + tag.map(quoteJSONString).joined(separator: ",") + "]"
        }.joined(separator: ",") + "]"
        let payload = "[0,\(quoteJSONString(pubkey)),\(createdAt),\(kind),\(encodedTags),\(quoteJSONString(content))]"
        return SyncCryptoHex.encode(Data(SHA256.hash(data: Data(payload.utf8))))
    }
}

/// Self-contained Bech32 npub helper inside `AmbulandoSyncCrypto` so both `AmbulandoCore` and `AmbulandoLocalAgent`
/// validate and convert npubs with identical strictness.
public enum AgentControlBech32 {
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
        var out: [UInt8] = []
        for c in hrp.utf8 { out.append(c >> 5) }
        out.append(0)
        for c in hrp.utf8 { out.append(c & 31) }
        return out
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int, pad: Bool) -> [UInt8]? {
        var acc = 0, bits = 0
        let maxv = (1 << to) - 1
        var out: [UInt8] = []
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
        var checksum: [UInt8] = []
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
        var values: [UInt8] = []
        for c in dataPart {
            guard let idx = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(idx))
        }
        guard polymod(hrpExpand(hrp) + values) == 1 else { return nil }
        let payload = Array(values.dropLast(6))
        guard let bytes = convertBits(payload, from: 5, to: 8, pad: false) else { return nil }
        return (hrp, Data(bytes))
    }

    public static func npub(publicKeyHex: String) -> String? {
        guard let bytes = SyncCryptoHex.decode(publicKeyHex), bytes.count == 32 else { return nil }
        return encode(hrp: "npub", data: bytes)
    }

    public static func publicKeyHex(npub: String) -> String? {
        guard let decoded = decode(npub), decoded.hrp == "npub", decoded.data.count == 32 else { return nil }
        return SyncCryptoHex.encode(decoded.data)
    }

    public static func isValidLowercaseNpub(_ value: String) -> Bool {
        value == value.lowercased() && publicKeyHex(npub: value) != nil
    }
}
