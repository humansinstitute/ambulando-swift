#if os(macOS)
import Foundation
import XCTest
@testable import AmbulandoCore

final class MacDeckSelectionTests: XCTestCase {
    private func row(_ kind: DeckActivity.Kind, _ id: String) -> DeckActivity.Item {
        .init(kind: kind, recordId: id, channelId: Fixtures.channel1, scopeId: Fixtures.scopeA,
              title: id, subtitle: "", reason: "", activityAt: "", isUnread: false,
              workingUntil: nil, taskState: kind == .task ? "new" : nil, searchText: "")
    }

    func testMarkAllUsesUnloadedCursorsAndPreservesNewActivityAcrossRefresh() async throws {
        let h = try await WorkHarness.make()
        let task = UUID().uuidString.lowercased(), file = UUID().uuidString.lowercased()
        let thread = UUID().uuidString.lowercased(), doc = UUID().uuidString.lowercased()
        for (type, id) in [("task", task), ("file", file), ("thread", thread), ("document", doc)] {
            h.work.seedViewState(type: type, resource: id, scope: Fixtures.scopeA,
                                 channel: id == doc ? Fixtures.channel2 : Fixtures.channel1,
                                 activity: 3, viewed: 1, attention: 3, inbox: true)
        }
        func refresh() async throws -> DeckInboxSnapshot {
            await h.sync.refreshInbox(h.connection, h.workspace, force: true)
            await h.engine.waitUntilIdle()
            return try await DeckInboxLoader.load(store: h.store, workspaceId: h.workspace.id,
                                                  context: .home, viewer: h.connection.signerNpub, origin: nil)
        }
        var before = try await refresh()
        let foreign = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task,
                                      resourceId: UUID().uuidString.lowercased(), scopeId: Fixtures.scopeA,
                                      channelId: Fixtures.channel1, activityVersion: 2, viewedActivityVersion: 0,
                                      attentionActivityVersion: 2, rowVersion: 1, updatedAt: "")
        before.viewStates[foreign.id] = foreign
        XCTAssertTrue(before.items.isEmpty)
        h.work.bumpActivity(type: "thread", resource: thread, activity: 4, attention: 4)
        h.work.inject(.status(403, "forbidden"), matching: "/resource-view-states/task/" + task)
        let channel = try await h.writes.markAllDeckRead(snapshot: before, channelId: Fixtures.channel1,
                                                       connection: h.connection, workspace: h.workspace)
        XCTAssertEqual(channel.total, 3)
        XCTAssertEqual(Set(channel.failures.keys), ["task:" + task])
        let after = try await refresh()
        XCTAssertEqual(after.viewStates["thread:" + thread]?.viewedActivityVersion, 3)
        XCTAssertEqual(after.viewStates["thread:" + thread]?.unread, true)
        XCTAssertEqual(after.viewStates["task:" + task]?.unread, true)
        XCTAssertEqual(after.viewStates["file:" + file]?.unread, false)
        XCTAssertEqual(after.viewStates["document:" + doc]?.unread, true)
        let remaining = try await h.store.reader.unreadChannelIds(workspaceId: h.workspace.id)
        XCTAssertEqual(remaining, [Fixtures.channel1, Fixtures.channel2])
        let workspace = try await h.writes.markAllDeckRead(snapshot: after, channelId: nil,
                                                         connection: h.connection, workspace: h.workspace)
        XCTAssertEqual(workspace.total, 3)
        XCTAssertTrue(workspace.failures.isEmpty, "\(workspace.failures)")
        let final = try await refresh()
        let badges = try await h.store.reader.unreadChannelIds(workspaceId: h.workspace.id)
        XCTAssertTrue(badges.isEmpty)
        XCTAssertFalse(final.viewStates.values.contains(where: { $0.unread || $0.needsAttention }))
    }

    func testToggleFilterRefreshCancelAndDoubleSubmit() {
        let rows = DeckActivity.Kind.allCases.map { row($0, "same") }
        var selection: MacDeckSelection? = .init()
        for item in rows { selection?.toggle(item.id) }
        XCTAssertEqual(selection?.ids.count, 4)
        selection?.toggle(rows[0].id)
        selection?.reconcile(Set(rows.prefix(3).map(\.id)))
        XCTAssertEqual(selection?.ids.count, 2)
        XCTAssertEqual(selection?.begin(rows + rows).count, 2)
        XCTAssertEqual(selection?.begin(rows).count, 0)
        selection?.finish(total: 2, failures: [rows[1].id: "denied"])
        XCTAssertEqual(selection?.ids, [rows[1].id])
        XCTAssertTrue(selection?.message?.contains("1 of 2") == true)
        selection = nil
        XCTAssertNil(selection)
    }

    func testChatDoneDenialLeavesCardUnreadAndRetryDoesNotConsumeNewReply() async throws {
        let h = try await WorkHarness.make()
        let chat = row(.chat, UUID().uuidString.lowercased())
        h.work.seedViewState(type: "thread", resource: chat.recordId, scope: Fixtures.scopeA,
                             channel: Fixtures.channel1, activity: 3, viewed: 1, attention: 3, inbox: true)
        await h.sync.refreshInbox(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        func current() async throws -> ViewStateRecord {
            let state = try await h.store.reader.viewState(workspaceId: h.workspace.id, type: .thread, id: chat.recordId)
            return try XCTUnwrap(state)
        }
        let selected = try await current()
        func done() async -> [String: String] {
            await h.writes.applyDeckAction(.done, rows: [chat], states: [chat.id: selected], history: false,
                                           connection: h.connection, workspace: h.workspace)
        }
        h.work.inject(.status(403, "forbidden"), matching: "/thread/\(chat.recordId)/inbox")
        let denied = await done()
        XCTAssertNotNil(denied[chat.id])
        let unchanged = try await current()
        XCTAssertFalse(unchanged.isInboxDismissed)
        XCTAssertEqual(unchanged.viewedActivityVersion, 1)
        h.work.bumpActivity(type: "thread", resource: chat.recordId, activity: 4, attention: 4)
        let retry = await done()
        XCTAssertTrue(retry.isEmpty, "\(retry)")
        let saved = try await current()
        XCTAssertEqual(saved.viewedActivityVersion, 3)
        XCTAssertEqual(saved.inboxDismissedActivityVersion, 3)
        XCTAssertTrue(saved.underlyingUnread)
        XCTAssertFalse(saved.isInboxDismissed)
    }

    func testMixedDonePersistsRefreshesAndRetriesOnlyDenial() async throws {
        let h = try await WorkHarness.make()
        let a = h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Denied")
        let b = h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Allowed")
        let rows = [row(.task, a), row(.task, b)] + [DeckActivity.Kind.chat, .document, .file].map {
            row($0, UUID().uuidString.lowercased())
        }
        for item in rows {
            h.work.seedViewState(type: item.kind == .chat ? "thread" : item.kind.rawValue, resource: item.recordId,
                                 scope: Fixtures.scopeA, channel: Fixtures.channel1, activity: 3, viewed: 1, attention: 3, inbox: true)
        }
        await h.sync.refreshInbox(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        func states() async throws -> [String: ViewStateRecord] {
            let list = try await h.store.reader.viewStates(workspaceId: h.workspace.id)
            return Dictionary(uniqueKeysWithValues: rows.compactMap { item in
                list.first { $0.resourceId == item.recordId }.map { (item.id, $0) }
            })
        }
        h.work.inject(.status(403, "forbidden"), matching: "/tasks/\(a)/state")
        let failed = await h.writes.applyDeckAction(.done, rows: rows + rows, states: try await states(),
                                                    history: false, connection: h.connection, workspace: h.workspace)
        XCTAssertEqual(Set(failed.keys), [rows[0].id], "\(failed)")
        XCTAssertTrue(failed[rows[0].id]?.contains("permission") == true)
        XCTAssertEqual(h.work.task(a)?["state"] as? String, "new")
        XCTAssertEqual(h.work.task(b)?["state"] as? String, "done")
        await h.sync.refreshTasks(h.connection, h.workspace, channelId: Fixtures.channel1, force: true)
        await h.engine.waitUntilIdle()
        let local = try await h.store.reader.task(workspaceId: h.workspace.id, id: b)
        XCTAssertEqual(local?.taskState, .done)
        let after = try await states()
        XCTAssertFalse(after[rows[0].id]?.isInboxDismissed == true)
        XCTAssertEqual(after[rows[0].id]?.viewedActivityVersion, 1)
        XCTAssertEqual(after[rows[1].id]?.viewedActivityVersion, 3)
        for item in rows.dropFirst(2) { XCTAssertEqual(after[item.id]?.isInboxDismissed, true) }
        XCTAssertEqual(after[rows[2].id]?.viewedActivityVersion, 3)
        XCTAssertEqual(after[rows[2].id]?.underlyingUnread, false)
        for item in rows.suffix(2) { XCTAssertEqual(after[item.id]?.viewedActivityVersion, 1) }
        let retry = await h.writes.applyDeckAction(.done, rows: [rows[0]], states: after, history: false,
                                                   connection: h.connection, workspace: h.workspace)
        XCTAssertTrue(retry.isEmpty, "\(retry)")
        XCTAssertEqual(h.work.task(a)?["state"] as? String, "done")
        for action in [MacDeckSelection.Action.unread, .read] {
            let errors = await h.writes.applyDeckAction(action, rows: rows, states: try await states(), history: false,
                                                        connection: h.connection, workspace: h.workspace)
            XCTAssertTrue(errors.isEmpty, "\(errors)")
            let refreshed = try await states()
            for item in rows { XCTAssertEqual(refreshed[item.id]?.inboxMarkedUnread, action == .unread) }
        }
    }
}
#endif
