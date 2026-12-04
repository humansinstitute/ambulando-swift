import XCTest
@testable import AmbulandoCore

final class SelfDeckNavigationTests: XCTestCase {
    private func scope(_ extra: [String: Any] = [:]) throws -> ScopeRecord {
        var row = Fixtures.scope(Fixtures.scopeA, name: "Private")
        row["kind"] = "dm"; row["row_version"] = 10
        row.merge(extra) { _, new in new }
        return try ScopeRecord(raw: Fixtures.json(row))
    }
    private func channel(_ extra: [String: Any] = [:]) throws -> ChannelRecord {
        var row = Fixtures.channel(Fixtures.channel2, scope: Fixtures.scopeA, name: "Renamed private channel")
        row["kind"] = "dm"; row["participant_npubs"] = [TestKeys.npub]; row["row_version"] = 10
        row.merge(extra) { _, new in new }
        return try ChannelRecord(raw: Fixtures.json(row))
    }
    private func pick(_ scopes: [ScopeRecord], _ channels: [ChannelRecord]) throws -> ChannelRecord? {
        try SelfDeckNavigation.existing(workspace: Fixtures.workspaceId, viewer: TestKeys.npub, scopes: scopes, channels: channels)
    }
    func testExactParticipantScopeAndAccessAssociation() throws {
        let s = try scope(), c = try channel()
        XCTAssertEqual(try pick([s], [c])?.id, c.id)
        for bad in [try channel(["participant_npubs": ["another"]]), try channel(["participant_npubs": [TestKeys.npub, "agent"]]),
                    try channel(["workspace_id": Fixtures.workspaceId2]), try channel(["kind": "channel"]),
                    try channel(["access_removed": true]), try channel(["record_state": "deleted"]),
                    try channel(["record_state": "revoked"]), try channel(["is_archived": true])] {
            XCTAssertNil(try pick([s], [bad]))
        }
        for bad in [try scope(["kind": "channel"]), try scope(["workspace_id": Fixtures.workspaceId2]),
                    try scope(["access_removed": true]), try scope(["record_state": "deleted"])] {
            XCTAssertNil(try pick([bad], [c]))
        }
        XCTAssertThrowsError(try pick([s], [c, channel(["id": Fixtures.channel1, "name": "Note to self"])]))
    }
    func testCachedNavigationWorksOfflineWithoutNetwork() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        try await h.store.writer.upsertScopes(workspaceId: h.workspace.id, [scope()], complete: false)
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: Fixtures.scopeA, [channel()], complete: false)
        let transport = StubTransport { _ in throw URLError(.notConnectedToInternet) }
        let sync = WorkspaceSync(store: h.store, engine: h.engine, identity: h.chat.identity, transport: transport)
        let result = try await sync.existingSelfDeck(h.connection, h.workspace)
        XCTAssertEqual(result.id, Fixtures.channel2)
        XCTAssertTrue(transport.recorded.isEmpty)
    }
    func testUncachedReadOnlyDiscoveryAndMissingTarget() async throws {
        for absent in [false, true] {
            let h = try await WorkHarness.make()
            defer { try? FileManager.default.removeItem(at: h.chat.directory) }
            let s = try JSONSerialization.jsonObject(with: scope().raw)
            let c = try JSONSerialization.jsonObject(with: channel().raw)
            let scopesBody = Fixtures.json(["scopes": [s]])
            let channelsBody = Fixtures.json(["channels": absent ? [] : [c]])
            let transport = StubTransport { request in
                XCTAssertEqual(request.httpMethod, "GET")
                if request.url!.path.hasSuffix("/scopes") { return (200, scopesBody) }
                if request.url!.path.hasSuffix("/channels") { return (200, channelsBody) }
                XCTFail("Unexpected navigation fetch \(request.url!.path)")
                throw URLError(.unsupportedURL)
            }
            let sync = WorkspaceSync(store: h.store, engine: h.engine, identity: h.chat.identity, transport: transport)
            do {
                let result = try await sync.existingSelfDeck(h.connection, h.workspace)
                XCTAssertFalse(absent)
                XCTAssertEqual(result.id, Fixtures.channel2)
            } catch { XCTAssertTrue(absent, "\(error)") }
            XCTAssertEqual(transport.recorded.count, 2)
        }
    }
}
