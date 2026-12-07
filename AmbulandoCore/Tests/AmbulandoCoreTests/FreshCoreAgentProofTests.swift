import Foundation
import XCTest
@testable import AmbulandoCore

/// Public synthetic records produced by the independent TypeScript runtime against the exact app manifest.
final class FreshCoreAgentProofTests: XCTestCase {
    func testProducerGoldenHistoryContiguousRecoveryAndLiveWithdrawal() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/FreshCore/runtime-golden.json")
        let golden = try CoreJSON.parse(Data(contentsOf: url)), config = golden["binding"]!
        // The golden records were produced against the released 60-table manifest (3c4629a1); its shipped artifact is frozen beside them.
        let original = try CoreApplicationSchema(bundle: Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("ambulando-core-v1-60-tables.json")))
        let schema = try CoreApplicationSchema(bundle: CoreJSON.object(["contract": .string("org.ambulando.schema.v1"), "deployment_mode": .string("fresh_app"), "app_npub": config["appNpub"]!, "manifest": original.manifest, "manifest_sha256": .string(original.sha256), "required_contracts": .array(original.requiredFeatures.map { .object(["id": .string($0.key), "version": .integer($0.value)]) })]).canonicalData())
        XCTAssertEqual(config["manifestSha256"]?.text, schema.sha256)
        let origin = try TowerOrigin("https://fresh.example"), service = config["serviceNpub"]!.text!, workspaceId = config["workspaceId"]!.text!, channel = config["channelId"]!.text!
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: service)
        let workspace = WorkspaceRecord(id: workspaceId, appNpub: schema.appNpub, label: "Synthetic golden", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: service)
        let authority: CoreJSON = .object(["workspace_id": .string(workspaceId), "members": .array(golden["directory"]!.values! + [.object(["actor_id": .string(Fixtures.channel1), "npub": .string(TestKeys.npub), "kind": .string("human")])])])
        let graph = golden["resources"]!
        let handler: StubTransport.Handler = { request in
            let path = request.url!.path
            let answer: CoreJSON
            if path.hasSuffix("/authority") { answer = authority }
            else if path.hasSuffix("/resources/graph") { answer = graph }
            else if path.contains("/channels/rows/") { answer = .object(["row": .object(["id": .string(channel), "workspace_id": .string(workspaceId), "container_id": .string(channel), "row_version": .string("1")])]) }
            else if path.hasSuffix("/workspace_agents/query") { answer = .object(["rows": .array([golden["roster"]!]), "has_more": .bool(false)]) }
            else if path.hasSuffix("/agent_activities/query") {
                let query = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(query["where"]?.values?.first?["column"]?.text, "container_id")
                XCTAssertEqual(query["where"]?.values?.first?["value"], golden["activity"]?["container_id"])
                answer = .object(["rows": .array([golden["activity"]!]), "has_more": .bool(false)])
            }
            else if path.contains("/history") { answer = golden["messageHistory"]! }
            else if path.contains("/workspace_agents/rows/") { answer = .object(["row": golden["roster"]!]) }
            else if path.contains("/autopilot_connections/rows/") { answer = .object(["row": golden["connection"]!]) }
            else if path.contains("/messages/rows/") { answer = .object(["row": path.hasSuffix("/" + golden["producerRevoked"]!["liveSource"]!["id"]!.text!) ? golden["producerRevoked"]!["liveSource"]! : golden["currentMessage"]!]) }
            else if path.hasSuffix("/agent_activity_commentary/query") {
                let query = try CoreJSON.parse(request.httpBody!)
                let lower = Int64(query["where"]!.values![1]["value"]!.text!)!, upper = Int64(query["where"]!.values![2]["value"]!.text!)!
                let rows = golden["commentary"]!.values!.filter { let n = Int64($0["sequence"]!.text!)!; return n > lower && n <= upper }.sorted { Int64($0["sequence"]!.text!)! < Int64($1["sequence"]!.text!)! }
                answer = .object(["rows": .array(Array(rows.prefix(Int(query["limit"]!.number!))))])
            } else { throw FreshCoreError("unexpected_golden_route") }
            return (200, try answer.canonicalData())
        }
        let transport = StubTransport(handler)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let store = try LocalStore(directory: temporaryDirectory())
        let at = try XCTUnwrap(AgentActivityRecord.time(golden["capturedAt"]!.text!))
        let agents = CoreAgents(services: .init(app: app, store: store), now: { at })
        let parent = CoreApplicationRow(table: "agent_activities", row: golden["activity"]!, operation: "upsert")
        let projected = try await agents.activity(parent, channel: channel, graph: graph, authority: authority)
        XCTAssertEqual(projected["fresh_runtime_proof_current"]?.flag, true)
        XCTAssertTrue(AgentLiveness.isWorking(try AgentActivityRecord(raw: projected.canonicalData()), now: at) || projected["state"]?.text == "queued")
        let nativePage = try await agents.activities(channel: channel, thread: nil, historyLimit: 2, limit: 20)
        XCTAssertEqual(nativePage.count, 1)
        XCTAssertEqual(nativePage[0]["commentary_next_cursor"]?.text, "2")
        let first = try await agents.history(parent: parent, channel: channel, graph: graph, authority: authority, after: "0", limit: 2)
        XCTAssertEqual(first.entries.compactMap { $0["delivery_cursor"]?.text }, ["1", "2"])
        XCTAssertEqual(first.through, 2); XCTAssertEqual(first.head, 4)
        let second = try await agents.history(parent: parent, channel: channel, graph: graph, authority: authority, after: "2", limit: 2)
        XCTAssertEqual(second.entries.compactMap { $0["delivery_cursor"]?.text }, ["3", "4"])
        let binding = try await agents.binding(.init(table: "workspace_agents", row: golden["roster"]!, operation: "upsert"), graph: graph, authority: authority)
        var tampered = golden["commentary"]!.values![0].fields!; tampered["body"] = .string("Forged")
        XCTAssertThrowsError(try agents.commentary(.init(table: "agent_activity_commentary", row: .object(tampered), operation: "upsert"), parent: parent, binding: binding, channel: channel))
        let revoked = try XCTUnwrap(golden["producerRevoked"])
        XCTAssertEqual(revoked["sourceReadable"]?.flag, true)
        let changedGraph = revoked["graph"]!.fields!
        let stale = try await agents.activity(.init(table: "agent_activities", row: revoked["liveActivity"]!, operation: "upsert"), channel: channel, graph: .object(changedGraph), authority: authority)
        XCTAssertEqual(stale["fresh_runtime_proof_current"]?.flag, false)
        XCTAssertEqual(AgentLiveness.phase(try AgentActivityRecord(raw: stale.canonicalData()), now: at), .stopped)
        let historical = try await agents.history(parent: parent, channel: channel, graph: .object(changedGraph), authority: authority, after: "0", limit: 4)
        XCTAssertEqual(historical.entries.count, 4)
        let native = try AgentActivityRecord(raw: projected.canonicalData())
        let entries = try (first.entries + second.entries).map { try XCTUnwrap(AgentCommentaryEntry(json: JSONSerialization.jsonObject(with: $0.canonicalData()) as! [String: Any], activity: native)) }
        try await store.writer.mergeAgentActivities(workspaceId: workspaceId, [native], commentary: entries)
        let retained = [parent, CoreApplicationRow(table: "workspace_agents", row: golden["roster"]!, operation: "upsert"), CoreApplicationRow(table: "autopilot_connections", row: golden["connection"]!, operation: "upsert")]
        try await store.writer.revalidateCoreAgentCache(boundary: boundary, rows: retained, graph: .object(changedGraph), authority: authority)
        let cached = try await store.reader.threadAgentActivities(workspaceId: workspaceId, threadId: try XCTUnwrap(native.threadId))
        XCTAssertEqual(cached.count, 1); XCTAssertEqual(AgentLiveness.phase(cached[0], now: at), .stopped)
        let retainedHistory = try await store.reader.agentCommentary(workspaceId: workspaceId, activityRowIds: [parent.id])
        XCTAssertEqual(retainedHistory[parent.id]?.count, 4)
        // A changed roster actor also withdraws cached liveness without deleting immutable history.
        try await store.writer.mergeAgentActivities(workspaceId: workspaceId, [native])
        var switchedRoster = golden["roster"]!.fields!
        switchedRoster["runtime_actor_npub"] = .string(TestKeys.npub)
        let switchedRows = [parent, CoreApplicationRow(table: "workspace_agents", row: .object(switchedRoster), operation: "upsert"), retained[2]]
        try await store.writer.revalidateCoreAgentCache(boundary: boundary, rows: switchedRows, graph: graph, authority: authority)
        let switched = try await store.reader.threadAgentActivities(workspaceId: workspaceId, threadId: try XCTUnwrap(native.threadId))
        XCTAssertEqual(AgentLiveness.phase(switched[0], now: at), .stopped)
        var unreadable = changedGraph
        unreadable["resources"] = .array([])
        try await store.writer.revalidateCoreAgentCache(boundary: boundary, rows: retained, graph: .object(unreadable), authority: authority)
        let redacted = try await store.reader.agentCommentary(workspaceId: workspaceId, activityRowIds: [parent.id])
        XCTAssertTrue(redacted[parent.id]?.isEmpty ?? true)
        transport.setHandler { request in
            if request.url!.path.hasSuffix("/agent_activity_commentary/query") {
                let missingFirst = golden["commentary"]!.values!.first { $0["sequence"]?.text == "2" }!
                return (200, try CoreJSON.object(["rows": .array([missingFirst])]).canonicalData())
            }
            return try handler(request)
        }
        do { _ = try await agents.history(parent: parent, channel: channel, graph: graph, authority: authority, after: "0", limit: 2); XCTFail("A gap cannot advance the commentary cursor") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "commentary_sequence_gap") }
        XCTAssertTrue(transport.recorded.contains { $0.url!.path.hasSuffix("/history") }, "Original source admission must survive a later ordinary edit")
    }
}
