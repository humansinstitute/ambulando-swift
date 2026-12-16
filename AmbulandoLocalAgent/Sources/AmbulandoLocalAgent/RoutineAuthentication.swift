import CryptoKit
import Foundation

/// Trusted inputs from an independently verified binding and approved edition.
/// No inference from chat, the foreground workspace or a run row.
struct RoutineAuthority: Codable, Equatable {
    let origin, service, workspace, app, channel: String
    let owner, executor, installation, suite, fingerprint: String
    let routine, binding, decision, edition, grant, snapshot: String

    // Absent in pre-workspace schedules. Never infer this from a failed request.
    var workspaceDevice: Bool? = nil

    enum Head: Equatable {
        case ready(previous: String)
        case leased(previous: String, occurrence: String, expires: Int64)
        case cancelled, revoked
    }
}

enum RoutineOperation: Equatable {
    case claim, renew, complete(resultSHA256: String)
    case publishPrepared(resultSHA256: String, object: String, size: Int64, preparedID: String, previousID: String)
    case publish(resultSHA256: String, object: String, size: Int64)
}

/// Supplied independently by the trusted helper, never by a worker request.
struct RoutineConsent: Equatable {
    let scope: RoutineAuthority
    let operation: RoutineOperation
    let occurrence: String
}

struct RoutineAuthorization {
    let url: URL
    let body: Data
    let authorization: String
}

/// One attempt per verified ledger head. Tower remains authoritative across
/// restarts and competing callers. Never retry a saved authorization.
final class RoutineAuthentication {
    enum Failure: Error { case denied }
    private let scope: RoutineAuthority
    private let head: RoutineAuthority.Head
    private let attemptLock = NSLock()
    private var consumed = false

    init(scope: RoutineAuthority, head: RoutineAuthority.Head) {
        self.scope = scope
        self.head = head
    }

    #if DEBUG
    static func offline(scope: RoutineAuthority, head: RoutineAuthority.Head) -> RoutineAuthentication {
        RoutineAuthentication(scope: scope, head: head)
    }
    #endif

