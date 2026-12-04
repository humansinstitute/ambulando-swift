import Foundation
import XCTest
@testable import AmbulandoCore

final class FreshCoreProofTests: XCTestCase {
    func testFreshCommentAgentMentionFailsExplicitlyWhilePersonMentionsRemainSupported() throws {
        let person = "Hello @[Person](mention:person:" + TestKeys.npub + ")"
        XCTAssertEqual(try CoreAuthoredComment.mentions(person).first?["type"]?.text, "person")
        let agent = "Run @[Agent](mention:agent:" + TestKeys.npub + ")"
        XCTAssertThrowsError(try CoreAuthoredComment.mentions(agent)) { error in
            XCTAssertEqual((error as? FreshCoreError)?.code, "agent_comment_execution_unavailable")
            XCTAssertTrue(error.localizedDescription.contains("unavailable"))
        }
    }
    func testRawEnrollmentPlanPreservesOrderingEscapesAndRejectsDuplicateKeys() throws {
        let plan = Data(#"{"z":[{"body":"quote\" brace} and slash/"}],"a":1}"#.utf8)
        var response = Data("{\"plan\":".utf8); response.append(plan); response.append(Data(",\"planSha256\":\"test\"}".utf8))
        XCTAssertEqual(try CoreRawJSON.member("plan", in: response), plan)
        XCTAssertNotEqual(try CoreJSON.parse(plan).canonicalData(), plan)
        XCTAssertThrowsError(try CoreRawJSON.member("plan", in: Data(#"{"plan":{},"plan":{}}"#.utf8)))
        XCTAssertThrowsError(try CoreRawJSON.member("plan", in: Data(#"{"other":{}}"#.utf8)))
    }
    func testDetachedMaxUnicodeCommentProofAuthenticatesCurrentEditorAndIndependentStatus() async throws {
        let schema = try CoreApplicationSchema.bundled(), identity = try await makeIdentity()
        let origin = try TowerOrigin("https://fresh.example"), connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: StubTransport { _ in throw FreshCoreError("unexpected_network") }, signer: identity), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let body = String(repeating: "🦉", count: 32_768), author = UUID().uuidString.lowercased(), originalAuthor = UUID().uuidString.lowercased(), comment = UUID().uuidString.lowercased()
        let metadata = try await CoreAuthoredComment.metadata(app: app, table: "file_comments", id: comment, parent: Fixtures.channel1, channel: Fixtures.channel1, version: "2", body: body, original: .object([:]), mentions: [])
        XCTAssertNil(metadata["authored_comment_v1"]?["event"]?["content"])
        XCTAssertLessThan(try metadata.canonicalData().count, 4096)
        let directory: CoreJSON = .object(["members": .array([.object(["actor_id": .string(author), "npub": .string(TestKeys.npub)])])])
        var fields: [String: CoreJSON] = ["id": .string(comment), "workspace_id": .string(workspace.id), "file_id": .string(Fixtures.channel1), "container_id": .string(Fixtures.channel1), "body": .string(body), "row_version": .string("2"), "created_by_actor_id": .string(originalAuthor), "updated_by_actor_id": .string(author), "metadata_json": .string(String(decoding: try metadata.canonicalData(), as: UTF8.self))]
        let event = try CoreAuthoredComment.verify(row: .object(fields), table: "file_comments", boundary: boundary, authority: directory)
        XCTAssertEqual(event.content, body)
        fields["status_row_version"] = .integer(9); fields["comment_status"] = .string("resolved")
        XCTAssertEqual(try CoreAuthoredComment.verify(row: .object(fields), table: "file_comments", boundary: boundary, authority: directory).id, event.id)
        fields["body"] = .string(body + "!")
        XCTAssertThrowsError(try CoreAuthoredComment.verify(row: .object(fields), table: "file_comments", boundary: boundary, authority: directory))
        fields["body"] = .string(body); fields["updated_by_actor_id"] = .string(originalAuthor)
        XCTAssertThrowsError(try CoreAuthoredComment.verify(row: .object(fields), table: "file_comments", boundary: boundary, authority: directory))
    }
    func testConsumerURLGrammarStaysOwnerScopedAndClosed() throws {
        let origin = try TowerOrigin("https://autopilot.example"), base = "/api/owners/" + TestKeys.npub + "/app-consumers/"
        for path in ["targets", "enrollment/plan", "enrollment/approve", Fixtures.channel1] { XCTAssertNoThrow(try origin.url(path: base + path)) }
        for path in ["/api/app-consumers/targets", base + "secrets", base + "enrollment/reset", base + "../targets", base + Fixtures.channel1 + "/sign"] { XCTAssertThrowsError(try origin.url(path: path)) }
    }
    func testActualHostCanonicalPlanStringSurvivesWrapperReorderAndRejectsMismatch() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/FreshCore/enrollment-golden.json")
        let fixture = try CoreJSON.parse(Data(contentsOf: url))
        let response = Data(fixture["responseBody"]!.text!.utf8)
        let decoded = try CoreEnrollmentPlanResponse(response)
        let reordered = try CoreJSON.parse(response).canonicalData()
        XCTAssertNotEqual(response, reordered)
        XCTAssertEqual(try CoreEnrollmentPlanResponse(reordered).bytes, decoded.bytes)
        XCTAssertEqual(try CoreEnrollmentPlanResponse(Data(fixture["reorderedResponseBody"]!.text!.utf8)).bytes, decoded.bytes)
        XCTAssertTrue(decoded.plan["configuration"]?["profileId"]?.text?.contains("雪") == true)
        let actualApproval = try CoreJSON.parse(Data(fixture["approvalRequestBody"]!.text!.utf8))
        XCTAssertEqual(actualApproval["planCanonicalJson"]?.text.map { Data($0.utf8) }, decoded.bytes)
        XCTAssertEqual(actualApproval["planSha256"]?.text, SHA256Hex.of(decoded.bytes))
        var wrong = decoded.wrapper.fields!, changedPlan = decoded.plan.fields!
        changedPlan["ownerNpub"] = .string(TestKeys.npub)
        wrong["plan"] = .object(changedPlan)
        XCTAssertThrowsError(try CoreEnrollmentPlanResponse(CoreJSON.object(wrong).canonicalData()))
        wrong = decoded.wrapper.fields!; wrong["planCanonicalJson"] = .string("{}")
        XCTAssertThrowsError(try CoreEnrollmentPlanResponse(CoreJSON.object(wrong).canonicalData()))
        wrong["planSha256"] = .string(SHA256Hex.of(Data("{}".utf8)))
        XCTAssertThrowsError(try CoreEnrollmentPlanResponse(CoreJSON.object(wrong).canonicalData()))
        // Extra parser vectors use supplied bytes, never Foundation's formatting as the approval fingerprint.
        let canonical = #"{"tiny":1e-7,"slash":"https://example.test/a/b","unicode":"🦉  ","zero":-0}"#
        let vector = Data(canonical.utf8), parsed = try CoreJSON.parse(vector)
        let wrapped: CoreJSON = .object(["plan": parsed, "planCanonicalJson": .string(canonical), "planSha256": .string(SHA256Hex.of(vector))])
        XCTAssertEqual(try CoreEnrollmentPlanResponse(wrapped.canonicalData()).bytes, vector)
    }

}
