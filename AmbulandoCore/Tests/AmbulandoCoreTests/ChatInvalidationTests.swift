import XCTest
@testable import AmbulandoCore

/// Which store changes reload which chat screen, and which snapshot parts a reload reads again.
@MainActor
final class ChatInvalidationTests: XCTestCase {
    let w = Fixtures.workspaceId, c1 = Fixtures.channel1, c2 = Fixtures.channel2

    func testChannelIgnoresOtherChannelsButKeepsSafeFallbacks() {
        let affects = ChatInvalidation.channel(workspaceId: w, channelId: c1)
        XCTAssertTrue(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c1, threadId: nil))))
        XCTAssertTrue(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c1, threadId: "reply-thread"))), "a reply changes its root's count")
        XCTAssertTrue(affects(ChangeKey(.messages, w, chatScope: .channelHistory(c1))), "history completeness is shown")
        XCTAssertFalse(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c2, threadId: nil))))
        XCTAssertFalse(affects(ChangeKey(.messages, w, chatScope: .channelHistory(c2))))
        XCTAssertFalse(affects(ChangeKey(.outbox, w, chatScope: .conversation(channelId: c2, threadId: nil))))
        XCTAssertFalse(affects(ChangeKey(.messages, Fixtures.workspaceId2, chatScope: .conversation(channelId: c1, threadId: nil))), "other workspace")
        XCTAssertFalse(affects(ChangeKey(.tasks, w)), "tables the feed does not read")
        XCTAssertFalse(affects(ChangeKey(.docs, w)))
        for table in [StoreTable.messages, .outbox, .threads, .channels, .members, .agents, .reactions, .writes, .access] {
            XCTAssertTrue(affects(ChangeKey(table, w)), "unscoped \(table) must reload")
            XCTAssertTrue(affects(ChangeKey(table)), "global \(table) reset must reload")
        }
        XCTAssertTrue(affects(ChangeKey(.profiles)))
    }

    func testThreadIgnoresOtherConversationsAndChannelRecords() {
        let affects = ChatInvalidation.thread(workspaceId: w, channelId: c1, threadId: "t1")
        XCTAssertTrue(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c1, threadId: "t1"))))
        XCTAssertFalse(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c1, threadId: "t2"))))
        XCTAssertFalse(affects(ChangeKey(.messages, w, chatScope: .conversation(channelId: c2, threadId: nil))))
        XCTAssertFalse(affects(ChangeKey(.messages, w, chatScope: .channelHistory(c1))))
        XCTAssertFalse(affects(ChangeKey(.channels, w)), "the thread snapshot does not read channel records")
        XCTAssertTrue(affects(ChangeKey(.access, w)))
        XCTAssertTrue(affects(ChangeKey(.access)))
        XCTAssertFalse(affects(ChangeKey(.access, Fixtures.workspaceId2)))
        for table in [StoreTable.messages, .threads, .outbox, .members, .agents, .reactions, .writes] {
            XCTAssertTrue(affects(ChangeKey(table, w)), "unscoped \(table) must reload")
        }
    }

    func testInboxNarrowsMessagesOnlyForASelectedChannel() {
        let channel = ChatInvalidation.inbox(workspaceId: w, channelId: c1)
        XCTAssertTrue(channel(ChangeKey(.messages, w, chatScope: .conversation(channelId: c1, threadId: "t1"))))
        XCTAssertFalse(channel(ChangeKey(.messages, w, chatScope: .conversation(channelId: c2, threadId: "t2"))))
        XCTAssertFalse(channel(ChangeKey(.messages, w, chatScope: .channelHistory(c1))), "catch-up cursors change no rows")
        XCTAssertTrue(channel(ChangeKey(.threads, w, chatScope: .conversation(channelId: c2, threadId: "t2"))), "a thread moved away is announced under its new channel")
        XCTAssertTrue(channel(ChangeKey(.messages, w)))
        for table in [StoreTable.viewStates, .scopes, .channels, .members, .agents, .access] { XCTAssertTrue(channel(ChangeKey(table, w)), "\(table)") }
        XCTAssertTrue(channel(ChangeKey(.profiles)))
        for table in [StoreTable.tasks, .docs, .files, .comments, .notifications, .reactions, .writes, .drafts] {
            XCTAssertFalse(channel(ChangeKey(table, w)), "the list does not read \(table)")
        }
        let scope = ChatInvalidation.inbox(workspaceId: w, channelId: nil)
        XCTAssertTrue(scope(ChangeKey(.messages, w, chatScope: .conversation(channelId: c2, threadId: "t2"))), "scope and home lists span channels")
    }

    func testRefreshReadsOnlyAffectedParts() {
        XCTAssertTrue(ChatRefresh(nil).everything, "first read of a query")
        XCTAssertTrue(ChatRefresh([ChangeKey(.access, w), ChangeKey(.reactions, w)]).everything, "removed records read everything")
        let reactions = ChatRefresh([ChangeKey(.reactions, w)])
        XCTAssertTrue(reactions.extras)
        XCTAssertFalse(reactions.people || reactions.messages || reactions.outbox || reactions.threads || reactions.channels)
        let directory = ChatRefresh([ChangeKey(.agents, w)])
        XCTAssertTrue(directory.people)
        XCTAssertFalse(directory.extras || directory.messages)
        XCTAssertTrue(ChatRefresh([ChangeKey(.profiles)]).people)
        XCTAssertTrue(ChatRefresh([ChangeKey(.messages, w, chatScope: .channelHistory(c1))]).messages)
    }

    /// A message moved to another channel is announced under its old conversation too, so the channel it left reloads.
    func testReparentedMessageReloadsTheChannelItLeft() async throws {
        let store = try LocalStore(directory: temporaryDirectory(), coalesceInterval: .milliseconds(5))
        let id = UUID().uuidString.lowercased()
        _ = try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: id, channelId: c1, body: "here", createdAt: "2026-11-01T00:00:00Z")])
        let w = w, c1 = c1
        let query = LiveQuery<[String]>(initial: [])
        var loads = 0
        query.onLoad = { _ in loads += 1 }
        query.start(store: store, matches: ChatInvalidation.channel(workspaceId: w, channelId: c1)) {
            try await store.reader.channelFeed(workspaceId: w, channelId: c1, limit: 50).map(\.message.body)
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value, ["here"])
        let before = loads
        _ = try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: c2, body: "elsewhere",
                                                                 createdAt: "2026-11-01T00:00:01Z")])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(loads, before, "another channel's message does not reload this one")
        _ = try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: id, channelId: c2, body: "moved", createdAt: "2026-11-01T00:00:00Z", updatedAt: "2026-11-01T00:00:05Z", rowVersion: 2, raw: Data(#"{"row_version":2}"#.utf8))])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value, [], "the channel the message left reloads and no longer shows it")
        query.stop()
    }
}

