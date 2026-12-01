import Foundation
import XCTest
@testable import AmbulandoCore

/// The viewer's personal Done / Undo / Mark unread against Tower's `inbox_version` contract (capability `pg_resource_inbox_state`),
/// run against the sample Tower that emulates it.
final class InboxStateTests: XCTestCase {
    private func harness(inbox: Bool = true, activity: Int = 3, viewed: Int = 3) async throws -> (WorkHarness, String) {
        let h = try await WorkHarness.make()
        let thread = UUID().uuidString.lowercased()
        h.work.seedViewState(type: "thread", resource: thread, scope: Fixtures.scopeA, channel: Fixtures.channel1, activity: activity, viewed: viewed, attention: viewed, inbox: inbox)
        await h.sync.refreshInbox(h.connection, h.workspace); await h.engine.waitUntilIdle()
        return (h, thread)
    }

    private func local(_ h: WorkHarness, _ id: String) async throws -> ViewStateRecord {
        try await h.store.reader.viewState(workspaceId: h.workspace.id, type: .thread, id: id)!
    }

    private func change(_ h: WorkHarness, _ id: String, _ change: InboxChange) async throws {
        let state = try await local(h, id)
        var payload: [String: any Sendable] = ["resource_type": "thread", "resource_id": id, "expected_inbox_version": state.inboxVersion ?? 0]
        switch change {
        case .dismiss(let through): payload["dismissed_activity_version"] = through
        case .restore: payload["dismissed_activity_version"] = NSNull()
        case .markUnread: payload["unread"] = true
        }
        try await h.writes.submit(WriteIntent(kind: .inboxState, targetId: id, payload: payload), connection: h.connection, workspace: h.workspace)
        try await h.store.writer.applyInboxLocally(workspaceId: h.workspace.id, type: .thread, id: id, change: change)
    }

    func testOlderTowerCarriesNoInboxStateSoNoControlIsOffered() async throws {
        let (h, thread) = try await harness(inbox: false)
        let state = try await local(h, thread)
        XCTAssertNil(state.inboxVersion)
        XCTAssertFalse(state.supportsInbox)
        try await h.store.writer.applyInboxLocally(workspaceId: h.workspace.id, type: .thread, id: thread, change: .dismiss(throughActivityVersion: 3))
        let after = try await local(h, thread)
        XCTAssertFalse(after.isInboxDismissed, "a row without Tower's inbox state is never changed on the device alone")
    }

    func testDoneIsAppliedAtOnceThenConfirmedByTowerAndPersistsAcrossReload() async throws {
        let (h, thread) = try await harness()
        let v1 = try await local(h, thread).inboxVersion
        XCTAssertEqual(v1, 0)
        await h.chat.identity.lock()
        try await change(h, thread, .dismiss(throughActivityVersion: 3))
        var state = try await local(h, thread)
        XCTAssertTrue(state.isInboxDismissed, "hidden on this device before Tower answers")
        XCTAssertTrue(state.inboxLocal)
        XCTAssertEqual(state.inboxVersion, 1)
        XCTAssertFalse(state.unread, "Done never changes read")
        // A refresh carrying Tower's older state does not undo the optimistic change.
        try await h.store.writer.upsertViewStates(workspaceId: h.workspace.id, [try ViewStateRecord(raw: rawJSON(h.work.viewState(type: "thread", resource: thread)!))])
        let v2 = try await local(h, thread).isInboxDismissed
        XCTAssertTrue(v2)
        try await h.chat.identity.unlock(pin: TestKeys.pin)
        await h.drainWrites()
        let tower = h.work.viewState(type: "thread", resource: thread)!
        XCTAssertEqual(tower["inbox_dismissed_activity_version"] as? Int, 3)
        XCTAssertEqual(tower["inbox_dismissed"] as? Bool, true)
        XCTAssertEqual(tower["viewed_activity_version"] as? Int, 3, "Done sends no viewed change")
        state = try await local(h, thread)
        XCTAssertFalse(state.inboxLocal, "Tower's reply confirmed it")
        XCTAssertEqual(state.inboxVersion, 1)
        let pending = try await h.pending()
        XCTAssertTrue(pending.isEmpty)
        // "Reload": a fresh read of Tower's states keeps it hidden.
        await h.sync.refreshInbox(h.connection, h.workspace, force: true); await h.engine.waitUntilIdle()
        let v3 = try await local(h, thread).isInboxDismissed
        XCTAssertTrue(v3)
    }

