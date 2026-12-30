import XCTest
@testable import AmbulandoCore

final class ChatBatchReadTests: XCTestCase {
    func testBatchOrderingAndFeedSummaries() async throws {
        let h = try await ChatHarness.make()
        let workspace = Fixtures.workspaceId, channel = Fixtures.channel1
        let rows = (0..<510).map { index in
            MessageRecord(workspaceId: workspace, id: String(format: "%04d", index), channelId: channel,
                          threadId: "topic", threadSourceId: "0000", body: "item \(index)",
                          createdAt: String(format: "%04d", index / 2), deleted: index == 509)
        }
        try await h.store.writer.upsertMessages(rows)
        let ids = rows.reversed().map(\.id) + ["missing", "0000"]
        let batch = try await h.store.reader.messages(workspaceId: workspace, ids: ids)
        XCTAssertEqual(batch.map(\.id), rows.reversed().map(\.id) + ["0000"])
        let feed = try await h.store.reader.channelFeed(workspaceId: workspace, channelId: channel, limit: 1)
        XCTAssertEqual(feed.first?.message.id, "0000")
        XCTAssertEqual(feed.first?.replyCount, 508)
        XCTAssertEqual(feed.first?.lastReplyAt, rows[508].createdAt)
        let summaries = try await h.store.reader.channelThreads(workspaceId: workspace, channelId: channel)
        XCTAssertEqual(summaries.first?.replyCount, 508)
        XCTAssertEqual(summaries.first?.rootBody, rows[0].body)
        XCTAssertEqual(summaries.first?.latestBody, rows[508].body)
    }
}
