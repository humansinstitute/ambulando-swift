#if os(macOS)
import Foundation
import XCTest
@testable import AmbulandoCore

final class AgentWorkspaceTablesTests: XCTestCase {
    final class Server: @unchecked Sendable {
        let lock = NSLock()
        var mode = "standard"
        var writes: [(String, String, CoreJSON)] = []
        var rows: [String: [CoreJSON]] = [:]
        let workspace = Fixtures.workspaceId

        func respond(_ request: URLRequest) throws -> (Int, Any) {
            _ = try decodeAuthorization(request)
            let url = try XCTUnwrap(request.url)
            if url.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            if url.path.hasSuffix("/encryption/state") { return (200, ["workspace_id": workspace, "mode": mode]) }
            XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "7")
            if url.lastPathComponent == "capabilities" {
                let p = try XCTUnwrap(AgentsSchema.profile)
                let tables: [[String: Any]] = p.manifest["tables"]!.fields!.keys.map { ["name": $0, "binding": ["state": "active", "verified": true] as [String: Any]] }
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true, "manifest_version": 7, "manifest_sha256": p.sha256,
                              "storage_manifest_version": 7, "storage_manifest_sha256": p.sha256, "tables": tables,
                              "read_profile": ["version": 7, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()] as [String: Any]])
            }
            if url.lastPathComponent == "query" {
                let table = url.deletingLastPathComponent().lastPathComponent
                let page = try lock.withLock { try (rows[table] ?? []).map { try JSONSerialization.jsonObject(with: $0.canonicalData()) } }
                return (200, ["rows": page, "has_more": false])
            }
            let table = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
            if request.httpMethod == "GET" { return (200, ["row": ["id": url.lastPathComponent, "row_version": "3"]]) }
            let body = try CoreJSON.parse(XCTUnwrap(request.httpBody))
            lock.withLock { writes.append((request.httpMethod!, table, body)) }
            return (200, ["row": ["id": url.lastPathComponent]])
        }
    }

    func store(_ server: Server) async throws -> AgentWorkspaceTables {
        let connection = ConnectionRecord(origin: try TowerOrigin("https://fixture.example"), signerNpub: TestKeys.npub, towerNpub: nil)
        let record = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(server.workspace, label: "Fixture")))
        let directory = temporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await TypedInboxRuntime.make(boundary: WorkspaceBoundary(connection: connection, workspace: record),
            store: LocalStore(directory: directory), signer: makeIdentity(), transport: StubTransport { try server.respond($0) },
            engine: SyncEngine(), writeActivity: WorkspaceActivity(), assignment: { nil })
        return try runtime.agentWorkspaceTables(ownerActorId: AgentDefinitionsTests.id(7), members: { [AgentDefinitionsTests.id(7)] })
    }

    func testReadsVerifiedRowsSkipsMalformedAndWritesUnderTheOwner() async throws {
        let server = Server()
        let t = AgentDefinitionsTests()
        let edition = try t.row(1)
        var good = edition.rowFields.fields!
        good["created_by_actor_id"] = .string(t.owner)
        good["created_at"] = .string("2026-12-20T00:00:01Z")
        var bad = good
        bad["id"] = .string(AgentDefinitionsTests.id(2))
        bad["agent_id"] = .string(AgentDefinitionsTests.id(9))
        server.rows["agent_editions"] = [.object(good), .object(bad)]
        let store = try await store(server)
        let rows = try await store.rows()
        XCTAssertEqual(rows.editions, [edition], "a row whose payload disagrees with its columns is skipped")
        XCTAssertEqual(rows.members, [AgentDefinitionsTests.id(7)])

        try await store.insertEdition(edition)
        try await store.insertStatus(AgentStatus(agentId: edition.agentId, machineBindingId: edition.machineBindingId, requested: edition,
                                                 applied: edition, state: .applied))
        let offer = try AgentMachineOffer(bindingId: AgentDefinitionsTests.id(3), label: "Mini", offered: false, modelIds: ["pi"], modelsReportedAt: "")
        try await store.saveMachine(offer, existingId: nil)
        try await store.saveMachine(offer, existingId: AgentDefinitionsTests.id(4))
        let writes = server.lock.withLock { server.writes }
        XCTAssertEqual(writes.map(\.0), ["POST", "POST", "POST", "PATCH"])
        XCTAssertEqual(writes.map(\.1), ["agent_editions", "agent_status", "agent_machines", "agent_machines"])
        XCTAssertNil(writes[0].2["data"]?["id"], "the key travels in the path only")
        XCTAssertEqual(writes[0].2["data"]?["payload"], edition.payload)
        XCTAssertEqual(writes[1].2["data"]?["owner_id"]?.text, t.owner)
        XCTAssertEqual(writes[3].2["expected_row_version"]?.text, "3")
        XCTAssertEqual(writes[3].2["data"], .object(["payload": offer.payload]), "only the payload changes")

        server.mode = "e1"
        do { _ = try await store.rows(); XCTFail() } catch {}
    }
}
#endif