    func testUndoRestoresWithExplicitNullAndNewActivityResurfaces() async throws {
        let (h, thread) = try await harness()
        try await change(h, thread, .dismiss(throughActivityVersion: 3)); await h.drainWrites()
        try await change(h, thread, .restore); await h.drainWrites()
        let tower = h.work.viewState(type: "thread", resource: thread)!
        XCTAssertTrue(tower["inbox_dismissed_activity_version"] is NSNull)
        XCTAssertEqual(tower["inbox_dismissed"] as? Bool, false)
        let v4 = try await local(h, thread).isInboxDismissed
        XCTAssertFalse(v4)

        try await change(h, thread, .dismiss(throughActivityVersion: 3)); await h.drainWrites()
        h.work.bumpActivity(type: "thread", resource: thread, activity: 4, attention: 4)
        await h.sync.refreshInbox(h.connection, h.workspace, force: true); await h.engine.waitUntilIdle()
        let state = try await local(h, thread)
        XCTAssertFalse(state.isInboxDismissed, "new activity after Done resurfaces the card")
        XCTAssertTrue(state.unread)
    }

    func testMarkUnreadSetsTowersOverrideClearsDismissalAndReadClearsIt() async throws {
        let (h, thread) = try await harness()
        try await change(h, thread, .dismiss(throughActivityVersion: 3)); await h.drainWrites()
        try await change(h, thread, .markUnread)
        var state = try await local(h, thread)
        XCTAssertFalse(state.isInboxDismissed, "Mark unread also brings a dismissed card back")
        XCTAssertTrue(state.inboxMarkedUnread)
        await h.drainWrites()
        let tower = h.work.viewState(type: "thread", resource: thread)!
        XCTAssertEqual(tower["inbox_unread_activity_version"] as? Int, 3)
        XCTAssertEqual(tower["inbox_unread"] as? Bool, true)
        XCTAssertEqual(tower["attention_unread"] as? Bool, false, "the raw attention counter is not touched")
        XCTAssertEqual(tower["viewed_activity_version"] as? Int, 3, "the viewed cursor is never lowered")
        state = try await local(h, thread)
        XCTAssertTrue(state.inboxMarkedUnread)

        // Reading it again ends the override locally at once and on Tower through the monotonic viewed write.
        try await h.store.writer.markViewedLocally(workspaceId: h.workspace.id, [(.thread, thread, 3)])
        let v5 = try await local(h, thread).inboxMarkedUnread
        XCTAssertFalse(v5)
        try await h.writes.submit(WriteIntent(kind: .viewMark, targetId: thread, payload: ["resources": [["resource_type": "thread", "resource_id": thread, "viewed_activity_version": 3] as [String: any Sendable]]]),
                                  connection: h.connection, workspace: h.workspace)
        await h.drainWrites()
        XCTAssertTrue(h.work.viewState(type: "thread", resource: thread)!["inbox_unread_activity_version"] is NSNull)
    }

    func testVersionConflictAdoptsTowersStateAndRefusalRevertsTheOptimisticChange() async throws {
        let (h, thread) = try await harness()
        // Another device dismissed it first: this device's write carries a stale version.
        let stale = try await local(h, thread)
        var other: [String: Any] = h.work.viewState(type: "thread", resource: thread)!
        other["inbox_version"] = 5; other["inbox_dismissed_activity_version"] = 3
        h.work.replaceViewState(type: "thread", resource: thread, other)
        try await h.writes.submit(WriteIntent(kind: .inboxState, targetId: thread,
                                              payload: ["resource_type": "thread", "resource_id": thread, "expected_inbox_version": stale.inboxVersion ?? 0, "unread": true]),
                                  connection: h.connection, workspace: h.workspace)
        try await h.store.writer.applyInboxLocally(workspaceId: h.workspace.id, type: .thread, id: thread, change: .markUnread)
        await h.drainWrites()
        var state = try await local(h, thread)
        XCTAssertEqual(state.inboxVersion, 5, "Tower's current state is adopted, not blindly retried")
        XCTAssertTrue(state.isInboxDismissed)
        let pending = try await h.pending()
        XCTAssertTrue(pending.isEmpty)

        // A refusal drops the optimistic change and the write.
        try await h.writes.submit(WriteIntent(kind: .inboxState, targetId: thread,
                                              payload: ["resource_type": "thread", "resource_id": thread, "expected_inbox_version": 5, "dismissed_activity_version": 99]),
                                  connection: h.connection, workspace: h.workspace)
        try await h.store.writer.applyInboxLocally(workspaceId: h.workspace.id, type: .thread, id: thread, change: .dismiss(throughActivityVersion: 99))
        await h.drainWrites()
        state = try await local(h, thread)
        XCTAssertFalse(state.inboxLocal)
        let afterRefusal = try await h.pending()
        XCTAssertTrue(afterRefusal.isEmpty, "a personal view preference is dropped, not left failed")
        await h.sync.refreshInbox(h.connection, h.workspace, force: true); await h.engine.waitUntilIdle()
        let v6 = try await local(h, thread).inboxDismissedActivityVersion
        XCTAssertEqual(v6, 3, "the next refresh shows Tower's state")
    }
}
