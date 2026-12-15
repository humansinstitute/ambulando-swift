import Foundation

/// Trusted inputs from an independently verified binding and approved edition.
/// No inference from chat, the foreground workspace or a run row.
struct RoutineAuthority: Equatable {
    let origin, service, workspace, app, channel: String
    let owner, executor, installation: String
    let routine, binding, decision, edition, grant, snapshot: String

    enum Head: Equatable {
        case ready(previous: String)
        case leased(previous: String, occurrence: String, expires: Int64)
        case cancelled, revoked
    }
}

enum RoutineOperation {
    case claim, renew, complete(resultSHA256: String)
}

struct InstallationChallenge {
    let commitment: String
    let timestamp: Int64
}

/// No production conformer until independently verified non-exporting custody exists.
protocol InstallationProver {
    associatedtype Proof
    func prove(_ challenge: InstallationChallenge) throws -> Proof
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
    private var spent = false

    private init(scope: RoutineAuthority, head: RoutineAuthority.Head) {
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
        installation: P, executor: (NostrEventTemplate) throws -> NostrEvent,
        currentHead: () throws -> RoutineAuthority.Head,
        now: () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) throws -> RoutineAuthorization where P.Proof == NostrEvent {
        try Task.checkCancellation()
        guard !spent, requested == scope, try currentHead() == head else { throw Failure.denied }
        spent = true
        let s = scope
        let stamp = now()
        guard let origin = URL(string: s.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == s.origin,
              let url = URL(string: "\(s.origin)/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution"),
              [s.service, s.app, s.owner, s.executor].allSatisfy({ value in
                  NostrKeys.publicKeyHex(npub: value).flatMap(NostrKeys.npub(publicKeyHex:)) == value
              }),
              s.owner != s.executor, Self.digest(s.installation), Self.digest(s.snapshot),
              let device = NostrKeys.npub(publicKeyHex: s.installation),
              ![s.executor, s.owner, s.service, s.app].contains(device)
        else { throw Failure.denied }

        var intent = ["channel_id": s.channel, "subject_field": "routine_id", "subject_id": s.routine,
                      "family": "routine_decisions", "binding_id": s.binding, "decision_id": s.decision,
                      "version_id": s.edition, "grant_id": s.grant, "payload_sha256": s.snapshot,
                      "occurrence_id": occurrence]
        switch (operation, head) {
        case (.claim, .ready(let previous)):
            intent["action"] = "claim"
            intent["previous_id"] = previous
        case (.renew, .leased(let previous, let active, _)),
             (.complete, .leased(let previous, let active, _)):
            guard active == occurrence else { throw Failure.denied }
            intent["previous_id"] = previous
            if case let .complete(result) = operation {
                guard Self.digest(result) else { throw Failure.denied }
                intent["action"] = "complete"
                intent["result_sha256"] = result
            } else {
                intent["action"] = "renew"
            }
        default: throw Failure.denied
        }
        guard isLowercaseUUID(s.workspace),
              intent.allSatisfy({ !$0.key.hasSuffix("_id") || isLowercaseUUID($0.value) })
        else { throw Failure.denied }

        func recheck() throws {
            try Task.checkCancellation()
            let time = now()
            guard stamp > 0, time >= stamp, time - stamp < 60, try currentHead() == head else {
                throw Failure.denied
            }
            if case let .leased(_, _, expires) = head, time >= expires { throw Failure.denied }
        }
        try recheck()
        // All keys and values are restricted ASCII. Tower sorts object keys
        // lexically, whereas Foundation sortedKeys may use numeric ordering.
        let fields = intent.keys.sorted().map { "\"\($0)\":\"\(intent[$0]!)\"" }.joined(separator: ",")
        let domain = ["nstack.execution.v1", s.service, s.workspace, s.app, s.executor]
        let prefix = domain.map { "\"\($0)\"" }.joined(separator: ",")
        let commitment = SHA256Hex.of("[\(prefix),{\(fields)}]")
        let proof = try installation.prove(.init(commitment: commitment, timestamp: stamp))
        guard proof.pubkey == s.installation, proof.created_at == stamp, proof.kind == 27236,
              proof.tags.isEmpty, proof.content == commitment, NostrSerialization.verify(proof)
        else { throw Failure.denied }

        let body = try JSONSerialization.data(withJSONObject: ["intent": intent, "proof": proof.jsonObject],
                                              options: [.sortedKeys, .withoutEscapingSlashes])
        let tags = [["u", url.absoluteString], ["method", "POST"], ["payload", SHA256Hex.of(body)]]
        try recheck()
        let actor = try executor(.init(kind: 27235, tags: tags, content: "", createdAt: stamp))
        guard actor.pubkey == NostrKeys.publicKeyHex(npub: s.executor), actor.kind == 27235,
              actor.created_at == stamp, actor.content.isEmpty, actor.tags == tags,
              NostrSerialization.verify(actor) else { throw Failure.denied }
        try recheck()
        return try .init(url: url, body: body, authorization: "Nostr " + JSONEncoder().encode(actor).base64EncodedString())
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
