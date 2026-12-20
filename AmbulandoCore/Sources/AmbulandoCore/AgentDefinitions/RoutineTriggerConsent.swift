import Foundation

/// Phase 3: a consent, signed by its requester, that replaces the local enable of one existing execution assignment
/// (`routine_trigger_consents`). It is never an approval, an assignment or a proxy: edition review (`routine_decisions`,
/// human-only assign) and every existing execution check are unchanged, and nobody signs on anyone else's behalf.
public struct RoutineTriggerConsent: Sendable, Equatable {
    public static let consent = "ambulando.routine-trigger-consent.v1"
    public static let kind = 33358

    /// The exact assignment a consent covers. The pinned digest fixes the reviewed edition and so its approved triggers.
    public struct Pins: Sendable, Equatable, Hashable {
        public let channelId, routineId, versionId, decisionId, bindingId, payloadSha256: String

        public init(channelId: String, routineId: String, versionId: String, decisionId: String, bindingId: String, payloadSha256: String) throws {
            let ids = [channelId, routineId, versionId, decisionId, bindingId].map { $0.lowercased() }
            guard ids.allSatisfy({ AgentDefinitions.lowerUUID(.string($0)) != nil }),
                  payloadSha256.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw FreshCoreError("routine_consent_invalid") }
            self.channelId = ids[0]
            self.routineId = ids[1]
            self.versionId = ids[2]
            self.decisionId = ids[3]
            self.bindingId = ids[4]
            self.payloadSha256 = payloadSha256
        }
    }

    public let meta: AgentRowMeta
    public var id: String { meta.id }
    public let pins: Pins
    public let proof: NostrEvent

    /// `consentEvent`: exact kind, content and tags, matching the manifest's `signed_envelopes` binding in order.
    public static func template(workspaceId: String, appNpub: String, recordId: String, ownerId: String, pins: Pins,
                                createdAt: Int = Int(Date().timeIntervalSince1970)) -> NostrEventTemplate {
        NostrEventTemplate(kind: kind, tags: [
            ["workspace", workspaceId.lowercased()], ["app", appNpub], ["record", recordId.lowercased()],
            ["owner", ownerId.lowercased()], ["channel", pins.channelId], ["routine", pins.routineId],
            ["version", pins.versionId], ["decision", pins.decisionId], ["binding", pins.bindingId], ["sha", pins.payloadSha256],
        ], content: consent, createdAt: createdAt)
    }

    /// Insert fields; the requester is the row's NIP-98 author and signed `proof` itself.
    public static func rowFields(recordId: String, ownerId: String, pins: Pins, proof: NostrEvent) throws -> CoreJSON {
        let event = try JSONSerialization.data(withJSONObject: proof.jsonObject, options: [.sortedKeys, .withoutEscapingSlashes])
        return .object(["id": .string(recordId.lowercased()), "owner_id": .string(ownerId.lowercased()),
                        "channel_id": .string(pins.channelId), "routine_id": .string(pins.routineId),
                        "version_id": .string(pins.versionId), "decision_id": .string(pins.decisionId),
                        "binding_id": .string(pins.bindingId), "payload_sha256": .string(pins.payloadSha256),
                        "consent": .string(consent), "proof": .string(String(decoding: event, as: UTF8.self))])
    }

    /// Parses a row and re-verifies the envelope (NStack verified it on write): signature, kind, content and every tag.
    public init(row: CoreJSON, workspaceId: String, appNpub: String) throws {
        let invalid = FreshCoreError("routine_consent_invalid")
        let meta = try AgentRowMeta(row)
        guard let channel = row["channel_id"]?.text, let routine = row["routine_id"]?.text, let version = row["version_id"]?.text,
              let decision = row["decision_id"]?.text, let binding = row["binding_id"]?.text, let sha = row["payload_sha256"]?.text,
              row["consent"]?.text == Self.consent, let raw = row["proof"]?.text,
              let event = try? JSONDecoder().decode(NostrEvent.self, from: Data(raw.utf8)) else { throw invalid }
        let pins = try Pins(channelId: channel, routineId: routine, versionId: version, decisionId: decision, bindingId: binding, payloadSha256: sha)
        let expected = Self.template(workspaceId: workspaceId, appNpub: appNpub, recordId: meta.id, ownerId: meta.ownerId,
                                     pins: pins, createdAt: event.created_at)
        guard event.kind == Self.kind, event.content == Self.consent, event.tags == expected.tags,
              SignatureVerifier.verify(event) else { throw invalid }
        self.meta = meta
        self.pins = pins
        proof = event
    }

    /// What the assigned host reads from the execution ledger head and the reviewed edition.
    public struct Assignment: Sendable, Equatable {
        public let current: Bool
        public let pins: Pins
        public let editionAuthorActorId: String
        public init(current: Bool, pins: Pins, editionAuthorActorId: String) {
            self.current = current
            self.pins = pins
            self.editionAuthorActorId = editionAuthorActorId.lowercased()
        }
    }

    /// `consentEnables`: whether this consent replaces the local enable of `assignment`. `authority` must come from
    /// `ownerDelegates` with current members. A delegate's consent never activates an edition the delegate wrote.
    public func enables(_ assignment: Assignment, authority: AgentAuthority?, ownerActorId: String) -> Bool {
        guard let authority, meta.ownerId == ownerActorId.lowercased(), assignment.current else { return false }
        if authority == .delegate && meta.creatorActorId == assignment.editionAuthorActorId { return false }
        return pins == assignment.pins
    }

    /// `dedupeConsents`: one consent per owner, author and exact pins, the earliest by server time then id.
    public static func dedupe(_ consents: [RoutineTriggerConsent]) -> [RoutineTriggerConsent] {
        dedupe(consents, meta: \.meta, pins: \.pins)
    }

    /// The same rule over any consent-shaped value (the shared `consent_dedup` vectors carry no signed proof).
    static func dedupe<T>(_ consents: [T], meta: (T) -> AgentRowMeta, pins: (T) -> Pins) -> [T] {
        var seen = Set<String>(), result: [T] = []
        for c in consents.sorted(by: { a, b in
            let (x, y) = (meta(a), meta(b))
            return x.createdAt != y.createdAt ? x.createdAt < y.createdAt : x.id < y.id
        }) {
            let (m, p) = (meta(c), pins(c))
            let key = [m.ownerId, m.creatorActorId, p.channelId, p.routineId, p.versionId, p.decisionId, p.bindingId,
                       p.payloadSha256].joined(separator: "|")
            if seen.insert(key).inserted { result.append(c) }
        }
        return result
    }

    /// The consent that lets the host, as the assigned executor, skip the local enable for this assignment, if any.
    public static func enabling(_ consents: [RoutineTriggerConsent], assignment: Assignment, ownerActorId: String,
                                grants: [AgentGrant], members: Set<String>) -> RoutineTriggerConsent? {
        let delegates = AgentDefinitions.ownerDelegates(grants, ownerActorId: ownerActorId, members: members)
        return dedupe(consents).first { c in
            c.enables(assignment, authority: AgentDefinitions.authorAuthority(c.meta.creatorActorId, ownerActorId: ownerActorId,
                                                                              delegates: delegates), ownerActorId: ownerActorId)
        }
    }
}
