import XCTest
@testable import AmbulandoCore

@MainActor final class LegacyMessageDeletionTests: XCTestCase {
    func testDeleteUsesReviewedRevisionAndRefusesChangedOrConvertedSource() async throws {
        let h = try await ChatHarness.make()
        let raw: [String: Any] = ["id": Fixtures.channel2, "workspace_id": h.workspace.id, "channel_id": Fixtures.channel1,
            "body": "Reviewed exact message", "row_version": 2, "created_at": "2026-12-01T00:00:00Z"]
        let source = try MessageRecord(raw: Fixtures.json(raw))
        try await h.store.writer.upsertMessages([source])
        let intent = try await h.store.reader.legacyMessageDeleteIntent(reviewed: source)
        XCTAssertEqual(intent.kind, .messageDelete)
        XCTAssertEqual(intent.targetId, source.id)
        XCTAssertEqual(intent.payload["row_version"] as? Int, 2)
        XCTAssertEqual(intent.payload["channel_id"] as? String, source.channelId)
        for converted in [false, true] {
            var changed = raw
            changed["row_version"] = converted ? 4 : 3
            if converted { changed["thread_id"] = Fixtures.scopeA }
            else { changed["body"] = "New content not reviewed" }
            try await h.store.writer.upsertMessages([try MessageRecord(raw: Fixtures.json(changed))])
            do { _ = try await h.store.reader.legacyMessageDeleteIntent(reviewed: source); XCTFail("Changed reviewed base was deleted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        }
    }
    func testConversationCommandChecksRetainedRevocationMarkers() async throws {
        let h = try await ChatHarness.make()
        let scope = try ScopeRecord(raw: Fixtures.json(Fixtures.scope(Fixtures.scopeA, name: "Scope")))
        var channelRaw = Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, name: "Channel")
        try await h.store.writer.upsertScopes(workspaceId: h.workspace.id, [scope], complete: false)
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: scope.id,
            [try ChannelRecord(raw: Fixtures.json(channelRaw))], complete: false)
        let available = try await h.store.reader.canAccessConversation(connectionId: h.connection.id,
            workspace: h.workspace, channelId: Fixtures.channel1)
        XCTAssertTrue(available)
        channelRaw["record_state"] = "revoked"
        channelRaw["row_version"] = 2
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: scope.id,
            [try ChannelRecord(raw: Fixtures.json(channelRaw))], complete: false)
        let revoked = try await h.store.reader.canAccessConversation(connectionId: h.connection.id,
            workspace: h.workspace, channelId: Fixtures.channel1)
        XCTAssertFalse(revoked)
    }

}
