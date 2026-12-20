#if os(macOS)
import Foundation
import XCTest
@testable import AmbulandoCore

/// The editor's App Data writes over a stub transport: grant and revoke rows, and the requester-signed trigger consent,
/// written once per exact assignment and never re-signed when an equal consent exists. No network, no keychain.
final class MacRemoteAgentEditorTablesTests: XCTestCase {
    func testGrantRowsCarryOnlyTheGranteeAndFlagsAndRevokeDeletesAtTheReadVersion() async throws {
        let server = AgentWorkspaceTablesTests.Server()
        let store = try await AgentWorkspaceTablesTests().store(server)
        let grantee = AgentDefinitionsTests.id(5)
        try await store.insertGrant(granteeId: grantee.uppercased())
        try await store.deleteGrant(rowId: AgentDefinitionsTests.id(6))
        let writes = server.lock.withLock { server.writes }
        XCTAssertEqual(writes.map(\.0), ["POST", "DELETE"])
        XCTAssertEqual(writes.map(\.1), ["agent_grants", "agent_grants"])
        XCTAssertEqual(writes[0].2["data"], .object(["grantee_id": .string(grantee), "can_read": .bool(true), "can_write": .bool(true)]))
        XCTAssertEqual(writes[0].2["expected_row_version"]?.text, "0")
        XCTAssertEqual(writes[1].2["expected_row_version"]?.text, "3")
    }

    func testConsentIsSignedByTheRequesterOnceForAnExactAssignment() async throws {
        let server = AgentWorkspaceTablesTests.Server()
        let store = try await AgentWorkspaceTablesTests().store(server)
        let identity = try await makeIdentity()
        let owner = AgentDefinitionsTests.id(7), me = AgentDefinitionsTests.id(7)
        let pins = try RoutineTriggerConsent.Pins(channelId: AgentDefinitionsTests.id(1), routineId: AgentDefinitionsTests.id(2),
                                                  versionId: AgentDefinitionsTests.id(3), decisionId: AgentDefinitionsTests.id(4),
                                                  bindingId: AgentDefinitionsTests.id(5), payloadSha256: String(repeating: "a", count: 64))
        let signed = Counter()
        let sign: @Sendable (NostrEventTemplate) async throws -> NostrEvent = { template in
            await signed.bump()
            return try await identity.sign(template)
        }
        let wrote = try await store.writeConsent(pins, ownerActorId: owner, selfActorId: me, sign: sign)
        XCTAssertTrue(wrote)
        let writes = server.lock.withLock { server.writes }
        XCTAssertEqual(writes.map(\.1), ["routine_trigger_consents"])
        let data = try XCTUnwrap(writes.first?.2["data"]?.fields)
        XCTAssertNil(data["id"])
        XCTAssertEqual(data["decision_id"]?.text, pins.decisionId)
        XCTAssertEqual(data["binding_id"]?.text, pins.bindingId)
        XCTAssertEqual(data["owner_id"]?.text, owner)

        // The stored row re-verifies as a consent by its signer; the same assignment is not signed again.
        let proof = try JSONDecoder().decode(NostrEvent.self, from: Data(try XCTUnwrap(data["proof"]?.text).utf8))
        let recordId = try XCTUnwrap(proof.tags.first { $0.first == "record" }?.last)
        XCTAssertEqual(proof.pubkey, TestKeys.pubkeyHex, "signed by the requester")
        var row = data
        row["id"] = .string(recordId)
        row["created_by_actor_id"] = .string(me)
        row["created_at"] = .string("2026-12-21T00:00:01Z")
        let parsed = try RoutineTriggerConsent(row: .object(row), workspaceId: Fixtures.workspaceId, appNpub: store.appNpub)
        XCTAssertEqual(parsed.pins, pins)
        server.lock.withLock { server.rows["routine_trigger_consents"] = [.object(row)] }
        let again = try await store.writeConsent(pins, ownerActorId: owner, selfActorId: me, sign: sign)
        XCTAssertFalse(again)
        let count = await signed.value
        XCTAssertEqual(count, 1, "dedupe happens before signing")
        XCTAssertEqual(server.lock.withLock { server.writes.count }, 1)
    }

    actor Counter {
        var value = 0
        func bump() { value += 1 }
    }
}
#endif