    func authorize<P: InstallationProver>(
        _ operation: RoutineOperation, occurrence: String, requested: RoutineAuthority,
        inline: Data? = nil, installation: P, executor: (NostrEventTemplate) throws -> NostrEvent,
        consent: () throws -> RoutineConsent?, currentHead: () throws -> RoutineAuthority.Head,
        now: () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) throws -> RoutineAuthorization {
        try Task.checkCancellation()
        guard attemptLock.withLock({
            defer { consumed = true }
            return !consumed
        }), requested == scope, try currentHead() == head else { throw Failure.denied }
        let s = scope
        let stamp = now()
        guard let origin = URL(string: s.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == s.origin,
              let url = URL(string: "\(s.origin)/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution"),
              [s.service, s.app, s.owner, s.executor].allSatisfy({ value in
                  NostrKeys.publicKeyHex(npub: value).flatMap(NostrKeys.npub(publicKeyHex:)) == value
              }),
              s.owner != s.executor, Self.digest(s.snapshot),
              let point = Data(hexString: s.installation), point.hexString == s.installation,
              SHA256Hex.of(point) == s.fingerprint else { throw Failure.denied }
        let machine = installation as? RoutineMachine
        if let machine {
            guard s.suite == RoutineMachine.suite, machine.publicKey == s.installation else { throw Failure.denied }
        } else {
            guard s.suite == InstallationChallenge.suite, point.count == 65, point.first == 4,
                  (try? P256.Signing.PublicKey(x963Representation: point)) != nil else { throw Failure.denied }
        }

        var size: Int64?
        var intent = ["channel_id": s.channel, "subject_field": "routine_id", "subject_id": s.routine,
                      "family": "routine_decisions", "binding_id": s.binding, "decision_id": s.decision,
                      "version_id": s.edition, "grant_id": s.grant, "payload_sha256": s.snapshot,
                      "occurrence_id": occurrence]
        switch (operation, head) {
        case (.claim, .ready(let previous)):
            intent["action"] = "claim"
            intent["previous_id"] = previous
        case (.renew, .leased(let previous, let active, _)),
             (.complete, .leased(let previous, let active, _)),
             (.publishPrepared, .leased(let previous, let active, _)),
             (.publish, .leased(let previous, let active, _)):
            guard active == occurrence else { throw Failure.denied }
            intent["previous_id"] = previous
            switch operation {
            case .complete(let result):
                guard Self.digest(result) else { throw Failure.denied }
                intent["action"] = "complete"
                intent["result_sha256"] = result
            case let .publish(result, object, bytes),
                 let .publishPrepared(result, object, bytes, _, _):
                guard Self.digest(result), (8388609...9007199254740991).contains(bytes) else {
                    throw Failure.denied
                }
                intent["action"] = "complete"
                intent["result_sha256"] = result
                intent["object_id"] = object
                size = bytes
                if case let .publishPrepared(_, _, _, prepared, expectedHead) = operation {
                    guard previous == expectedHead else { throw Failure.denied }
                    intent["prepared_id"] = prepared
                }
            case .renew: intent["action"] = "renew"
            case .claim: throw Failure.denied
            }
        default: throw Failure.denied
        }
        func canonicalID(_ value: String) -> Bool {
            value.utf8.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
        }
        guard canonicalID(s.workspace),
              intent.allSatisfy({ !$0.key.hasSuffix("_id") || canonicalID($0.value) })
        else { throw Failure.denied }

        func recheck() throws {
            try Task.checkCancellation()
            guard try consent() == RoutineConsent(scope: s, operation: operation, occurrence: occurrence),
                  try currentHead() == head else { throw Failure.denied }
            try Task.checkCancellation()
            let time = now()
            guard stamp > 0, time >= stamp, time - stamp <= 60 else {
                throw Failure.denied
            }
            if case let .leased(_, _, expires) = head, time >= expires { throw Failure.denied }
        }
        try recheck()
        let proof: RoutineObject
        if let machine {
            guard size == nil else { throw Failure.denied }
            if s.workspaceDevice == true {
                proof = try machine.transitionProof(scope: s, intent: intent, timestamp: stamp)
            } else {
                proof = try machine.proof(service: s.service, workspace: s.workspace, app: s.app,
                    signer: s.executor, intent: intent, timestamp: stamp)
            }
        } else {
            let key = try P256.Signing.PublicKey(x963Representation: point)
            var random = SystemRandomNumberGenerator()
            let nonce = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            let challenge = try InstallationChallenge(scope: s, timestamp: stamp, nonce: nonce, intent: intent, size: size)
            proof = try challenge.proof(der: installation.prove(challenge, recheck: recheck), key: key)
        }
        var payload: [String: Any] = intent
        var envelope: [String: Any] = ["proof": proof]
        let endpoint: URL
        if let size {
            payload["size_bytes"] = size
            envelope["action"] = "complete"
            endpoint = url.appendingPathComponent("storage")
        } else {
            endpoint = url
        }
        if let inline {
            guard case .complete(let digest) = operation, inline.count <= 65536,
                  let value = try JSONSerialization.jsonObject(with: inline) as? RoutineObject,
                  Data(try routineJSON(value).utf8) == inline, SHA256Hex.of(inline) == digest
            else { throw Failure.denied }
            envelope["result"] = value
        }
        envelope["intent"] = payload
        let body = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        let tags = [["u", endpoint.absoluteString], ["method", "POST"], ["payload", SHA256Hex.of(body)]]
        try recheck()
        if s.workspaceDevice == true {
            guard machine != nil, size == nil else { throw Failure.denied }
            return .init(url: endpoint, body: body, authorization: "")
        }
        let actor = try executor(.init(kind: 27235, tags: tags, content: "", createdAt: stamp))
        guard actor.pubkey == NostrKeys.publicKeyHex(npub: s.executor), actor.kind == 27235,
              actor.created_at == stamp, actor.content.isEmpty, actor.tags == tags,
              NostrSerialization.verify(actor) else { throw Failure.denied }
        try recheck()
        return try .init(url: endpoint, body: body, authorization: "Nostr " + JSONEncoder().encode(actor).base64EncodedString())
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
