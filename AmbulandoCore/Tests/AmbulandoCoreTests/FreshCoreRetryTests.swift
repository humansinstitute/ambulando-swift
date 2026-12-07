import Foundation
import XCTest
@testable import AmbulandoCore

final class FreshCoreRetryTests: XCTestCase {
    func testMessageUnknownOutcomeReopensExactTransactionDespiteNewSigningTime() async throws {
        try await checkMessageRetry(schema: CoreApplicationSchema.bundled())
    }
    func testRetained60TableWorkspaceReadsGraphAndReplaysOriginalMessageTransaction() async throws {
        let bundled = try CoreApplicationSchema.bundled()
        let retained = try XCTUnwrap(bundled.runtimeProfile(version: 1, sha256: "3c4629a17273f92b199f5657d9b081dbd5bc59ecfc405093fab2daf2bbd01113"))
        try await checkMessageRetry(schema: retained)
    }
    private func checkMessageRetry(schema: CoreApplicationSchema) async throws {
        let origin = try TowerOrigin("https://fresh.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let graph: CoreJSON = .object(["workspace_id": .string(workspace.id), "app_npub": .string(schema.appNpub), "access_revision": .string("1"), "resources": .array([])])
        let transport = StubTransport { request in
            if request.url!.path.hasSuffix("/resources/graph") { return (200, try graph.canonicalData()) }
            throw URLError(.timedOut)
        }
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let directory = temporaryDirectory(), store = try LocalStore(directory: directory)
        let intent = UUID().uuidString.lowercased(), message = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased()
        do { _ = try await CoreNativeOperations(app: app, store: store).sendMessage(id: message, threadId: thread, channelId: Fixtures.channel1, body: "exact retry", mutationId: intent, root: true, createdAt: 100); XCTFail("Expected unknown response") }
        catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let first = try XCTUnwrap(transport.recorded.first { $0.url!.path.hasSuffix("/resources/transaction") }?.httpBody)
        XCTAssertTrue(transport.recorded.allSatisfy { $0.value(forHTTPHeaderField: AppDataTransport.profileHeader) == String(schema.version) })
        transport.setHandler { request in
            guard request.url!.path.hasSuffix("/resources/transaction") else { throw FreshCoreError("retry_must_not_reread_authority") }
            return (200, ["status": "committed", "client_mutation_id": intent])
        }
        let reopened = try LocalStore(directory: directory)
        _ = try await CoreNativeOperations(app: app, store: reopened).sendMessage(id: message, threadId: thread, channelId: Fixtures.channel1, body: "exact retry", mutationId: intent, root: true, createdAt: 200)
        let last = try XCTUnwrap(transport.recorded.last?.httpBody)
        XCTAssertEqual(first, last)
        let transaction = try CoreJSON.parse(last)
        let messageOp = try XCTUnwrap(transaction["ops"]?.values?.first { $0["table"]?.text == "messages" })
        let proof = try JSONDecoder().decode(NostrEvent.self, from: Data(messageOp["data"]!["instruction_event_json"]!.text!.utf8))
        XCTAssertEqual(proof.created_at, 100); XCTAssertTrue(SignatureVerifier.verify(proof))
        do { _ = try await CoreNativeOperations(app: app, store: reopened).sendMessage(id: message, threadId: thread, channelId: Fixtures.channel1, body: "different", mutationId: intent, root: true, createdAt: 300); XCTFail("Reused logical intent") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "mutation_intent_reused") }
    }
    func testEnrollmentReviewDoesNotApproveAndUnknownApprovalReopensExactBody() async throws {
        let origin = try TowerOrigin("https://fresh.example"), endpoint = try TowerOrigin("https://autopilot.example"), schema = try CoreApplicationSchema.bundled()
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let setup = NStackAgentSetup(towerOrigin: origin, signerNpub: TestKeys.npub, endpoint: endpoint, installationId: "synthetic", installationNpub: TestKeys.npub, owner: TestKeys.npub, workspaceId: workspace.id, appNpub: schema.appNpub, agents: [])
        let configuration: CoreJSON = .object(["subscriptionId": .string(Fixtures.channel1), "binding": .object(["connectionId": .string("")]), "enabled": .bool(false)])
        let transport = StubTransport { request in
            guard request.url!.path.hasSuffix("/enrollment/plan") else { throw URLError(.timedOut) }
            let requestBody = try CoreJSON.parse(request.httpBody!)
            var resolved = configuration.fields!, binding = configuration["binding"]!.fields!
            binding["connectionId"] = .string("00000000-0000-4000-8000-000000000002"); resolved["binding"] = .object(binding)
            let plan: CoreJSON = .object(["contract": .string("ambulando-consumer-enrollment-v1"), "ownerNpub": .string(TestKeys.npub), "workspaceOwnerNpub": .string(TestKeys.npub), "configuration": .object(resolved), "transport": requestBody["transport"]!, "expiresAt": .string("2099-01-01T00:00:00Z")])
            let hash = try SHA256Hex.of(plan.canonicalData())
            return (200, try CoreJSON.object(["plan": plan, "planSha256": .string(hash), "planCanonicalJson": .string(String(decoding: try plan.canonicalData(), as: UTF8.self)), "changes": .object(["createBackend": .bool(true)])]).canonicalData())
        }
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let directory = temporaryDirectory(), store = try LocalStore(directory: directory)
        let enrollment = CoreAgentEnrollment(services: .init(app: app, store: store))
        let review = try await enrollment.review(setup, configuration: configuration, label: "Synthetic")
        XCTAssertEqual(transport.recorded.count, 1)
        let restored = try await enrollment.restore(setup)
        XCTAssertEqual(restored, [review]); XCTAssertEqual(transport.recorded.count, 1)
        do { _ = try await enrollment.approve(setup, reviewed: review); XCTFail("Expected lost approval reply") }
        catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        do { try await enrollment.cancel(review); XCTFail("Unknown submitted approval cannot be cancelled locally") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "enrollment_result_needs_reconciliation") }
        let original = try XCTUnwrap(transport.recorded.last?.httpBody)
        let reopened = CoreAgentEnrollment(services: .init(app: app, store: try LocalStore(directory: directory)))
        let pending = try await reopened.restore(setup)
        XCTAssertEqual(pending, [review]); XCTAssertEqual(transport.recorded.count, 2)
        transport.setHandler { request in
            guard request.url!.path.hasSuffix("/enrollment/approve") else { throw FreshCoreError("unexpected_replan") }
            let event = try decodeAuthorization(request)
            XCTAssertEqual(event.kind, 27235); XCTAssertTrue(SignatureVerifier.verify(event))
            return (200, ["approved": true, "enabled": false])
        }
        let receipt = try await reopened.approve(setup, reviewed: review)
        XCTAssertEqual(receipt["enabled"]?.flag, false)
        XCTAssertEqual(transport.recorded.last?.httpBody, original)
        let empty = try await reopened.restore(setup)
        XCTAssertTrue(empty.isEmpty)
    }

}
