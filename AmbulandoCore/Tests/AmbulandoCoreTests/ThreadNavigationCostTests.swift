import XCTest
import SQLite3
@testable import AmbulandoCore

private extension StoreReader {
    /// Run the actual markViewed lookup with a deterministic work budget on the shared reader.
    func navigationState(workspace: String, id: String) throws -> ViewStateRecord? {
        var ticks = 0
        return try withUnsafeMutablePointer(to: &ticks) { counter in
            sqlite3_progress_handler(db.handle, 100, { context in
                let value = context!.assumingMemoryBound(to: Int.self)
                value.pointee += 1
                return value.pointee > 100 ? 1 : 0
            }, counter)
            defer {
                sqlite3_progress_handler(db.handle, 0, nil, nil)
                print("NAVIGATION_STATE sqliteInstructions<\((counter.pointee + 1) * 100)")
            }
            return try viewState(workspaceId: workspace, type: .thread, id: id)
        }
    }
}

final class ThreadNavigationCostTests: XCTestCase {
    func testOpeningOneThreadDoesNotScanWorkspaceReadStates() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let states = (0..<4_121).map { i in
            ViewStateRecord(workspaceId: h.workspace.id, resourceType: .thread, resourceId: "thread-\(i)",
                scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, activityVersion: 9,
                viewedActivityVersion: 2, attentionActivityVersion: 8, mentionActivityVersion: 7,
                channelMentionsOnly: true, rowVersion: 3, updatedAt: "2026-11-30")
        }
        try await h.store.writer.upsertViewStates(workspaceId: h.workspace.id, states)
        let start = ContinuousClock.now
        let baseline = try await h.store.reader.viewState(workspaceId: h.workspace.id, type: .thread, id: "thread-4120")
        print("NAVIGATION_STATE unboundedLookup=\(start.duration(to: .now)) result=\(baseline != nil)")
        let row = try await h.store.reader.navigationState(workspace: h.workspace.id, id: "thread-4120")
        print("NAVIGATION_STATE lookup=\(start.duration(to: .now)) rows=4121")
        XCTAssertEqual(row, states.last)
        let missing = try await h.store.reader.navigationState(workspace: h.workspace.id, id: "missing")
        XCTAssertNil(missing)
        let foreign = try await h.store.reader.navigationState(workspace: Fixtures.workspaceId2, id: "thread-4120")
        XCTAssertNil(foreign)
    }
}

extension ThreadNavigationCostTests {
    func testUnchangedNotificationPollsDoNotRepeat23PageInboxSnapshot() async throws {
        let h = try await NotificationHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        h.transport.setHandler { request in
            if request.url!.path.hasSuffix("/resource-view-states") {
                let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                let page = Int(q?.first { $0.name == "cursor" }?.value ?? "0") ?? 0
                Thread.sleep(forTimeInterval: 0.005) // Fixed per-page latency; request count is the deterministic assertion.
                return (200, ["states": [], "next_cursor": page < 22 ? String(page + 1) : NSNull() as Any, "has_more": page < 22])
            }
            return try h.tower.handler()(request)
        }
        let start = ContinuousClock.now
        for _ in 0..<3 {
            _ = try await h.run()
            await h.chat.engine.waitUntilIdle()
        }
        func pages() -> Int { h.transport.recorded.filter { $0.url!.path.hasSuffix("/resource-view-states") }.count }
        print("NAVIGATION_INBOX polls=3 pages=\(pages()) elapsed=\(start.duration(to: .now))")
        XCTAssertEqual(pages(), 23, "unchanged notification polls reuse a complete baseline")
        h.tower.put()
        _ = try await h.run(); await h.chat.engine.waitUntilIdle()
        XCTAssertEqual(pages(), 46, "new notification changes must reconcile read states")
        _ = try await h.run(force: true); await h.chat.engine.waitUntilIdle()
        XCTAssertEqual(pages(), 69, "explicit refresh always reconciles")
    }

