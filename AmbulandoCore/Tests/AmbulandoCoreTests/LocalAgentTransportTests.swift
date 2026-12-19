import Foundation
import XCTest
@testable import AmbulandoCore

final class LocalAgentTransportTests: XCTestCase {
    func testTypedEnrolmentUsesWrappedMembersAndSkipsExistingAgent() async throws {
        let harness = try await ChatHarness.make()
        var raw = Fixtures.workspace(Fixtures.workspaceId, label: "Test")
        var directoryIdentity = try XCTUnwrap(raw["identity"] as? [String: Any])
        directoryIdentity["workspace_owner_npub"] = harness.connection.signerNpub
        raw["identity"] = directoryIdentity
        let workspace = try WorkspaceRecord(raw: Fixtures.json(raw))
        let npub = try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64)))
        // Tower POST /members (201) and owner-view GET /members bodies (flightdeck-pg.ts), including identity and audit.
        let actorId = Fixtures.scopeA, workspaceId = workspace.id, owner = harness.connection.signerNpub
        let actor: @Sendable () -> [String: Any] = { ["actor_id": actorId, "id": actorId, "npub": npub, "kind": "agent", "display_name": NSNull()] }
        let membership: @Sendable () -> [String: Any] = { ["workspace_id": workspaceId, "actor_id": actorId, "role": "member", "joined_at": "2026-12-12T01:05:22.269Z"] }
        let identity: @Sendable () -> [String: Any] = { ["actor_npub": owner, "workspace_id": workspaceId] }
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            XCTAssertEqual(request.url?.path, "/api/v4/flightdeck-pg/workspaces/\(workspace.id)/members")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"), workspace.appNpub)
            if request.httpMethod == "GET" { return (200, ["members": [], "next_cursor": NSNull()]) }
            let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body, ["member_npub": npub, "role": "member", "kind": "agent"])
            return (201, ["identity": identity(), "actor": ["actor_id": actorId, "npub": npub, "kind": "agent", "display_name": NSNull()], "membership": membership(),
                          "audit": ["event_id": UUID().uuidString.lowercased(), "operation": "workspace_member.create", "actor_npub": owner]])
        }
        let sync = WorkspaceSync(store: harness.store, engine: SyncEngine(), identity: harness.identity, transport: transport)
        let result = try await sync.addLocalAgentMember(harness.connection, workspace, agentNpub: npub)
        XCTAssertEqual(result.humanNpub, harness.connection.signerNpub)
        XCTAssertEqual(result.workspaceId, workspace.id)
        XCTAssertEqual(transport.recorded.filter { $0.url?.lastPathComponent == "members" }.map(\.httpMethod), ["GET", "POST"])

        transport.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            // Retry after a partial enrolment: the agent is already a member, so its exact identity and permissions stay as they are.
            return (200, ["identity": identity(), "members": [["actor": actor(), "membership": membership()]], "next_cursor": NSNull()])
        }
        _ = try await sync.addLocalAgentMember(harness.connection, workspace, agentNpub: npub)
        transport.setHandler { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            var person = actor()
            person["kind"] = "human"
            var role = membership()
            role["role"] = "agent"
            return (200, ["members": [["actor": person, "membership": role]]])
        }
        _ = try await sync.addLocalAgentMember(harness.connection, workspace, agentNpub: npub)
        XCTAssertEqual(transport.recorded.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testPublicManagedModelsUseOnlyTheApprovedRelayAndItsActiveTariffs() async throws {
        let origin = ManagedRelayPayerClient.origin
        let transport = StubTransport { request in
            XCTAssertEqual(request.url?.absoluteString, origin + "/v1/tariffs")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, ["version": 1, "tariffs": [["model": "z-model"], ["model": "a/model"], ["model": "a/model"]]])
        }
        let ids = try await ManagedRelayPayerClient.activeModels(origin: origin, transport: transport)
        XCTAssertEqual(ids, ["a/model", "z-model"])
        do {
            _ = try await ManagedRelayPayerClient.activeModels(origin: "https://untrusted.example", transport: transport)
            XCTFail("Requested models from a different relay")
        } catch { XCTAssertEqual(error as? TowerError, .unsafeOrigin) }
        XCTAssertEqual(transport.recorded.count, 1)

        let empty = StubTransport { _ in (200, ["version": 1, "tariffs": []]) }
        let none = try await ManagedRelayPayerClient.activeModels(origin: origin, transport: empty)
        XCTAssertEqual(none, [])
        for invalid in [
            StubTransport { _ in (200, ["version": 2, "tariffs": [["model": "unknown"]]]) },
            StubTransport { _ in (200, ["version": 1, "tariffs": [["model": "bad\nheader"]]]) },
            StubTransport { _ in (503, [:]) },
        ] {
            do {
                _ = try await ManagedRelayPayerClient.activeModels(origin: origin, transport: invalid)
                XCTFail("Accepted an unavailable or malformed model list")
            } catch {}
        }
    }

    func testManagedRelaySignsOnlyExactPayerRoutes() async throws {
        let identity = try await makeIdentity()
        let transport = StubTransport { _ in (200, [:]) }
        let origin = ManagedRelayPayerClient.origin
        let client = ManagedRelayPayerClient(signer: identity, expectedNpub: TestKeys.npub, transport: transport)
        let body = Data(#"{"grant_id":"example"}"#.utf8)
        _ = try await client.account(origin: origin)
        _ = try await client.createGrant(origin: origin, body: body)
        _ = try await client.grants(origin: origin)
        let id = UUID()
        try await client.revokeGrant(origin: origin, id: id)
        let requests = transport.recorded
        XCTAssertEqual(requests.compactMap { $0.url?.absoluteString }, [origin + "/v1/account", origin + "/v1/grants",
            origin + "/v1/grants", origin + "/v1/grants/" + id.uuidString.lowercased()])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET", "DELETE"])
        for (index, request) in requests.enumerated() {
            let event = try decodeAuthorization(request)
            let expectedTags = NIP98.tags(url: try XCTUnwrap(request.url), method: try XCTUnwrap(request.httpMethod),
                                         body: index != 1 ? nil : body)
            XCTAssertEqual(Array(event.tags.dropLast()), expectedTags)
            XCTAssertEqual(event.tags.last?.first, "nonce")
            XCTAssertEqual(event.tags.last?.last?.count, 32)
            XCTAssertEqual(NostrKeys.npub(publicKeyHex: event.pubkey), TestKeys.npub)
            XCTAssertTrue(SignatureVerifier.verify(event))
        }
        for rejected in ["https://example.com", origin + "/v1", origin + "?redirect=1"] {
            do { _ = try await client.account(origin: rejected); XCTFail("signed a rejected origin") }
            catch { XCTAssertEqual(error as? TowerError, .unsafeOrigin) }
        }
        let wrongPayer = ManagedRelayPayerClient(signer: identity, expectedNpub: "different-payer", transport: transport)
        do { _ = try await wrongPayer.account(origin: origin); XCTFail("sent a different payer signature") }
        catch { XCTAssertEqual(error as? IdentityError, .locked) }
        XCTAssertEqual(transport.recorded.count, 4)
        XCTAssertThrowsError(try TowerOrigin(origin).url(path: "/v1/account"))
    }
}
