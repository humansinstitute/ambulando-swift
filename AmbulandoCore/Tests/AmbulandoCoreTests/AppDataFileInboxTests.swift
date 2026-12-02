import Foundation
import XCTest
@testable import AmbulandoCore

/// File inbox cards behind an approved provider selection. The selection here is an injected fixture (alias, header), never production's.
final class AppDataFileInboxTests: XCTestCase {
    typealias H = AppDataHarness
    let table = "resource_view_states", files = "file_resource_view_states"
    let now = ISO8601DateFormatter().date(from: "2026-11-03T10:00:00Z")!
    override func setUp() { AppDataSourceSelections.setFiles(.init(alias: "file_revisions", profileHeader: "3")) }
    override func tearDown() { AppDataSourceSelections.setFiles(nil); Task { await AppDataSourceTokens.shared.invalidateAll() } }

    private func state(_ w: AppDataWorld, _ id: String) async throws -> WriteState? { try await w.winnsStore.reader.writeItem(id: id)?.state }

    private func seedFile(_ w: AppDataWorld, _ f: String, activity: Int = 12) async throws {
        var state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .file, resourceId: f, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: activity, viewedActivityVersion: 0, attentionActivityVersion: activity, rowVersion: 0, updatedAt: "2026-11-02T10:00:00.000Z")
        state.inboxVersion = 0
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: false)
    }

    private func world() async throws -> AppDataWorld {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 2; w.winns.served = [table, files]
        return w
    }

    private func pages(_ parent: String, _ revisions: [(String, Bool)], parentRevision: String) -> [Data] {
        func body(_ rows: [[String: Any]], after: String?, complete: Bool) -> Data {
            try! JSONSerialization.data(withJSONObject: ["head": "h1", "rows": rows, "after": after as Any? ?? NSNull(), "complete": complete, "completeness": "complete_retained", "recovery": "full_recapture"])
        }
        let parentRow: [String: Any] = ["source_role": "parent", "source_id": parent, "parent_id": parent, "revision": parentRevision, "deleted": false]
        let children = revisions.enumerated().map { (i, c) -> [String: Any] in ["source_role": "child", "source_id": H.uuid(7000 + i), "parent_id": parent, "revision": c.0, "deleted": c.1] }
        return [body([parentRow], after: "p1", complete: false), body(children, after: nil, complete: true)]
    }

    private func file(_ id: String, updated: String = "2026-11-02T10:00:00.000Z") -> FileRecord {
        FileRecord(workspaceId: Fixtures.workspaceId2, id: id, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, folderId: nil, storageObjectId: nil, displayName: "plan.pdf",
                   contentType: "application/pdf", sizeBytes: 10, sha256: nil, createdAt: updated, updatedAt: updated)
    }

    func testAFileCardGetsItsExactTokenAndItsStoredInboxStateAndAWithheldCaptureGetsNoCard() async throws {
        let w = try await world()
        let ok = H.uuid(8001), refused = H.uuid(8002), unknown = H.uuid(8003)
        w.winns.snapshotPages[ok] = pages(ok, [("5", true)], parentRevision: "7")            // 7 + 5 (a deleted comment still counts)
        w.winns.snapshotPages[refused] = pages(refused, [("1", false)], parentRevision: "2"); w.winns.snapshotRefusals[refused] = (409, "retention_incomplete")
        var stored = H.viewData(ok, viewed: "3", type: "file"); stored["inbox_version"] = 2; stored["inbox_dismissed_activity_version"] = "12"; stored["inbox_unread_activity_version"] = NSNull()
        w.winns.external(files, id: H.uuid(8010), data: stored)
        let states = await (try w.api(w.winnsConnection)).fileInboxStates(files: [file(ok), file(refused), file(unknown)], workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        XCTAssertEqual(states.map(\.resourceId), [ok], "a refused or unknown capture has no card; nothing partial is shown")
        let s = try XCTUnwrap(states.first)
        XCTAssertEqual(s.activityVersion, 12); XCTAssertEqual(s.viewedActivityVersion, 3)
        XCTAssertEqual(s.inboxVersion, 2); XCTAssertTrue(s.isInboxDismissed, "dismissed through the token it showed")
        XCTAssertTrue(w.winns.recorded.filter { $0.path.contains("/sources/") }.count >= 2)
        XCTAssertEqual(w.winnsTypedPaths().count, 0, "no typed call")
        let cached = await AppDataSourceTokens.shared.fresh(ok)
        XCTAssertEqual(cached, 12, "a complete capture is remembered for the commands"); let refusedToken = await AppDataSourceTokens.shared.fresh(refused)
        XCTAssertNil(refusedToken, "a withheld capture proves nothing")
    }

    func testOnlyFilesInsideTheFiveDayWindowSpendTheCaptureBudgetNewestFirst() async throws {
        let w = try await world()
        let recent = H.uuid(8020), older = H.uuid(8021), stale = H.uuid(8022)
        for f in [recent, older, stale] { w.winns.snapshotPages[f] = pages(f, [], parentRevision: "2") }
        let states = await (try w.api(w.winnsConnection)).fileInboxStates(
            files: [file(stale, updated: "2026-10-01T10:00:00.000Z"), file(older, updated: "2026-11-01T10:00:00.000Z"), file(recent, updated: "2026-11-02T10:00:00.000Z")],
            workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now, limit: 1)
        XCTAssertEqual(states.map(\.resourceId), [recent], "the budget goes to the newest eligible file; a file outside the window is never captured")
        XCTAssertFalse(w.winns.recorded.contains { $0.path.contains("/sources/") && ($0.body?["parent_id"] as? String) == stale })
    }

    func testNoSelectionMeansNoFileCardsAndNoSnapshotRequest() async throws {
        AppDataSourceSelections.setFiles(nil)
        let w = try await world()
        let states = await (try w.api(w.winnsConnection)).fileInboxStates(files: [file(H.uuid(8004))], workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        XCTAssertTrue(states.isEmpty)
        XCTAssertFalse(w.winns.recorded.contains { $0.path.contains("/sources/") })
    }

    func testAFileCommandWritesTheFilePartitionAtTheRenderedActivityAndNeverTheLegacyTable() async throws {
        let w = try await world()
        let f = H.uuid(8005)
        try await seedFile(w, f)
        await AppDataSourceTokens.shared.store(f, token: 12, head: "h1")
        // The card rendered activity 12; the state has since moved to 15, but the command decides against what was rendered.
        try await seedFile(w, f, activity: 15)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-unread", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "unread": true, "observed_activity_version": 12]))
        try await w.winnsSender.drain(w.winnsConnection)
        let row = try XCTUnwrap(w.winns.rowsOf(files).first)
        XCTAssertEqual(row["resource_type"] as? String, "file"); XCTAssertEqual(row["inbox_unread_activity_version"] as? String, "12", "rendered, not send-time, activity")
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty, "a file row never enters the legacy table")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-read", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: f, payload: [
            "resources": [["resource_type": "file", "resource_id": f, "viewed_activity_version": 12] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        let after = try XCTUnwrap(w.winns.rowsOf(files).first)
        XCTAssertTrue(after["inbox_unread_activity_version"] is NSNull); XCTAssertEqual(after["viewed_activity_version"] as? String, "12"); XCTAssertEqual(after["inbox_version"] as? Int, 2)
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty); XCTAssertEqual(w.winnsTypedPaths().count, 0)
    }

    func testAFileCommandWithoutAFreshCaptureOrSelectionIsHeldRetryableNeverDroppedAndNeverBlocksATask() async throws {
        let w = try await world()
        let f = H.uuid(8006)
        try await seedFile(w, f)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-held", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "dismissed_activity_version": 12, "observed_activity_version": 12]))
        try await w.winnsSender.drain(w.winnsConnection)
        let held = try await state(w, "file-held")
        XCTAssertEqual(held, .retrying, "no fresh complete capture: the exact attempt is kept, not failed and not dropped")
        XCTAssertEqual(w.winnsWrites(), 0)
        // The same queue still serves a task.
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "task-done", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        try await w.winnsSender.drain(w.winnsConnection)
        let taskState = try await state(w, "task-done")
        XCTAssertNil(taskState, "a task command is delivered although a file command is held")
        XCTAssertEqual(w.winns.rowsOf(table).count, 1)
        // The capture completes (a hint's refresh): the held command is delivered with its original decision.
        await AppDataSourceTokens.shared.store(f, token: 12, head: "h1")
        try await w.winnsStore.writer.retryWrite(id: "file-held", force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let delivered = try await state(w, "file-held")
        XCTAssertNil(delivered)
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_dismissed_activity_version"] as? String, "12")
    }

    func testAHintInvalidatesTheTokenBeforeAnyRefreshAndHoldsTheCommand() async throws {
        let w = try await world()
        let f = H.uuid(8007)
        try await seedFile(w, f)
        await AppDataSourceTokens.shared.store(f, token: 12, head: "h1")
        await AppDataSourceTokens.shared.invalidate(f)        // what a source hint does first
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-after-hint", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "dismissed_activity_version": 12, "observed_activity_version": 12]))
        try await w.winnsSender.drain(w.winnsConnection)
        let held = try await state(w, "file-after-hint")
        XCTAssertEqual(held, .retrying); XCTAssertEqual(w.winnsWrites(), 0)
    }

    func testTheDecidedRequestIsStoredBeforeTheSendAndALostResponseResendsTheSameBytesAndId() async throws {
        let w = try await world()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-lost", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let first = try await state(w, "done-lost")
        XCTAssertEqual(first, .retrying, "the response was lost after the commit")
        let stored = try await w.winnsStore.reader.writeItem(id: "done-lost")?.request
        XCTAssertNotNil(stored, "the exact request was stored durably before the send")
        let sentBody = w.winns.recorded.last { $0.path.contains("/rows/") }?.body
        // Another device changes an unrelated column meanwhile; the retry still resends the stored request (same id, same bytes) and replays the receipt.
        w.winns.external(table, id: w.winns.rowsOf(table).first!["id"] as! String, data: ["viewed_activity_version": "9"])
        try await w.winnsStore.writer.retryWrite(id: "done-lost", force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let resent = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }
        XCTAssertEqual(resent.count, 2)
        XCTAssertEqual(AppDataCodec.canonicalJSON(resent[0].body as Any), AppDataCodec.canonicalJSON(resent[1].body as Any), "identical bytes and mutation id: \(String(describing: sentBody))")
        XCTAssertEqual(w.winns.rowsOf(table).first?["inbox_version"] as? Int, 1, "applied once")
    }
}