    func testMissingChannelFilesDoesNotTrapCursorOrEraseCachedWork() async throws {
        let h = try await LiveHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        try await h.store.writer.saveEventCursor(connectionId: h.connection.id, workspaceId: h.workspace.id, FakeEventTower.cursor(0))
        try await h.store.writer.saveDraft(h.chat.target(), Draft(text: "retained draft", mentions: []))
        let message = h.chat.tower.seed(channel: Fixtures.channel1, body: "valid event")
        h.tower.emit("file", id: UUID().uuidString.lowercased(), channel: Fixtures.channel2)
        h.tower.emit("message", id: message["id"] as? String)
        h.transport.setHandler { request in
            if request.url!.path.hasSuffix("/channels/" + Fixtures.channel2 + "/files") {
                return (400, ["code": "resource-not-found"])
            }
            return try h.tower.handler()(request)
        }
        let start = ContinuousClock.now
        _ = try await h.sync.pollEvents(h.connection, h.workspace, pages: 1)
        print("NAVIGATION_CATCHUP missingChannel=\(start.duration(to: .now))")
        let cursor = try await h.cursor()
        XCTAssertEqual(cursor, FakeEventTower.cursor(2))
        let cached = try await h.store.reader.message(workspaceId: h.workspace.id, id: message["id"] as! String)
        XCTAssertEqual(cached?.body, "valid event")
        let draft = try await h.store.reader.draft(h.chat.target())
        XCTAssertEqual(draft?.text, "retained draft")
    }
}

extension ThreadNavigationCostTests {
    func testOtherChannelFileErrorsKeepCursorAndRecover() async throws {
        for status in [400, 401, 403, 404, 500] {
            let h = try await LiveHarness.make()
            defer { try? FileManager.default.removeItem(at: h.chat.directory) }
            try await h.store.writer.saveEventCursor(connectionId: h.connection.id, workspaceId: h.workspace.id, FakeEventTower.cursor(0))
            h.tower.emit("file", id: UUID().uuidString.lowercased(), channel: Fixtures.channel2)
            h.transport.setHandler { request in
                if request.url!.path.hasSuffix("/channels/" + Fixtures.channel2 + "/files") {
                    return (status, ["code": "validation_error"])
                }
                return try h.tower.handler()(request)
            }
            do { _ = try await h.sync.pollEvents(h.connection, h.workspace, pages: 1); XCTFail("must replay \(status)") }
            catch TowerError.http(let actual, _, _) { XCTAssertEqual(actual, status) }
            let held = try await h.cursor(); XCTAssertEqual(held, FakeEventTower.cursor(0))
            h.transport.setHandler { request in
                if request.url!.path.hasSuffix("/file-folders") { return (200, ["folders": []]) }
                return try h.tower.handler()(request)
            }
            _ = try await h.sync.pollEvents(h.connection, h.workspace, pages: 1)
            let recovered = try await h.cursor(); XCTAssertEqual(recovered, FakeEventTower.cursor(1))
        }
    }

    func testCreateThreadAndOpenExistingThreadUseBoundedChatRequests() async throws {
        let h = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let start = ContinuousClock.now
        _ = try await h.outbox.send(text: "new conversation", mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        let feed = try await h.store.reader.channelFeed(workspaceId: h.workspace.id, channelId: Fixtures.channel1, limit: 50)
        let thread = try XCTUnwrap(feed.first?.message.threadId)
        print("NAVIGATION_CREATE accepted=\(start.duration(to: .now)) posts=\(h.tower.recordedPosts.count)")
        XCTAssertEqual(h.tower.recordedPosts.count, 1)
        let before = h.tower.recordedGets.count
        let opened = ContinuousClock.now
        await h.sync.refreshThread(h.connection, h.workspace, channelId: Fixtures.channel1, threadId: thread)
        await h.engine.waitUntilIdle()
        let rows = try await h.store.reader.threadMessages(workspaceId: h.workspace.id, threadId: thread, limit: 50)
        print("NAVIGATION_OPEN loaded=\(opened.duration(to: .now)) gets=\(h.tower.recordedGets.count - before)")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(h.tower.recordedGets.count - before, 2, "one transcript page and metadata, no workspace sweep")
        XCTAssertEqual(h.tower.recordedPosts.count, 1, "opening never creates another thread")
    }
}
