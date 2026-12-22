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
        /// Live workspace members (actor id, npub); nil answers 503.
        var members: [(String, String)]? = [(AgentDefinitionsTests.id(7), TestKeys.npub)]
        var memberReads = 0
        let workspace = Fixtures.workspaceId

        func respond(_ request: URLRequest) throws -> (Int, Any) {
            _ = try decodeAuthorization(request)
            let url = try XCTUnwrap(request.url)
            if url.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            if url.path.hasSuffix("/encryption/state") { return (200, ["workspace_id": workspace, "mode": mode]) }
            if url.lastPathComponent == "members" {
                return lock.withLock {
                    memberReads += 1
                    guard let members else { return (503, ["code": "unavailable"]) }
                    return (200, ["members": members.map { ["actor": ["actor_id": $0.0, "npub": $0.1, "kind": "human"]] }])
                }
            }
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
            lock.withLock {
                writes.append((request.httpMethod!, table, body))
                if table == "agent_status", var fields = body["data"]?.fields {
                    fields["id"] = .string(url.lastPathComponent)
                    fields["created_by_actor_id"] = fields["owner_id"]
                    fields["created_at"] = .string("now")
                    rows[table, default: []].append(.object(fields))
                }
            }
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
        return try runtime.agentWorkspaceTables(ownerActorId: AgentDefinitionsTests.id(7))
    }

    func testRetirementRechecksSnapshotAndOnlyAppendsOneOwnerStatus() async throws {
        let server = Server()
        let store = try await store(server)
        let t = AgentDefinitionsTests()
        let draft = try t.row(4, .init(home: server.workspace), by: t.delegate)
        var fields = draft.rowFields.fields!
        fields["created_by_actor_id"] = .string(t.delegate)
        fields["created_at"] = .string(draft.meta.createdAt)
        server.rows["agent_editions"] = [.object(fields)]
        let changed = try t.row(4, .init(home: server.workspace, name: "Changed"), by: t.delegate)
        do { try await store.retireLegacyDraft(changed); XCTFail("stale preview") } catch {}
        XCTAssertTrue(server.writes.isEmpty)
        try await store.retireLegacyDraft(draft)
        do { try await store.retireLegacyDraft(draft); XCTFail("duplicate") } catch {}
        XCTAssertEqual(server.writes.map(\.1), ["agent_status"])
        let history = try await store.rows()
        XCTAssertEqual(history.editions, [draft])
        XCTAssertTrue(history.retired(draft))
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

    /// Delegation is decided on the members NStack reports now, never a cached directory; an unreadable member list fails closed.
    func testDelegationUsesLiveMembersAndFailsClosed() async throws {
        let server = Server()
        let (owner, cos, gone) = (AgentDefinitionsTests.id(7), AgentDefinitionsTests.id(6), AgentDefinitionsTests.id(5))
        func grant(_ n: Int, _ grantee: String) -> CoreJSON {
            .object(["id": .string(AgentDefinitionsTests.id(n)), "grantee_id": .string(grantee), "can_read": .bool(true), "can_write": .bool(true),
                     "created_by_actor_id": .string(owner), "created_at": .string("2026-12-20T00:00:0\(n)Z")])
        }
        server.rows["agent_grants"] = [grant(1, cos), grant(2, gone)]
        let cosNpub = NostrKeys.npub(publicKeyHex: String(repeating: "6", count: 64))!
        server.members = [(owner, TestKeys.npub), (cos, cosNpub)]
        let store = try await store(server)
        let delegation = try await store.delegation()
        XCTAssertEqual(delegation.members, [owner, cos])
        XCTAssertEqual(AgentDefinitions.ownerDelegates(delegation.grants, ownerActorId: owner, members: delegation.members), [cos],
                       "a grantee who left the workspace is no delegate")
        let npubs = try await store.memberNpubs()
        XCTAssertEqual(npubs, [TestKeys.npub, cosNpub])
        // Removal is seen on the next read, without any local sync.
        server.lock.withLock { server.members = [(owner, TestKeys.npub)] }
        let after = try await store.rows()
        XCTAssertEqual(AgentDefinitions.ownerDelegates(after.grants, ownerActorId: owner, members: after.members), [])
        server.lock.withLock { server.members = nil }
        do { _ = try await store.delegation(); XCTFail("no member list: no authority decision") } catch {}
        do { _ = try await store.rows(); XCTFail() } catch {}
        XCTAssertGreaterThanOrEqual(server.lock.withLock { server.memberReads }, 4)
    }
}
#endif
