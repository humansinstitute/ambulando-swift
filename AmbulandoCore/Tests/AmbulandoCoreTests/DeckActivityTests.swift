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

    func testWindowBoundaryIsInclusiveAndUnreadableOrFutureTimesAreNotShown() {
        let now = ISO8601DateFormatter.tower.date(from: "2026-10-25T12:00:00.000Z")!
        XCTAssertTrue(DeckActivity.withinWindow("2026-10-20T12:00:00.000Z", now: now), "exactly five days old is shown")
        XCTAssertFalse(DeckActivity.withinWindow("2026-10-20T11:59:59.999Z", now: now), "a millisecond older is not")
        XCTAssertTrue(DeckActivity.withinWindow("2026-10-24T00:00:00Z", now: now), "a stamp without fractions reads too")
        XCTAssertFalse(DeckActivity.withinWindow("not a time", now: now), "an unreadable stamp is not shown in the five-day views (shared vectors)")
        XCTAssertFalse(DeckActivity.withinWindow("2026-10-25T12:00:00.001Z", now: now), "a stamp after Tower's now is not shown")
        XCTAssertTrue(DeckActivity.withinWindow("2026-10-25T12:00:00.000Z", now: now), "now itself is shown")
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

    func testFileCardsTakeUnreadAndDismissalFromTheirOwnViewStateOnlyWhereTowerKeepsOne() {
        var s = sources()
        func file() -> DeckActivity.Item { DeckActivity.inbox(s, context: .home, windowed: false).first { $0.recordId == "f1" }! }
        XCTAssertFalse(file().isUnread, "no file state (older Tower): a plain card with no controls")
        XCTAssertFalse(file().isDismissed)
        var v = ViewStateRecord(workspaceId: w, resourceType: .file, resourceId: "f1", scopeId: nil, channelId: nil, activityVersion: 5, viewedActivityVersion: 3, updatedAt: "")
        v.inboxVersion = 0
        s.viewStates = [v]
        XCTAssertTrue(file().isUnread, "a comment or replacement moved activity past the viewed cursor")
        v.inboxDismissed = true; v.inboxDismissedActivityVersion = 5
        s.viewStates = [v]
        XCTAssertTrue(file().isDismissed)
        v = ViewStateRecord(workspaceId: w, resourceType: .file, resourceId: "f1", scopeId: nil, channelId: nil, activityVersion: 6, viewedActivityVersion: 3, updatedAt: "")
        v.inboxVersion = 1; v.inboxDismissed = true; v.inboxDismissedActivityVersion = 5
        s.viewStates = [v]
        XCTAssertFalse(file().isDismissed, "new file activity resurfaces a dismissed card")
        let resources = DeckActivity.readResources([v], kinds: [.file], context: .home, channelScopes: [:])
        XCTAssertEqual(resources.map(\.id), ["file:f1"])
    }

    func testAViewStateOfAnUnknownTypeIsNotDecodedAndAFileOneIs() throws {
        func raw(_ type: String) -> Data {
            try! JSONSerialization.data(withJSONObject: ["workspace_id": w, "resource_type": type, "resource_id": UUID().uuidString.lowercased(), "activity_version": 2, "viewed_activity_version": 1])
        }
        XCTAssertThrowsError(try ViewStateRecord(raw: raw("hologram")))
        XCTAssertEqual(try ViewStateRecord(raw: raw("file")).resourceType, .file)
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

    /// The web planner's source-join vectors (`sol/tests/fixtures/app-data/inbox-joins.v1.json`, contract ambulando-inbox-source-join v1,
    /// SHA256 88d81805…): the derived dismissed / unread verdicts and the five-day window. Authorization, deletion, archive and scope
    /// cases are the store's and the sources' (a record that is gone, archived or unreadable has no card), covered by the other tests here.
    func testTheSharedSourceJoinVectorsGiveTheSameVerdicts() throws {
        let fixture = AppDataParityTests.load("inbox-joins.v1.json")
        XCTAssertEqual(fixture["contract"] as? String, "ambulando-inbox-source-join")
        let now = Date(timeIntervalSince1970: Double(fixture["now"] as! Int) / 1000)
        for v in fixture["vectors"] as! [[String: Any]] {
            let name = v["name"] as! String, source = v["source"] as! [String: Any], state = v["state"] as! [String: Any]
            guard source["authorized"] as? Bool == true, source["deleted_at"] == nil, source["archived_at"] == nil, source["scope_id"] as? String == fixture["scopeId"] as? String else {
                XCTAssertTrue(v["expected"] is NSNull, name); continue
            }
            let shown = DeckActivity.withinWindow(source["activity_at"] as! String, now: now)
            guard let expected = v["expected"] as? [String: Bool] else { XCTAssertFalse(shown, name); continue }
            XCTAssertTrue(shown, name)
            var record = ViewStateRecord(workspaceId: w, resourceType: .task, resourceId: source["resource_id"] as! String, scopeId: nil, channelId: nil,
                                         activityVersion: Int(source["activity_version"] as! String)!, viewedActivityVersion: Int(state["viewed_activity_version"] as! String)!,
                                         attentionActivityVersion: Int(source["attention_activity_version"] as! String)!, updatedAt: "")
            record.setInbox(0, dismissedThrough: (state["inbox_dismissed_activity_version"] as? String).flatMap(Int.init), unreadOverride: (state["inbox_unread_activity_version"] as? String).flatMap(Int.init))
            XCTAssertEqual(record.isInboxDismissed, expected["inbox_dismissed"], name)
            XCTAssertEqual(record.inboxUnreadFlag, expected["inbox_unread"], name)
        }
    }

    func testAWithheldFileKeepsItsSourceCardVisibleWithNoControlsEvenWithAStoredDismissal() {
        var s = sources()
        var held = ViewStateRecord(workspaceId: w, resourceType: .file, resourceId: "f1", scopeId: nil, channelId: nil, activityVersion: 5, viewedActivityVersion: 5, updatedAt: "")
        held.inboxDismissed = true; held.inboxDismissedActivityVersion = 5     // the stored private state is kept ...
        held.inboxVersion = nil                                                // ... but its activity is no longer proven, so the controls are held
        s.viewStates = [held]
        let card = DeckActivity.inbox(s, context: .home, windowed: false).first { $0.recordId == "f1" }
        XCTAssertNotNil(card); XCTAssertFalse(card!.isDismissed, "a stale dismissal never hides a card whose activity is unproven")
        XCTAssertFalse(held.supportsInbox, "no Done / Mark unread is offered")
        held.inboxVersion = 3; s.viewStates = [held]
        XCTAssertTrue(DeckActivity.inbox(s, context: .home, windowed: false).first { $0.recordId == "f1" }!.isDismissed, "with a live capture the stored dismissal applies again")
    }

    // MARK: Unified Deck (in_progress limit, All/Unread/Mine, avatar, overdue, day sections)

    func testInProgressCountsStrictlyInProgressOnlyAndCapsAtFiveIndependentOfWindow() {
        var s = DeckActivity.Sources()
        s.now = ISO8601DateFormatter.tower.date(from: "2026-10-25T12:00:00.000Z")!
        s.channelScopes = [Fixtures.channel1: Fixtures.scopeA, Fixtures.channel2: Fixtures.scopeA, otherChannel: Fixtures.scopeB]
        // 7 in_progress tasks across channels (including one older than 5 days!) plus non-in_progress states.
        let liveThreadId = UUID().uuidString.lowercased()
        s.tasks = [
            TaskRecord(workspaceId: w, id: "ip-1", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, threadId: liveThreadId,
                       title: "Agent task", description: nil, state: "in_progress", priority: "rock", assignedToNpub: "npub1rick",
                       rowVersion: 1, createdAt: "2026-10-01T00:00:00.000Z", updatedAt: "2026-10-10T09:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-2", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Old in progress", description: nil, state: "in_progress", priority: "pebble", assignedToNpub: "npub1ana",
                       rowVersion: 1, createdAt: "2026-09-01T00:00:00.000Z", updatedAt: "2026-10-02T09:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-3", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Comment bumped", description: nil, state: "in_progress", priority: "sand", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-01T00:00:00.000Z", updatedAt: "2026-10-12T09:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-4", scopeId: Fixtures.scopeA, channelId: Fixtures.channel2,
                       title: "Channel 2 work", description: nil, state: "in_progress", priority: "sand", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-24T08:00:00.000Z", updatedAt: "2026-10-24T08:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-5", scopeId: Fixtures.scopeB, channelId: otherChannel,
                       title: "Other scope work", description: nil, state: "in_progress", priority: "sand", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-24T10:00:00.000Z", updatedAt: "2026-10-24T10:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-6", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Sixth in progress", description: nil, state: "in_progress", priority: "sand", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-23T10:00:00.000Z", updatedAt: "2026-10-23T10:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "ip-7", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Seventh in progress", description: nil, state: "in_progress", priority: "sand", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-22T10:00:00.000Z", updatedAt: "2026-10-22T10:00:00.000Z"),
            // Non-in_progress states must NEVER be counted!
            TaskRecord(workspaceId: w, id: "not-ip-ready", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Ready task", description: nil, state: "ready", priority: "rock", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-25T11:00:00.000Z", updatedAt: "2026-10-25T11:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "not-ip-review", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Review task", description: nil, state: "review", priority: "rock", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-25T11:30:00.000Z", updatedAt: "2026-10-25T11:30:00.000Z"),
            TaskRecord(workspaceId: w, id: "not-ip-today", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Today task", description: nil, state: "today", priority: "rock", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-25T11:45:00.000Z", updatedAt: "2026-10-25T11:45:00.000Z"),
            TaskRecord(workspaceId: w, id: "not-ip-done", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                       title: "Done task", description: nil, state: "done", priority: "rock", assignedToNpub: nil,
                       rowVersion: 1, createdAt: "2026-10-25T11:50:00.000Z", updatedAt: "2026-10-25T11:50:00.000Z"),
        ]
        // Comment bumps ip-3 to the top!
        s.taskComments = ["ip-3": .init(count: 1, latestAt: "2026-10-25T10:00:00.000Z")]
        // Live agent activity on ip-1's linked thread bumps ip-1 to #1 and marks it actively worked on!
        let activityRaw = try! JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString.lowercased(), "workspace_id": w, "channel_id": Fixtures.channel1,
            "thread_id": liveThreadId, "activity_id": "act-1", "visibility": "user_visible", "sequence": 1,
            "agent_npub": "npub1rick", "state": "working", "lease_health": "live",
            "lease_expires_at": "2026-10-25T12:15:00.000Z", "updated_at": "2026-10-25T11:55:00.000Z"
        ])
        s.activities = [try! AgentActivityRecord(raw: activityRaw)]

        let workspaceSummary = DeckActivity.inProgressTasks(s, context: .home, limit: 5)
        XCTAssertEqual(workspaceSummary.totalCount, 7, "strictly counts in_progress tasks only, ignoring ready/review/today/done")
        XCTAssertEqual(workspaceSummary.visible.count, 5, "caps visible rows at 5")
        XCTAssertEqual(workspaceSummary.visible.map(\.id), ["ip-1", "ip-3", "ip-5", "ip-4", "ip-6"], "ordered by most recent meaningful activity")
        XCTAssertTrue(workspaceSummary.visible[0].isAgentWorking(at: s.now), "distinguishes genuinely active agent work")
        XCTAssertEqual(workspaceSummary.visible[0].workingAgentNpub, "npub1rick")
        XCTAssertFalse(workspaceSummary.visible[1].isAgentWorking(at: s.now))

        let channelSummary = DeckActivity.inProgressTasks(s, context: WorkContext(scopeId: Fixtures.scopeA, channelId: Fixtures.channel1), limit: 5)
        XCTAssertEqual(channelSummary.totalCount, 5)
        XCTAssertTrue(channelSummary.visible.contains(where: { $0.id == "ip-2" }), "older than 5 days remains discoverable in In progress")
        XCTAssertFalse(channelSummary.visible.contains(where: { $0.id == "ip-4" || $0.id == "ip-5" }), "channel-scoped only")
    }

    func testScopeFilterAllUnreadMineAndWorkspaceAvatarAndOverdue() throws {
        var s = sources()
        s.viewerNpub = TestKeys.npub
        s.threads = [
            .init(threadId: "t-mine", channelId: Fixtures.channel1, isThread: true, title: "My thread", rootBody: nil, latestBody: "hi",
                  latestAt: "2026-10-24T12:00:00.000Z", messageCount: 3, latestSenderNpub: TestKeys.npub, viewerParticipated: true),
            .init(threadId: "t-other", channelId: Fixtures.channel1, isThread: true, title: "Other thread", rootBody: nil, latestBody: "yo",
                  latestAt: "2026-10-24T11:00:00.000Z", messageCount: 2, latestSenderNpub: "npub1other", viewerParticipated: false),
        ]
        s.tasks = [
            TaskRecord(workspaceId: w, id: "k-assigned", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, title: "Assigned to me",
                       description: nil, state: "in_progress", priority: "rock", assignedToNpub: TestKeys.npub, rowVersion: 1,
                       createdAt: "2026-10-24T09:00:00.000Z", updatedAt: "2026-10-24T09:00:00.000Z"),
            TaskRecord(workspaceId: w, id: "k-other", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, title: "Someone else",
                       description: nil, state: "ready", priority: "sand", assignedToNpub: "npub1other", rowVersion: 1,
                       createdAt: "2026-10-24T08:00:00.000Z", updatedAt: "2026-10-24T08:00:00.000Z"),
        ]
        s.viewStates = [
            ViewStateRecord(workspaceId: w, resourceType: .thread, resourceId: "t-other", scopeId: nil, channelId: nil, activityVersion: 3,
                            viewedActivityVersion: 1, updatedAt: ""),
            ViewStateRecord(workspaceId: w, resourceType: .document, resourceId: "d1", scopeId: nil, channelId: nil, activityVersion: 2,
                            viewedActivityVersion: 2, attentionActivityVersion: nil, mentionActivityVersion: 2, updatedAt: ""),
        ]
        let items = DeckActivity.inbox(s, context: .home)
        XCTAssertEqual(Set(DeckActivity.filter(items, kinds: Set(DeckActivity.Kind.allCases), scope: .unread, query: "").map(\.recordId)), ["t-other"])
        XCTAssertEqual(Set(DeckActivity.filter(items, kinds: Set(DeckActivity.Kind.allCases), scope: .mine, query: "").map(\.recordId)), ["t-mine", "k-assigned", "d1"])
        XCTAssertEqual(items.first { $0.recordId == "t-mine" }?.replyCount, 2)

        // WorkspaceRecord real avatar URL parsing
        let wsRaw = try JSONSerialization.data(withJSONObject: [
            "identity": ["workspace_id": w, "app_npub": TestKeys.npub],
            "label": "Studio",
            "avatar_url": "https://cdn.example.com/studio.png"
        ])
        let ws = try WorkspaceRecord(raw: wsRaw)
        XCTAssertEqual(ws.avatarURL, "https://cdn.example.com/studio.png")
        XCTAssertEqual(ws.logoSources.count, 1)

        let noAvatarRaw = try JSONSerialization.data(withJSONObject: [
            "identity": ["workspace_id": w, "app_npub": TestKeys.npub],
            "label": "Plain"
        ])
        XCTAssertTrue(try WorkspaceRecord(raw: noAvatarRaw).logoSources.isEmpty)

        // GoalFormat overdue & compact progress + daySection
        let today = ISO8601DateFormatter.tower.date(from: "2026-12-14T12:00:00.000Z")!
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertTrue(GoalFormat.isOverdue("2026-12-13", today: today, calendar: utc))
        XCTAssertFalse(GoalFormat.isOverdue("2026-12-14", today: today, calendar: utc))
        XCTAssertFalse(GoalFormat.isOverdue("2026-12-18", today: today, calendar: utc))
        XCTAssertEqual(DeckActivity.daySection("2026-12-14T08:00:00.000Z", now: today, calendar: utc), "Today")
        XCTAssertEqual(DeckActivity.daySection("2026-12-13T08:00:00.000Z", now: today, calendar: utc), "Yesterday")
        XCTAssertEqual(DeckActivity.daySection("2026-12-11T08:00:00.000Z", now: today, calendar: utc), "Friday")
    }

    func testLocalDayGroupsRollOverAndFollowLocaleAndZone() throws {
        let now = try Date.ISO8601FormatStyle().parse("2026-12-14T00:30:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        calendar.locale = Locale(identifier: "fr_FR")
        let stamp = "2026-12-13T23:30:00.123Z"
        XCTAssertEqual(DeckActivity.daySection(stamp, now: now, calendar: calendar), "Yesterday")
        XCTAssertEqual(DeckActivity.daySection("2026-12-11T08:00:00Z", now: now, calendar: calendar), "vendredi")
        XCTAssertEqual(DeckActivity.daySection("bad", now: now, calendar: calendar), "Earlier")
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Australia/Perth"))
        XCTAssertEqual(DeckActivity.daySection(stamp, now: now, calendar: calendar), "Today")
        XCTAssertEqual(DeckActivity.daySection(stamp, now: now.addingTimeInterval(86400), calendar: calendar), "Yesterday")

        for (count, span) in [(50, 5), (200, 5), (50, 1)] {
            let items = (0..<count).map { index in
                DeckActivity.Item(kind: .chat, recordId: "\(index)", channelId: nil, scopeId: nil,
                    title: "", subtitle: "", reason: "",
                    activityAt: "2026-12-\(span == 1 ? 11 : 14 - index % span)T00:00:00.000Z",
                    isUnread: false, workingUntil: nil, taskState: nil, searchText: "")
            }
            var samples: [Duration] = []
            for _ in 0..<21 {
                let start = ContinuousClock.now
                let groups = DeckActivity.groupedByDay(items[...], now: now, calendar: calendar)
                samples.append(ContinuousClock.now - start)
                XCTAssertEqual(groups.count, span)
                XCTAssertEqual(groups.first?.items.map(\.recordId), stride(from: 0, to: count, by: span).map(String.init))
            }
            print("Deck \(count) rows across \(span) days median \(samples.sorted()[10])")
        }
    }

    func testDescriptorAvatarAndFeatureFallbackInBothInitializers() throws {
        let raw = try JSONSerialization.data(withJSONObject: [
            "identity": ["workspace_id": w, "app_npub": TestKeys.npub],
            "descriptor": ["avatar_url": " https://cdn.example.com/logo.png ",
                           "metadata": ["feature_flags": ["enabled": true, "disabled": false]]]
        ])
        let decoded = try WorkspaceRecord(raw: raw)
        let direct = WorkspaceRecord(id: w, appNpub: TestKeys.npub, label: "Studio", slug: nil,
                                     towerBaseURL: nil, role: nil, ownerNpub: nil, raw: raw)
        for record in [decoded, direct] {
            XCTAssertEqual(record.avatarURL, "https://cdn.example.com/logo.png")
            XCTAssertEqual(record.logoSources.count, 1)
            XCTAssertTrue(record.isFeatureEnabled("enabled"))
            XCTAssertFalse(record.isFeatureEnabled("disabled"))
        }
    }
}
