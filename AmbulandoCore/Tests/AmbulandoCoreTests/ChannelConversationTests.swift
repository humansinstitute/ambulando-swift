import XCTest
@testable import AmbulandoCore

@MainActor final class ChannelConversationTests: XCTestCase {
    func testCanonicalSourceRelationshipDeduplicatesActivityDuringSync() async throws {
        let h = try await ChatHarness.make()
        let w = Fixtures.workspaceId, c = Fixtures.channel1
        let root = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased()
        try await h.store.writer.upsertMessages([
            MessageRecord(workspaceId: w, id: root, channelId: c, body: "First message", createdAt: "2026-12-01T05:30:45.667Z"),
            MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: c, threadId: thread, threadSourceId: root,
                          body: "Reply", createdAt: "2026-12-01T05:31:00.000Z")])
        let canonical = try ThreadRecord(raw: Fixtures.json(["id": thread, "workspace_id": w, "channel_id": c,
            "source_message_id": root, "title": "Conversation", "row_version": 1, "updated_at": "2026-12-01T05:31:00.000Z"]))
        try await h.store.writer.upsertThreads(workspaceId: w, [canonical])
        let rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [c])
        XCTAssertEqual(rows.count, 1, "Canonical source must not produce an extra orphan card during out-of-order sync")
        XCTAssertEqual(rows.first?.threadId, thread)
        XCTAssertEqual(rows.first?.rootBody, "First message")
        XCTAssertEqual(rows.first?.messageCount, 2)
        XCTAssertEqual(rows.first?.latestBody, "Reply")
        XCTAssertEqual(rows.first?.isThread, true)
    }
    func testAmbiguousSourceReferencesNeverChooseAnArbitraryThread() async throws {
        let h = try await ChatHarness.make()
        let w = Fixtures.workspaceId, c = Fixtures.channel1, root = UUID().uuidString.lowercased()
        try await h.store.writer.upsertMessages([MessageRecord(workspaceId: w, id: root, channelId: c,
            body: "Keep the unresolved source", createdAt: "2026-12-01T00:00:00Z")])
        for _ in 0..<2 {
            let t = try ThreadRecord(raw: Fixtures.json(["id": UUID().uuidString.lowercased(), "workspace_id": w,
                "channel_id": c, "source_message_id": root, "title": "Conflicting reference", "row_version": 1]))
            try await h.store.writer.upsertThreads(workspaceId: w, [t])
        }
        let rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [c])
        XCTAssertEqual(rows.first(where: { $0.threadId == root })?.messageCount, 1)
        XCTAssertEqual(rows.first(where: { $0.threadId == root })?.isThread, false)
    }

    func testRetiredCanonicalSourcesDoNotResurfaceAsOrphans() async throws {
        for state in ["archived", "deleted"] {
            let h = try await ChatHarness.make()
            let w = Fixtures.workspaceId, c = Fixtures.channel1, root = UUID().uuidString.lowercased()
            try await h.store.writer.upsertMessages([MessageRecord(workspaceId: w, id: root, channelId: c,
                body: "Retired source", createdAt: "2026-12-01T00:00:00Z")])
            let t = try ThreadRecord(raw: Fixtures.json(["id": UUID().uuidString.lowercased(), "workspace_id": w,
                "channel_id": c, "source_message_id": root, "title": "Retired", "row_version": 2, "record_state": state]))
            try await h.store.writer.upsertThreads(workspaceId: w, [t])
            let rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [c])
            XCTAssertTrue(rows.isEmpty, "Retiring a canonical conversation must not recreate an orphan card")
        }
    }

    func testDeckScopedBodiesStayInsideTheSelectedChannelAndWorkspace() async throws {
        let h = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let w = Fixtures.workspaceId, channel = Fixtures.channel1, thread = "scoped-thread"
        try await h.store.writer.upsertMessages([
            MessageRecord(workspaceId: w, id: "scoped-root", channelId: channel, threadId: thread, threadSourceId: "scoped-root",
                body: "Allowed root", createdAt: "2026-12-01T00:00:00Z"),
            MessageRecord(workspaceId: w, id: "scoped-newer", channelId: "another-channel", threadId: thread,
                body: "Outside selected channel", createdAt: "2026-12-02T00:00:00Z"),
            MessageRecord(workspaceId: Fixtures.workspaceId2, id: "scoped-root", channelId: channel, threadId: thread,
                body: "Another workspace", createdAt: "2026-12-03T00:00:00Z")])
        let rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [channel, "empty-channel"])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.rootBody, "Allowed root")
        XCTAssertEqual(rows.first?.latestBody, "Allowed root")
        XCTAssertEqual(rows.first?.messageCount, 1)
    }

}
