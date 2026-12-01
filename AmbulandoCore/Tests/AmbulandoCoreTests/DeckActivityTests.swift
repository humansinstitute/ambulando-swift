import Foundation
import XCTest
@testable import AmbulandoCore

/// Deck's Inbox and Recent cards follow the web's projection (sol `autopilot-overview-manager.js`).
final class DeckActivityTests: XCTestCase {
    private let w = Fixtures.workspaceId
    private let otherChannel = "0617d526-0000-4000-8000-000000000003"

    private func sources() -> DeckActivity.Sources {
        var s = DeckActivity.Sources()
        s.now = ISO8601DateFormatter.tower.date(from: "2026-10-25T12:00:00.000Z")!
        s.channelScopes = [Fixtures.channel1: Fixtures.scopeA, Fixtures.channel2: Fixtures.scopeA, otherChannel: Fixtures.scopeB]
        s.threads = [
            .init(threadId: "t1", channelId: Fixtures.channel1, isThread: true, title: nil, rootBody: "Plan the launch\nmore", latestBody: "ok",
                  latestAt: "2026-10-24T10:00:00.000Z", messageCount: 3),
            .init(threadId: "t2", channelId: otherChannel, isThread: true, title: "Ops sync", rootBody: nil, latestBody: "done",
                  latestAt: "2026-10-24T12:00:00.000Z", messageCount: 1),
        ]
        s.tasks = [
            TaskRecord(workspaceId: w, id: "k-open", scopeId: Fixtures.scopeA, channelId: Fixtures.channel2, title: "Open task", description: nil,
                       state: "review", priority: "rock", assignedToNpub: nil, rowVersion: 1, createdAt: "2026-10-20T00:00:00.000Z", updatedAt: "2026-10-24T09:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "k-done-read", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, title: "Finished", description: nil,
                       state: "done", priority: "rock", assignedToNpub: nil, rowVersion: 1, createdAt: "2026-10-20T00:00:00.000Z", updatedAt: "2026-10-24T11:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "k-done-unread", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, title: "Finished unread", description: nil,
                       state: "done", priority: "rock", assignedToNpub: nil, rowVersion: 1, createdAt: "2026-10-20T00:00:00.000Z", updatedAt: "2026-10-24T08:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "k-archived", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, title: "Archived", description: nil,
                       state: "archived", priority: "rock", assignedToNpub: nil, rowVersion: 1, createdAt: "2026-10-20T00:00:00.000Z", updatedAt: "2026-10-24T13:00:00.000Z"),
        ]
        s.taskComments = ["k-open": .init(count: 2, latestAt: "2026-10-24T11:30:00.000Z")]
        s.docs = [DocRecord(workspaceId: w, id: "d1", scopeId: nil, channelId: Fixtures.channel1, storageObjectId: nil, title: "Spec", summary: "Draft",
                            rowVersion: 1, createdAt: "2026-10-20T00:00:00.000Z", updatedAt: "2026-10-23T00:00:00.000Z")]
        s.docComments = ["d1": .init(count: 1, latestAt: "2026-10-22T00:00:00.000Z")]
        s.files = [FileRecord(workspaceId: w, id: "f1", scopeId: Fixtures.scopeB, channelId: otherChannel, folderId: nil, storageObjectId: nil,
                              displayName: "plan.pdf", contentType: "application/pdf", sizeBytes: 10, sha256: nil,
                              createdAt: "2026-10-21T00:00:00.000Z", updatedAt: "2026-10-21T00:00:00.000Z")]
        s.viewStates = [
            ViewStateRecord(workspaceId: w, resourceType: .task, resourceId: "k-done-unread", scopeId: nil, channelId: nil, activityVersion: 2,
                            viewedActivityVersion: 1, updatedAt: ""),
            ViewStateRecord(workspaceId: w, resourceType: .thread, resourceId: "t1", scopeId: nil, channelId: nil, activityVersion: 4,
                            viewedActivityVersion: 3, updatedAt: ""),
        ]
        return s
    }

