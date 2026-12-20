import XCTest
import P256K
@testable import AmbulandoCore

final class RoutineTriggerConsentTests: XCTestCase {
    let owner = AgentDefinitionsTests.id(7), delegate = AgentDefinitionsTests.id(6)
    let app = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
    let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"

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
        let v = try XCTUnwrap(AgentDefinitionsTests.vectors["consent_event"])
        let i = try XCTUnwrap(v["input"])
        let pins = try RoutineTriggerConsent.Pins(channelId: i["channelId"]!.text!, routineId: i["routineId"]!.text!, versionId: i["versionId"]!.text!,
                                                  decisionId: i["decisionId"]!.text!, bindingId: i["bindingId"]!.text!, payloadSha256: i["payloadSha256"]!.text!)
        let template = RoutineTriggerConsent.template(workspaceId: i["workspaceId"]!.text!, appNpub: i["appNpub"]!.text!,
                                                      recordId: i["recordId"]!.text!, ownerId: i["ownerId"]!.text!, pins: pins)
        XCTAssertEqual(Int64(template.kind), v["event"]?["kind"]?.number)
        XCTAssertEqual(template.content, v["event"]?["content"]?.text)
        XCTAssertEqual(template.tags, v["event"]?["tags"]?.values?.map { $0.values!.map { $0.text! } })
    }

    let pins = try! RoutineTriggerConsent.Pins(channelId: AgentDefinitionsTests.id(6), routineId: AgentDefinitionsTests.id(1),
                                               versionId: AgentDefinitionsTests.id(2), decisionId: AgentDefinitionsTests.id(3),
                                               bindingId: AgentDefinitionsTests.id(4), payloadSha256: String(repeating: "f", count: 64))

    func consent(by author: String, n: Int = 1, pins p: RoutineTriggerConsent.Pins? = nil, ownerId: String? = nil,
                 secret: [UInt8] = [UInt8](repeating: 1, count: 32), tamper: Bool = false) throws -> RoutineTriggerConsent {
        let p = p ?? pins
        let id = UUID().uuidString.lowercased()
        let o = ownerId ?? owner
        var proof = try sign(RoutineTriggerConsent.template(workspaceId: workspace, appNpub: app, recordId: id, ownerId: o, pins: p), secret: secret)
        if tamper { proof = NostrEvent(id: proof.id, pubkey: proof.pubkey, created_at: proof.created_at, kind: proof.kind,
                                       tags: proof.tags, content: proof.content + "x", sig: proof.sig) }
        var fields = try RoutineTriggerConsent.rowFields(recordId: id, ownerId: o, pins: p, proof: proof).fields!
        fields["created_by_actor_id"] = .string(author)
        fields["created_at"] = .string("2026-12-20T00:00:0\(n)Z")
        return try RoutineTriggerConsent(row: .object(fields), workspaceId: workspace, appNpub: app)
    }

    func testParsingReverifiesTheRequesterSignedEnvelope() throws {
        XCTAssertNoThrow(try consent(by: delegate))
        XCTAssertThrowsError(try consent(by: delegate, tamper: true), "tampered proof")
        // Bound to the owner column: the same proof under another owner fails.
        let id = UUID().uuidString.lowercased()
        let proof = try sign(RoutineTriggerConsent.template(workspaceId: workspace, appNpub: app, recordId: id, ownerId: owner, pins: pins),
                             secret: [UInt8](repeating: 1, count: 32))
        var fields = try RoutineTriggerConsent.rowFields(recordId: id, ownerId: AgentDefinitionsTests.id(8), pins: pins, proof: proof).fields!
        fields["created_by_actor_id"] = .string(delegate)
        fields["created_at"] = .string("t")
        XCTAssertThrowsError(try RoutineTriggerConsent(row: .object(fields), workspaceId: workspace, appNpub: app))
    }

    func testEnablesOnlyACurrentAssignmentOfAReviewedEdition() throws {
        let c = try consent(by: delegate)
        let assignment = RoutineTriggerConsent.Assignment(current: true, pins: pins, editionAuthorActorId: owner)
        XCTAssertTrue(c.enables(assignment, authority: .delegate, ownerActorId: owner))
        XCTAssertFalse(c.enables(assignment, authority: nil, ownerActorId: owner))
        XCTAssertFalse(c.enables(.init(current: false, pins: pins, editionAuthorActorId: owner), authority: .delegate, ownerActorId: owner),
                       "a consent never creates or revives an assignment")
        XCTAssertFalse(try consent(by: delegate, ownerId: AgentDefinitionsTests.id(8)).enables(assignment, authority: .delegate, ownerActorId: owner))
        let other = AgentDefinitionsTests.id(9)
        for changed in [
            try RoutineTriggerConsent.Pins(channelId: other, routineId: pins.routineId, versionId: pins.versionId, decisionId: pins.decisionId, bindingId: pins.bindingId, payloadSha256: pins.payloadSha256),
            try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: other, versionId: pins.versionId, decisionId: pins.decisionId, bindingId: pins.bindingId, payloadSha256: pins.payloadSha256),
            try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: other, decisionId: pins.decisionId, bindingId: pins.bindingId, payloadSha256: pins.payloadSha256),
            try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: pins.versionId, decisionId: other, bindingId: pins.bindingId, payloadSha256: pins.payloadSha256),
            try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: pins.versionId, decisionId: pins.decisionId, bindingId: other, payloadSha256: pins.payloadSha256),
            try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: pins.versionId, decisionId: pins.decisionId, bindingId: pins.bindingId, payloadSha256: String(repeating: "e", count: 64)),
        ] {
            XCTAssertFalse(c.enables(.init(current: true, pins: changed, editionAuthorActorId: owner), authority: .delegate, ownerActorId: owner))
        }
        XCTAssertFalse(c.enables(.init(current: true, pins: pins, editionAuthorActorId: delegate), authority: .delegate, ownerActorId: owner),
                       "no self-approval")
        XCTAssertTrue(try consent(by: owner).enables(assignment, authority: .owner, ownerActorId: owner))

        // `enabling` derives authority from owner grants and current members only.
        func grant(_ g: String, by: String) -> AgentGrant {
            AgentGrant(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: by, creatorActorId: by, createdAt: "t"),
                       granteeId: g, canRead: true, canWrite: true)
        }
        XCTAssertNil(RoutineTriggerConsent.enabling([c], assignment: assignment, ownerActorId: owner, grants: [], members: [owner, delegate]))
        XCTAssertNil(RoutineTriggerConsent.enabling([c], assignment: assignment, ownerActorId: owner, grants: [grant(delegate, by: other)],
                                                    members: [owner, delegate]), "only the owner delegates")
        XCTAssertNil(RoutineTriggerConsent.enabling([c], assignment: assignment, ownerActorId: owner, grants: [grant(delegate, by: owner)],
                                                    members: [owner]), "a former member is no delegate")
        XCTAssertEqual(RoutineTriggerConsent.enabling([c], assignment: assignment, ownerActorId: owner, grants: [grant(delegate, by: owner)],
                                                      members: [owner, delegate])?.id, c.id)
    }

    func testDeduplicatesEqualConsentsByAuthorAndExactPins() throws {
        let otherDecision = try RoutineTriggerConsent.Pins(channelId: pins.channelId, routineId: pins.routineId, versionId: pins.versionId,
                                                           decisionId: AgentDefinitionsTests.id(9), bindingId: pins.bindingId, payloadSha256: pins.payloadSha256)
        let (a, b, c, d) = (try consent(by: delegate, n: 3), try consent(by: delegate, n: 1), try consent(by: delegate, n: 2, pins: otherDecision),
                            try consent(by: owner, n: 4))
        XCTAssertEqual(RoutineTriggerConsent.dedupe([a, b, c, d]).map(\.id), [b.id, c.id, d.id])
    }
}
