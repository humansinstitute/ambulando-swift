import XCTest
@testable import AmbulandoCore

@MainActor final class ThreadAdoptionTests: XCTestCase {
    private func source() throws -> MessageRecord {
        try MessageRecord(raw: Fixtures.json(["id": Fixtures.channel2, "workspace_id": Fixtures.workspaceId,
            "channel_id": Fixtures.channel1, "body": "Keep this post", "row_version": 2, "record_state": "active",
            "created_at": "2026-12-01T00:00:00Z"]))
    }

    func testOlderServerCannotBeMistakenForSuccessfulAdoption() async throws {
        let h = try await ChatHarness.make(), m = try source()
        let transport = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "GET", "Unsupported server must never receive a mutating request")
            return (200, Fixtures.json(["thread": ["id": Fixtures.scopeA, "workspace_id": m.workspaceId,
                "channel_id": m.channelId, "source_message_id": m.id, "title": m.body, "row_version": 1]]))
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(h.connection.origin), transport: transport, signer: h.identity))
        do { _ = try await api.adoptThread(workspaceId: m.workspaceId, appNpub: h.workspace.appNpub, source: m); XCTFail("Old server ignored adoption fields") }
        catch { XCTAssertTrue(error.localizedDescription.contains("thread") || error.localizedDescription.contains("conversation")) }
    }

    func testAdoptionSendsExactBaseAndAcceptsOnlyBoundMessage() async throws {
        let h = try await ChatHarness.make(), m = try source()
        let thread = Fixtures.scopeA
        let transport = StubTransport { request in
            if request.url!.path.hasSuffix("/descriptor") {
                return (200, Fixtures.json(["capabilities": ["pg_thread_source_adoption_v1"]]))
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.path.hasSuffix("/channels/\(m.channelId)/threads"))
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual(body["source_message_id"] as? String, m.id)
            XCTAssertEqual(body["source_row_version"] as? Int, 2)
            XCTAssertEqual(body["adopt_source_message"] as? Bool, true)
            return (201, Fixtures.json(["thread": ["id": thread, "workspace_id": m.workspaceId, "channel_id": m.channelId,
                "source_message_id": m.id, "title": m.body, "row_version": 1], "message": ["id": m.id,
                "workspace_id": m.workspaceId, "channel_id": m.channelId, "thread_id": thread,
                "thread_source_message_id": m.id, "body": m.body, "row_version": 3, "created_at": m.createdAt]]))
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(h.connection.origin), transport: transport, signer: h.identity))
        let result = try await api.adoptThread(workspaceId: m.workspaceId, appNpub: h.workspace.appNpub, source: m)
        XCTAssertEqual(result.thread.id, thread)
        XCTAssertEqual(result.message.id, m.id)
        XCTAssertEqual(result.message.body, m.body)
    }
    func testUnconfirmedRoutingOrChangedContentIsNeverAccepted() async throws {
        let h = try await ChatHarness.make(), m = try source()
        for changedBody in [false, true] {
            let transport = StubTransport { request in
                if request.url!.path.hasSuffix("/descriptor") {
                    return (200, Fixtures.json(["capabilities": ["pg_thread_source_adoption_v1"]]))
                }
                return (201, Fixtures.json(["thread": ["id": Fixtures.scopeA, "workspace_id": m.workspaceId,
                    "channel_id": m.channelId, "source_message_id": m.id, "title": m.body, "row_version": 1],
                    "message": ["id": m.id, "workspace_id": m.workspaceId, "channel_id": m.channelId,
                        "thread_id": changedBody ? Fixtures.scopeA : Fixtures.scopeB,
                        "body": changedBody ? "Changed elsewhere" : m.body, "row_version": 3]]))
            }
            let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(h.connection.origin), transport: transport, signer: h.identity))
            do { _ = try await api.adoptThread(workspaceId: m.workspaceId, appNpub: h.workspace.appNpub, source: m); XCTFail("Unconfirmed adoption accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("confirm")) }
        }
    }

    func testArchivedCanonicalResponseIsNotOpened() async throws {
        let h = try await ChatHarness.make(), m = try source()
        let transport = StubTransport { request in
            if request.url!.path.hasSuffix("/descriptor") {
                return (200, Fixtures.json(["capabilities": ["pg_thread_source_adoption_v1"]]))
            }
            return (201, Fixtures.json(["thread": ["id": Fixtures.scopeA, "workspace_id": m.workspaceId,
                "channel_id": m.channelId, "source_message_id": m.id, "title": m.body, "row_version": 1,
                "record_state": "archived"], "message": ["id": m.id, "workspace_id": m.workspaceId,
                "channel_id": m.channelId, "thread_id": Fixtures.scopeA, "body": m.body, "row_version": 3]]))
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(h.connection.origin), transport: transport, signer: h.identity))
        do { _ = try await api.adoptThread(workspaceId: m.workspaceId, appNpub: h.workspace.appNpub, source: m); XCTFail("Archived conversation opened") }
        catch { XCTAssertTrue(error.localizedDescription.contains("confirm")) }
    }

}
