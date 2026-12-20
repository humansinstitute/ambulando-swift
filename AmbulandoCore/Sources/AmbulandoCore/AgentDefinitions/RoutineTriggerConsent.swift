import Foundation

/// Phase 3: a signed consent that one execution assignment's triggers run without a separate local enable.
/// Distinct from edition review (`routine_decisions`); every existing execution check still applies afterwards.
public struct RoutineTriggerConsent: Sendable, Equatable {
    public static let consent = "ambulando.routine-trigger-consent.v1"
    public static let kind = 33358

    /// The exact assignment a consent may cover.
    public struct Pins: Sendable, Equatable {
        public let channelId, routineId, versionId, decisionId, bindingId, payloadSha256: String

        public init(channelId: String, routineId: String, versionId: String, decisionId: String, bindingId: String, payloadSha256: String) throws {
            guard [channelId, routineId, versionId, decisionId, bindingId].allSatisfy({ AgentDefinitions.lowerUUID(.string($0)) != nil }),
                  payloadSha256.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw FreshCoreError("routine_consent_invalid") }
            self.channelId = channelId
            self.routineId = routineId
            self.versionId = versionId
            self.decisionId = decisionId
            self.bindingId = bindingId
            self.payloadSha256 = payloadSha256
        }
    }

    public let id: String
    public let pins: Pins
    public let proof: NostrEvent
    public let creatorActorId: String

    /// The event the author signs; tags match the manifest's `signed_envelopes` binding in order.
    public static func template(workspaceId: String, appNpub: String, recordId: String, pins: Pins,
                                createdAt: Int = Int(Date().timeIntervalSince1970)) -> NostrEventTemplate {
        NostrEventTemplate(kind: kind, tags: [
            ["workspace", workspaceId.lowercased()], ["app", appNpub], ["record", recordId.lowercased()],
            ["channel", pins.channelId], ["routine", pins.routineId], ["version", pins.versionId],
            ["decision", pins.decisionId], ["binding", pins.bindingId], ["sha", pins.payloadSha256],
        ], content: consent, createdAt: createdAt)
    }

    /// Insert fields for `routine_trigger_consents`.
    public static func rowFields(recordId: String, pins: Pins, proof: NostrEvent) throws -> CoreJSON {
        let event = try JSONSerialization.data(withJSONObject: proof.jsonObject, options: [.sortedKeys, .withoutEscapingSlashes])
        return .object(["id": .string(recordId), "routine_id": .string(pins.routineId), "version_id": .string(pins.versionId),
                        "decision_id": .string(pins.decisionId), "binding_id": .string(pins.bindingId),
                        "payload_sha256": .string(pins.payloadSha256), "consent": .string(consent),
                        "proof": .string(String(decoding: event, as: UTF8.self))])
    }

    /// Parses a row and re-verifies the envelope locally: signature, kind, content and every bound tag.
    public init(row: CoreJSON, workspaceId: String, appNpub: String) throws {
        guard row["deleted_at"] == nil || row["deleted_at"] == .null,
              let id = AgentDefinitions.lowerUUID(row["id"]), let channel = AgentDefinitions.lowerUUID(row["container_id"]),
              let creator = AgentDefinitions.lowerUUID(row["created_by_actor_id"]),
              let routine = row["routine_id"]?.text, let version = row["version_id"]?.text, let decision = row["decision_id"]?.text,
              let binding = row["binding_id"]?.text, let sha = row["payload_sha256"]?.text,
              row["consent"]?.text == Self.consent, let raw = row["proof"]?.text,
              let event = try? JSONDecoder().decode(NostrEvent.self, from: Data(raw.utf8)) else {
            throw FreshCoreError("routine_consent_invalid")
        }
        let pins = try Pins(channelId: channel, routineId: routine, versionId: version, decisionId: decision, bindingId: binding, payloadSha256: sha)
        let expected = Self.template(workspaceId: workspaceId, appNpub: appNpub, recordId: id, pins: pins, createdAt: event.created_at)
        guard event.kind == Self.kind, event.content == Self.consent, event.tags == expected.tags,
              SignatureVerifier.verify(event) else { throw FreshCoreError("routine_consent_invalid") }
        self.id = id
        self.pins = pins
        proof = event
        creatorActorId = creator
    }

    /// The consent that lets this assignment run without a local enable, if any: exact pins, and a signer who is the
    /// workspace owner or a grantee of an owner-created live delegation in the same channel. `npub(actorId)` maps the row
    /// author to the key that must have signed the proof.
    public static func authorising(_ consents: [RoutineTriggerConsent], pins: Pins, ownerActorId: String,
                                   delegations: [AgentDelegation], npub: (String) -> String?) -> RoutineTriggerConsent? {
        let delegates = Set(delegations.filter { $0.creatorActorId == ownerActorId }.map(\.granteeActorId))
        return consents.first { consent in
            consent.pins == pins
                && (consent.creatorActorId == ownerActorId || delegates.contains(consent.creatorActorId))
                && npub(consent.creatorActorId).flatMap(NostrKeys.publicKeyHex(npub:)) == consent.proof.pubkey
        }
    }
}
