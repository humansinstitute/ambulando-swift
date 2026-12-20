import Foundation
import XCTest
@testable import AmbulandoCore

/// File inbox cards on the generic route: the file's private state token is its CURRENT row_version (comments never move it).
final class AppDataFileInboxTests: XCTestCase {
    typealias H = AppDataHarness
    let table = "resource_view_states", files = "file_resource_view_states"
    let now = ISO8601DateFormatter().date(from: "2026-11-03T10:00:00Z")!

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

    private func card(_ api: TowerAPI, _ f: FileRecord) async throws -> ViewStateRecord {
        let states = await api.fileInboxStates(files: [f], workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        return try XCTUnwrap(states.first)
    }

    private func file(_ id: String, updated: String = "2026-11-02T10:00:00.000Z", rowVersion: Int = 12, archived: Bool = false) -> FileRecord {
        FileRecord(workspaceId: Fixtures.workspaceId2, id: id, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, folderId: nil, storageObjectId: nil, displayName: "plan.pdf",
                   contentType: "application/pdf", sizeBytes: 10, sha256: nil, archived: archived, rowVersion: rowVersion, createdAt: updated, updatedAt: updated)
    }

    func testAFileCardTokenIsItsCurrentRowVersionJoinedToTheStoredInboxStateWithNoSourceRequest() async throws {
        let w = try await world()
        let ok = H.uuid(8001), archived = H.uuid(8002), unversioned = H.uuid(8003)
        var stored = H.viewData(ok, viewed: "3", type: "file"); stored["inbox_version"] = 2; stored["inbox_dismissed_activity_version"] = "12"; stored["inbox_unread_activity_version"] = NSNull()
        w.winns.external(files, id: H.uuid(8010), data: stored)
        let states = await (try w.api(w.winnsConnection)).fileInboxStates(files: [file(ok, rowVersion: 12), file(archived, archived: true), file(unversioned, rowVersion: 0)],
                                                                         workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        XCTAssertEqual(states.map(\.resourceId), [ok], "an archived file or one without a row version has no card")
        let s = try XCTUnwrap(states.first)
        XCTAssertEqual(s.activityVersion, 12, "the file's row_version"); XCTAssertEqual(s.viewedActivityVersion, 3)
        XCTAssertEqual(s.inboxVersion, 2); XCTAssertTrue(s.isInboxDismissed, "dismissed through the token it showed")
        XCTAssertTrue(w.winns.recorded.allSatisfy { !$0.path.contains("/sources/") }, "no source-snapshot request")
        XCTAssertEqual(w.winnsTypedPaths().count, 0, "no typed call")
    }

    /// The same stored dismissal: a comment-only change leaves the row version (so the state), an edit or new revision moves it and resurfaces the card.
    func testACommentOnlyChangeKeepsTheDismissalAndAFileEditResurfacesIt() async throws {
        let w = try await world()
        let f = H.uuid(8004)
        var stored = H.viewData(f, viewed: "12", type: "file"); stored["inbox_version"] = 1; stored["inbox_dismissed_activity_version"] = "12"; stored["inbox_unread_activity_version"] = NSNull()
        w.winns.external(files, id: H.uuid(8011), data: stored)
        let api = try w.api(w.winnsConnection)
        let same = await api.fileInboxStates(files: [file(f, updated: "2026-11-02T11:00:00.000Z", rowVersion: 12)], workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        XCTAssertTrue(try XCTUnwrap(same.first).isInboxDismissed, "a comment does not move the row version, so the dismissal still holds")
        let edited = await api.fileInboxStates(files: [file(f, updated: "2026-11-02T12:00:00.000Z", rowVersion: 13)], workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now)
        XCTAssertEqual(try XCTUnwrap(edited.first).activityVersion, 13)
        XCTAssertFalse(try XCTUnwrap(edited.first).isInboxDismissed, "a new row version outruns the stored dismissal")
        XCTAssertTrue(try XCTUnwrap(edited.first).unread, "and the card is unread again")
    }

    func testOnlyFilesInsideTheFiveDayWindowGetCardsNewestFirstWithinTheLimit() async throws {
        let w = try await world()
        let recent = H.uuid(8020), older = H.uuid(8021), stale = H.uuid(8022)
        let states = await (try w.api(w.winnsConnection)).fileInboxStates(
            files: [file(stale, updated: "2026-10-01T10:00:00.000Z"), file(older, updated: "2026-11-01T10:00:00.000Z"), file(recent, updated: "2026-11-02T10:00:00.000Z")],
            workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub, now: now, limit: 1)
        XCTAssertEqual(states.map(\.resourceId), [recent], "the newest eligible file within the limit; a file outside the window has no card")
    }

    func testMarkAllUsesTheCapturedFileVersionInThePersonalPartition() async throws {
        let w = try await world()
        let id = H.uuid(8090)
        try await seedFile(w, id)
        let states = try await w.winnsStore.reader.viewStates(workspaceId: w.winnsWorkspace.id)
        let snapshot = DeckInboxSnapshot(viewStates: Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) }))
        try await seedFile(w, id, activity: 15)
        let result = try await w.winnsSender.markAllDeckRead(snapshot: snapshot, channelId: Fixtures.channel1,
                                                           connection: w.winnsConnection, workspace: w.winnsWorkspace)
        XCTAssertEqual(result.total, 1)
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(w.winns.rowsOf(files).first?["viewed_activity_version"] as? String, "12")
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty)
        let saved = try await w.winnsStore.reader.viewState(workspaceId: w.winnsWorkspace.id, type: .file, id: id)
        XCTAssertEqual(saved?.unread, true)
    }

    func testAFileCommandWritesTheFilePartitionAtTheRenderedActivityAndNeverTheLegacyTable() async throws {
        let w = try await world()
        let f = H.uuid(8005)
        try await seedFile(w, f)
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

    func testAFileCommandIsDeliveredWithoutAnyCaptureAndNeverBlocksATask() async throws {
        let w = try await world()
        let f = H.uuid(8006)
        try await seedFile(w, f)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-done", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "dismissed_activity_version": 12, "observed_activity_version": 12]))
        try await w.winnsSender.drain(w.winnsConnection)
        let delivered = try await state(w, "file-done")
        XCTAssertNil(delivered, "the same command as any card: no capture is needed")
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_dismissed_activity_version"] as? String, "12")
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "task-done", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        try await w.winnsSender.drain(w.winnsConnection)
        let taskState = try await state(w, "task-done")
        XCTAssertNil(taskState)
        XCTAssertEqual(w.winns.rowsOf(table).count, 1); XCTAssertEqual(w.winns.rowsOf(files).count, 1, "file and task rows stay in their own partitions")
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

    /// A file command whose response was lost resends the exact stored bytes and mutation id, and the server applies it once.
    func testAFileCommandWithALostResponseResendsTheExactStoredRequestAndAppliesOnce() async throws {
        let w = try await world()
        let f = H.uuid(8030)
        try await seedFile(w, f)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-lost", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "dismissed_activity_version": 12, "observed_activity_version": 12]))
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let first = try await state(w, "file-lost")
        XCTAssertEqual(first, .retrying, "committed, response lost")
        let stored = try await w.winnsStore.reader.writeItem(id: "file-lost")?.request
        try await w.winnsStore.writer.retryWrite(id: "file-lost", force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w, "file-lost")
        XCTAssertNil(done)
        XCTAssertNotNil(stored, "the decided request was stored durably before the first send")
        let sends = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }
        XCTAssertEqual(sends.count, 2)
        XCTAssertEqual(AppDataCodec.canonicalJSON(sends[0].body as Any), AppDataCodec.canonicalJSON(sends[1].body as Any))
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_version"] as? Int, 1, "applied once")
    }

    /// A read that ends an unread override moves the stored inbox token; the next Mark unread must be decided against THAT token, not the one the card had before the read.
    func testTheLocalInboxTokenFollowsTheStoredOneAfterAReadSoTheNextCommandIsNotStale() async throws {
        let w = try await world()
        let f = H.uuid(8040)
        try await seedFile(w, f)
        func enqueue(_ id: String, _ payload: [String: any Sendable]) async throws {
            var full = payload; full["resource_type"] = "file"; full["resource_id"] = f
            _ = try await w.winnsStore.writer.enqueueWrite(id: id, connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: full))
            try await w.winnsSender.drain(w.winnsConnection)
        }
        try await enqueue("m1", ["expected_inbox_version": 0, "unread": true, "observed_activity_version": 12])
        _ = try await w.winnsStore.writer.enqueueWrite(id: "r1", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: f, payload: [
            "resources": [["resource_type": "file", "resource_id": f, "viewed_activity_version": 12] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        let local = try await w.winnsStore.reader.viewState(workspaceId: Fixtures.workspaceId2, type: .file, id: f)
        XCTAssertEqual(local?.inboxVersion, 2, "after unread (1) and the read that ended it (2) the local token equals the stored one")
        XCTAssertNil(local?.inboxUnreadActivityVersion)
        // The next Mark unread uses the card's current token (2) and is written, not swallowed as a stale conflict.
        try await enqueue("m2", ["expected_inbox_version": 2, "unread": true, "observed_activity_version": 12])
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_version"] as? Int, 3)
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_unread_activity_version"] as? String, "12")
    }

    /// End to end: Done at the row version the card showed, then a file edit. The command stores the token it saw; the next projection at the new row version resurfaces the card.
    func testEditAfterDoneResurfacesTheFileCardThroughTheStoredCommand() async throws {
        let w = try await world()
        let f = H.uuid(8060), api = try w.api(w.winnsConnection)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-then-edit", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: f, payload: [
            "resource_type": "file", "resource_id": f, "expected_inbox_version": 0, "dismissed_activity_version": 12, "observed_activity_version": 12]))
        try await seedFile(w, f)
        try await w.winnsSender.drain(w.winnsConnection)
        let at12 = try await card(api, file(f, rowVersion: 12))
        XCTAssertTrue(at12.isInboxDismissed)
        let at13 = try await card(api, file(f, rowVersion: 13))
        XCTAssertFalse(at13.isInboxDismissed, "the edit outruns the stored dismissal"); XCTAssertTrue(at13.unread)
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_dismissed_activity_version"] as? String, "12", "no rewrite of the stored state was needed")
    }

    /// A stored cursor above the file's current row version (only a sum-style token from an earlier source-provider fixture could produce one) is preserved exactly: reading
    /// the projection never writes, clamps or rebases it. Stated plainly: such a card stays dismissed until the row version passes the stored cursor.
    func testAStoredCursorAboveTheCurrentRowVersionIsPreservedAndNeverNormalizedOnRead() async throws {
        let w = try await world()
        let f = H.uuid(8061)
        var stored = H.viewData(f, viewed: "40", type: "file"); stored["inbox_version"] = 3; stored["inbox_dismissed_activity_version"] = "40"; stored["inbox_unread_activity_version"] = NSNull()
        w.winns.external(files, id: H.uuid(8062), data: stored)
        let api = try w.api(w.winnsConnection)
        let before = w.winns.rowsOf(files)
        for version in [12, 13, 39] {
            let state = try await card(api, file(f, rowVersion: version))
            XCTAssertEqual(state.inboxDismissedActivityVersion, 40, "the stored cursor is shown as stored"); XCTAssertTrue(state.isInboxDismissed)
        }
        let passed = try await card(api, file(f, rowVersion: 41))
        XCTAssertFalse(passed.isInboxDismissed)
        XCTAssertEqual(w.winns.rowsOf(files).count, before.count)
        XCTAssertEqual(w.winns.recorded.filter { $0.method != "GET" && !$0.path.hasSuffix("/query") }.count, 0, "reads wrote nothing")
        XCTAssertEqual(w.winns.rowsOf(files).first?["inbox_dismissed_activity_version"] as? String, "40")
    }

    /// Typed (legacy) file states never reach a generic workspace's cards: the overlay drops them and the file partition is the only source.
    func testTypedFileStatesAreDroppedByTheGenericOverlay() {
        let typed = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .file, resourceId: H.uuid(8063), scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 99, viewedActivityVersion: 0, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        XCTAssertTrue(TowerAPI.overlay([typed], views: [:], profile: .v53).isEmpty)
    }
}