    func testHomeShowsEverythingNewestFirstWithTheWebsTaskRules() {
        let items = DeckActivity.inbox(sources(), context: .home)
        XCTAssertEqual(items.map(\.id), ["chat:t2", "task:k-open", "chat:t1", "task:k-done-unread", "document:d1", "file:f1"],
                       "done tasks only while unread, archived never; comments move a task up")
        let task = items.first { $0.recordId == "k-open" }!
        XCTAssertEqual(task.reason, "2 recent comments")
        XCTAssertEqual(task.activityAt, "2026-10-24T11:30:00.000Z")
        XCTAssertEqual(items.first { $0.recordId == "t1" }?.title, "Plan the launch", "a conversation's first line is its title")
        XCTAssertEqual(items.first { $0.recordId == "t1" }?.isUnread, true)
        XCTAssertEqual(items.first { $0.recordId == "d1" }?.reason, "1 unresolved comment")
    }

    func testScopeAndChannelNarrowTheFeed() {
        let scoped = DeckActivity.inbox(sources(), context: WorkContext(scopeId: Fixtures.scopeA))
        XCTAssertEqual(Set(scoped.map(\.recordId)), ["k-open", "t1", "k-done-unread", "d1"], "a record without a scope id uses its channel's scope")
        let channel = DeckActivity.inbox(sources(), context: WorkContext(scopeId: Fixtures.scopeA, channelId: Fixtures.channel2))
        XCTAssertEqual(channel.map(\.recordId), ["k-open"])
    }

    func testTypeTogglesAndSearchCombine() {
        let items = DeckActivity.inbox(sources(), context: .home)
        XCTAssertEqual(DeckActivity.filter(items, kinds: [.task], query: "").map(\.recordId), ["k-open", "k-done-unread"])
        XCTAssertEqual(DeckActivity.filter(items, kinds: Set(DeckActivity.Kind.allCases), query: "  OPS   sync ").map(\.recordId), ["t2"])
        XCTAssertTrue(DeckActivity.filter(items, kinds: [], query: "").isEmpty, "all types hidden shows nothing")
    }

    func testRecentChannelsKeepEachChannelsNewestConversationInScope() {
        let s = sources()
        let extra = DeckActivity.ThreadActivity(threadId: "t3", channelId: Fixtures.channel1, isThread: true, title: "Older", rootBody: nil,
                                                latestBody: "", latestAt: "2026-10-23T00:00:00.000Z", messageCount: 1)
        let all = DeckActivity.recentChannels(s.threads + [extra], scopeId: nil, channelScopes: s.channelScopes)
        XCTAssertEqual(all.map(\.threadId), ["t2", "t1"])
        let scoped = DeckActivity.recentChannels(s.threads + [extra], scopeId: Fixtures.scopeA, channelScopes: s.channelScopes)
        XCTAssertEqual(scoped.map(\.threadId), ["t1"])
    }

