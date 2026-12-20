import XCTest
import P256K
@testable import AmbulandoCore

final class RoutineTriggerConsentTests: XCTestCase {
    let owner = "11111111-1111-4111-8111-111111111111"
    let rick = "22222222-2222-4222-8222-222222222222"
    let app = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

    func vectors() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AgentDefinitions/agents-r3-vectors.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func sign(_ template: NostrEventTemplate, secret: [UInt8]) throws -> NostrEvent {
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: secret)
        let pubkey = Data(key.xonly.bytes).hex
        let id = NostrSerialization.eventId(pubkey: pubkey, template: template)
        var digest = Array(Data(hex: id)!)
        var aux = [UInt8](repeating: 7, count: 32)
        let sig = try key.signature(message: &digest, auxiliaryRand: &aux)
        return NostrEvent(id: id, pubkey: pubkey, created_at: template.createdAt, kind: template.kind, tags: template.tags,
                          content: template.content, sig: Data(sig.dataRepresentation).hex)
    }

    func testTemplateMatchesTheSharedVector() throws {
        let v = try XCTUnwrap(try vectors()["consent_event"] as? [String: Any])
        let input = try XCTUnwrap(v["input"] as? [String: String])
        let event = try XCTUnwrap(v["event"] as? [String: Any])
        let pins = try RoutineTriggerConsent.Pins(channelId: input["channelId"]!, routineId: input["routineId"]!, versionId: input["versionId"]!,
                                                  decisionId: input["decisionId"]!, bindingId: input["bindingId"]!, payloadSha256: input["payloadSha256"]!)
        let template = RoutineTriggerConsent.template(workspaceId: input["workspaceId"]!, appNpub: input["appNpub"]!, recordId: input["recordId"]!, pins: pins)
        XCTAssertEqual(template.kind, event["kind"] as? Int)
        XCTAssertEqual(template.content, event["content"] as? String)
        XCTAssertEqual(template.tags, event["tags"] as? [[String]])
    }

    func testOnlyOwnerOrDelegateConsentForTheExactAssignmentAuthorises() throws {
        let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
        let pins = try RoutineTriggerConsent.Pins(channelId: "0617d526-88dc-4dc2-9876-08349ab60eca", routineId: "33333333-3333-4333-8333-333333333333",
                                                  versionId: "44444444-4444-4444-8444-444444444444", decisionId: "55555555-5555-4555-8555-555555555555",
                                                  bindingId: "66666666-6666-4666-8666-666666666666", payloadSha256: String(repeating: "a", count: 64))
        let ownerKey = [UInt8](repeating: 1, count: 32), rickKey = [UInt8](repeating: 2, count: 32)
        func row(_ secret: [UInt8], by creator: String, pins p: RoutineTriggerConsent.Pins = pins, tamper: Bool = false) throws -> CoreJSON {
            let id = UUID().uuidString.lowercased()
            var proof = try sign(RoutineTriggerConsent.template(workspaceId: workspace, appNpub: app, recordId: id, pins: p), secret: secret)
            if tamper { proof = NostrEvent(id: proof.id, pubkey: proof.pubkey, created_at: proof.created_at, kind: proof.kind,
                                           tags: proof.tags, content: proof.content + "x", sig: proof.sig) }
            var fields = try RoutineTriggerConsent.rowFields(recordId: id, pins: p, proof: proof).fields!
            fields["container_id"] = .string(p.channelId)
            fields["created_by_actor_id"] = .string(creator)
            return .object(fields)
        }
        let npubs = [owner: NostrKeys.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: ownerKey).xonly.bytes).hex)!,
                     rick: NostrKeys.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: rickKey).xonly.bytes).hex)!]
        let parse = { (r: CoreJSON) in try RoutineTriggerConsent(row: r, workspaceId: workspace, appNpub: self.app) }
        XCTAssertThrowsError(try parse(try row(ownerKey, by: owner, tamper: true)), "tampered proof")
        let ownerConsent = try parse(try row(ownerKey, by: owner))
        let rickConsent = try parse(try row(rickKey, by: rick))
        let delegation = try AgentDelegation(row: .object(["id": .string(UUID().uuidString.lowercased()), "grantee_id": .string(rick),
                                                           "created_by_actor_id": .string(owner)]))
        func authorising(_ c: [RoutineTriggerConsent], _ d: [AgentDelegation] = [], pins p: RoutineTriggerConsent.Pins = pins) -> String? {
            RoutineTriggerConsent.authorising(c, pins: p, ownerActorId: owner, delegations: d, npub: { npubs[$0] })?.creatorActorId
        }
        XCTAssertEqual(authorising([ownerConsent]), owner)
        XCTAssertNil(authorising([rickConsent]), "no delegation")
        XCTAssertEqual(authorising([rickConsent], [delegation]), rick)
        let otherDecision = try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: pins.versionId,
                                                           decisionId: "77777777-7777-4777-8777-777777777777", bindingId: pins.bindingId, payloadSha256: pins.payloadSha256)
        XCTAssertNil(authorising([ownerConsent], pins: otherDecision), "a consent covers only its exact assignment")
        // A row attributed to Rick but signed with another key is refused.
        let mislabelled = try parse(try row(ownerKey, by: rick))
        XCTAssertNil(authorising([mislabelled], [delegation]))
    }
}