    func testStoreQueriesBuildConversationsAndCommentActivity() async throws {
        let h = try await ChatHarness.make()
        let thread = UUID().uuidString.lowercased(), root = UUID().uuidString.lowercased()
        try await h.store.writer.upsertMessages([
            MessageRecord(workspaceId: w, id: root, channelId: Fixtures.channel1, threadId: thread, threadSourceId: root, body: "Root post",
                          senderNpub: TestKeys.npub, createdAt: "2026-10-24T09:00:00.000Z"),
            MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: Fixtures.channel1, threadId: thread, threadSourceId: root,
                          body: "Latest reply", senderNpub: TestKeys.npub, createdAt: "2026-10-24T09:05:00.000Z"),
            MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: Fixtures.channel2, threadId: nil, body: "Loose post",
                          createdAt: "2026-10-24T08:00:00.000Z"),
        ])
        let rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: nil)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].threadId, thread)
        XCTAssertEqual(rows[0].rootBody, "Root post")
        XCTAssertEqual(rows[0].latestBody, "Latest reply")
        XCTAssertEqual(rows[0].messageCount, 2)
        XCTAssertFalse(rows[1].isThread, "a post without a thread opens its channel")
        let channelOnly = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [Fixtures.channel2])
        XCTAssertEqual(channelOnly.map(\.channelId), [Fixtures.channel2])

        let task = UUID().uuidString.lowercased()
        try await h.store.writer.upsertComments(workspaceId: w, [
            CommentRecord(workspaceId: w, id: UUID().uuidString.lowercased(), parent: .task, parentId: task, body: "mine", senderNpub: TestKeys.npub,
                          createdAt: "2026-10-24T10:00:00.000Z", updatedAt: "2026-10-24T10:00:00.000Z"),
            CommentRecord(workspaceId: w, id: UUID().uuidString.lowercased(), parent: .task, parentId: task, body: "theirs", senderNpub: "npub1other",
                          createdAt: "2026-10-24T11:00:00.000Z", updatedAt: "2026-10-24T11:00:00.000Z"),
        ])
        let activity = try await h.store.reader.deckCommentActivity(workspaceId: w, parent: .task, viewerNpub: TestKeys.npub)
        XCTAssertEqual(activity[task], .init(count: 1, latestAt: "2026-10-24T11:00:00.000Z"), "the viewer's own comments don't count")
    }

    func testInboxIncludesCanonicalThreadBeforeMessagesAreHydrated() async throws {
        let h = try await ChatHarness.make()
        let thread = UUID().uuidString.lowercased()
        let updated = "2026-10-24T12:00:00.000Z"
        try await h.store.writer.upsertThreads(workspaceId: w, [
            ThreadRecord(workspaceId: w, id: thread, channelId: Fixtures.channel1, sourceMessageId: nil,
                         title: "Launch discussion", latest: "Latest launch reply", updatedAt: updated)
        ])
        var rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [Fixtures.channel1])
        XCTAssertEqual(rows.map(\.threadId), [thread], "a thread hydrated from unread state must appear before its transcript is opened")
        XCTAssertEqual(rows.first?.latestAt, updated)
        XCTAssertEqual(rows.first?.latestBody, "Latest launch reply")
        let other = try await h.store.reader.deckThreads(workspaceId: w, channelIds: [Fixtures.channel2])
        XCTAssertTrue(other.isEmpty, "summary keeps its own channel boundary")
        try await h.store.writer.upsertMessages([
            MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: Fixtures.channel1,
                          threadId: thread, body: "Older cached reply", createdAt: "2026-10-24T09:00:00.000Z")
        ])
        rows = try await h.store.reader.deckThreads(workspaceId: w, channelIds: nil)
        XCTAssertEqual(rows.count, 1, "hydration must not duplicate the summary card")
        XCTAssertEqual(rows.first?.latestAt, updated, "old cached transcript must not hide newer canonical activity")
        try await h.store.writer.upsertThreads(workspaceId: w, [
            ThreadRecord(workspaceId: w, id: thread, channelId: Fixtures.channel1, sourceMessageId: nil,
                         title: "Launch discussion", archived: true, rowVersion: 2, updatedAt: updated, raw: Data("{\"record_state\":\"archived\"}".utf8))
        ])
        let archived = try await h.store.reader.deckThreads(workspaceId: w, channelIds: nil)
        XCTAssertTrue(archived.isEmpty, "archived summaries and their cached messages remain excluded")
    }

    // MARK: Five-day window, personal Done and source labels

    func testWindowBoundaryIsInclusiveAndUnreadableTimesAreKept() {
        let now = ISO8601DateFormatter.tower.date(from: "2026-10-25T12:00:00.000Z")!
        XCTAssertTrue(DeckActivity.withinWindow("2026-10-20T12:00:00.000Z", now: now), "exactly five days old is shown")
        XCTAssertFalse(DeckActivity.withinWindow("2026-10-20T11:59:59.999Z", now: now), "a millisecond older is not")
        XCTAssertTrue(DeckActivity.withinWindow("2026-10-24T00:00:00Z", now: now), "a stamp without fractions reads too")
        XCTAssertTrue(DeckActivity.withinWindow("not a time", now: now), "an unreadable stamp is kept, never silently hidden")
        var s = sources()
        s.now = ISO8601DateFormatter.tower.date(from: "2026-10-29T00:00:00.000Z")!   // t1 at 10-24T10:00 is 4.6 days old, f1 (10-21) is 8 days
        let windowed = DeckActivity.inbox(s, context: .home).map(\.recordId)
        XCTAssertFalse(windowed.contains("f1"))
        XCTAssertTrue(windowed.contains("t1"))
        s.now = ISO8601DateFormatter.tower.date(from: "2026-11-30T00:00:00.000Z")!
        XCTAssertTrue(DeckActivity.inbox(s, context: .home).isEmpty, "nothing in the last five days")
        XCTAssertEqual(DeckActivity.inbox(s, context: .home, windowed: false).count, 6, "Activity keeps the full history")
    }

    func testWindowKeepsScopeIsolationAndStableOrder() {
        var s = sources()
        s.now = ISO8601DateFormatter.tower.date(from: "2026-10-25T12:00:00.000Z")!
        s.threads.append(.init(threadId: "t0", channelId: Fixtures.channel1, isThread: true, title: "Same time", rootBody: nil, latestBody: "x",
                               latestAt: "2026-10-24T10:00:00.000Z", messageCount: 1))
        let a = DeckActivity.inbox(s, context: WorkContext(scopeId: Fixtures.scopeA)).map(\.id)
        XCTAssertEqual(a.filter { $0 == "chat:t0" || $0 == "chat:t1" }, ["chat:t0", "chat:t1"], "equal times order by id")
        XCTAssertFalse(a.contains("chat:t2"), "another scope's activity never shows")
        XCTAssertFalse(a.contains("file:f1"))
    }

    func testDismissalHidesUntilNewerActivityAndMarkUnreadBringsItBack() {
        func state(_ activity: Int, dismissed: Bool, through: Int?, unreadThrough: Int? = nil, inbox: Int? = 3) -> ViewStateRecord {
            var v = ViewStateRecord(workspaceId: w, resourceType: .thread, resourceId: "t1", scopeId: nil, channelId: nil, activityVersion: activity,
                                    viewedActivityVersion: activity, updatedAt: "")
            v.inboxVersion = inbox; v.inboxDismissed = dismissed; v.inboxDismissedActivityVersion = through; v.inboxUnreadActivityVersion = unreadThrough
            return v
        }
        func item(_ v: ViewStateRecord) -> DeckActivity.Item {
            var s = sources(); s.viewStates = [v]
            return DeckActivity.inbox(s, context: .home).first { $0.recordId == "t1" }!
        }
        XCTAssertTrue(item(state(4, dismissed: true, through: 4)).isDismissed)
        XCTAssertFalse(item(state(5, dismissed: true, through: 4)).isDismissed, "new activity after Done resurfaces the card even before Tower says so")
        XCTAssertFalse(item(state(4, dismissed: false, through: 4)).isDismissed, "only Tower's verdict dismisses")
        let unread = item(state(4, dismissed: false, through: nil, unreadThrough: 4))
        XCTAssertTrue(unread.isUnread, "marked unread shows unread although the cursor is read")
        XCTAssertFalse(unread.isDismissed)
        XCTAssertFalse(item(state(4, dismissed: false, through: nil)).isUnread)
    }

    func testSourceLabelsNameTheKindAndChannel() {
        let labels = [Fixtures.channel1: "design"]
        let items = DeckActivity.inbox(sources(), context: .home, windowed: false)
        func label(_ id: String) -> String { DeckActivity.sourceLabel(items.first { $0.recordId == id }!, channelLabels: labels) }
        XCTAssertEqual(label("t1"), "Thread · #design")
        XCTAssertEqual(label("t2"), "Thread · Unavailable channel", "a channel that cannot be named gets the neutral fallback")
        XCTAssertEqual(label("k-open"), "Task · Review · Unavailable channel")
        XCTAssertEqual(label("d1"), "Document · #design")
        XCTAssertEqual(label("f1"), "File · Unavailable channel")
        XCTAssertEqual(DeckActivity.updateLine(items.first { $0.recordId == "k-open" }!), "2 recent comments")
        XCTAssertEqual(DeckActivity.updateLine(items.first { $0.recordId == "t1" }!), "ok")
        XCTAssertEqual(DeckActivity.updateLine(items.first { $0.recordId == "d1" }!), "1 unresolved comment · Draft")
    }
}
