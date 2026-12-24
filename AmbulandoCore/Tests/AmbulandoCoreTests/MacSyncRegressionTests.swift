import Foundation
import XCTest
@testable import AmbulandoCore

/// Regression tests for Mac sync fixes (385 generic file inbox & mixed live events,
/// 398 MacAgentDefinitions scheduling/coalescing/gating/bootstrap, and 380 RoutineRequestReceiver).
final class MacSyncRegressionTests: XCTestCase {
    typealias H = AppDataHarness

    private static func makeFile(_ id: String, workspace: String = Fixtures.workspaceId2,
                                 channel: String = Fixtures.channel1, rowVersion: Int = 12,
                                 archived: Bool = false, updated: String = "2026-12-20T10:00:00.000Z") -> FileRecord {
        FileRecord(
            workspaceId: workspace, id: id, scopeId: Fixtures.scopeA, channelId: channel,
            folderId: nil, storageObjectId: nil, displayName: "doc-\(id.prefix(6)).pdf",
            contentType: "application/pdf", sizeBytes: 128, sha256: nil, archived: archived,
            rowVersion: rowVersion, createdAt: updated, updatedAt: updated,
            raw: Fixtures.json(["id": id, "workspace_id": workspace, "channel_id": channel,
                                "row_version": rowVersion, "archived": archived, "updated_at": updated])
        )
    }

    private static func makeBoundary(origin: String = "https://nstack.example",
                                     workspaceId: String) throws -> WorkspaceBoundary {
        let connection = ConnectionRecord(origin: try TowerOrigin(origin), signerNpub: TestKeys.npub, towerNpub: nil)
        let workspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(workspaceId, label: "WS")))
        return try WorkspaceBoundary(connection: connection, workspace: workspace)
    }

    private static func makeDevice(id: String = UUID().uuidString.lowercased(),
                                   name: String = "Mac",
                                   revoked: Bool = false,
                                   modelIds: [String]? = nil,
                                   reportedAt: String? = nil) throws -> WorkspaceRoutineDevice {
        let keyHex = try XCTUnwrap(NostrKeys.publicKeyHex(npub: TestKeys.npub))
        let bytes = try XCTUnwrap(Data(hex: keyHex))
        let fp = SHA256Hex.of(bytes)
        var obj: [String: CoreJSON] = [
            "binding_id": .string(id),
            "executor_id": .string(id),
            "device_suite": .string("nostr-v1"),
            "name": .string(name),
            "public_key": .string(keyHex),
            "signer_npub": .string(TestKeys.npub),
            "verified_fingerprint": .string(fp),
            "revoked": .bool(revoked),
            "group_ids": .array([])
        ]
        if let modelIds {
            obj["model_ids"] = .array(modelIds.map(CoreJSON.string))
        }
        if let reportedAt {
            obj["models_reported_at"] = .string(reportedAt)
        }
        return try WorkspaceRoutineDevice(.object(obj))
    }

    // MARK: - 385: Mixed batch failure/retry, chat unread early publish, stale good file preservation, cursor safety

    func testMixedBatchPublishesChatUnreadBeforeFileFailureAndRetriesWithoutDroppingCursor() async throws {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 2
        w.winns.served = ["resource_view_states", "file_resource_view_states"]
        let workspace = w.winnsWorkspace
        let connection = w.winnsConnection
        let winnsOrigin = try TowerOrigin(connection.origin)

        let existingFileId = H.uuid(8501)
        let newFileId = H.uuid(8502)
        let threadId = H.uuid(8503)
        let messageId = H.uuid(8504)
        let scope = try ScopeRecord(raw: Fixtures.json(Fixtures.scope(Fixtures.scopeA, workspace: workspace.id, name: "Work")))
        let ch1 = try ChannelRecord(raw: Fixtures.json(Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, workspace: workspace.id, name: "files")))
        let ch2 = try ChannelRecord(raw: Fixtures.json(Fixtures.channel(Fixtures.channel2, scope: Fixtures.scopeA, workspace: workspace.id, name: "chat")))
        try await w.winnsStore.writer.upsertScopes(workspaceId: workspace.id, [scope], complete: true)
        try await w.winnsStore.writer.upsertChannels(workspaceId: workspace.id, scopeId: Fixtures.scopeA, [ch1, ch2], complete: true)

        try await w.winnsStore.writer.upsertFiles(workspaceId: workspace.id, [Self.makeFile(existingFileId, rowVersion: 12)])
        var existingFileState = ViewStateRecord(
            workspaceId: workspace.id, resourceType: .file, resourceId: existingFileId,
            scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
            activityVersion: 12, viewedActivityVersion: 5, attentionActivityVersion: 12,
            rowVersion: 0, updatedAt: "2026-12-20T09:00:00.000Z"
        )
        existingFileState.setInbox(2, dismissedThrough: nil, unreadOverride: nil)
        try await w.winnsStore.writer.upsertViewStates(workspaceId: workspace.id, [existingFileState], complete: false)
        try await w.winnsStore.writer.saveEventCursor(connectionId: connection.id, workspaceId: workspace.id, "c1")

        var storedExisting = H.viewData(existingFileId, viewed: "5", type: "file")
        storedExisting["inbox_version"] = 2
        w.winns.external("file_resource_view_states", id: H.uuid(8510), data: storedExisting)

        let failFiles = LockedFlag(true)
        let tower = w.winns, typed = w.winnsTyped
        w.transport.setHandler { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/messages/\(messageId)") {
                return (200, ["message": [
                    "id": messageId, "workspace_id": workspace.id, "channel_id": Fixtures.channel2,
                    "thread_id": threadId, "body": "New reply", "sender_npub": TestKeys.npub,
                    "created_at": "2026-12-20T10:01:00.000Z", "updated_at": "2026-12-20T10:01:00.000Z",
                    "row_version": 1, "deleted": false
                ]])
            }
            if path.hasSuffix("/threads/\(threadId)") {
                return (200, ["thread": [
                    "id": threadId, "workspace_id": workspace.id, "channel_id": Fixtures.channel2,
                    "title": "Reply thread", "row_version": 1, "updated_at": "2026-12-20T10:01:00.000Z"
                ]])
            }
            if path.hasSuffix("/resource-view-states") {
                return (200, ["states": [[
                    "workspace_id": workspace.id, "resource_type": "thread", "resource_id": threadId,
                    "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel2,
                    "activity_version": 8, "viewed_activity_version": 7, "attention_activity_version": 8,
                    "row_version": 2, "updated_at": "2026-12-20T10:01:00.000Z"
                ]], "has_more": false])
            }
            if path.hasSuffix("/channels/\(Fixtures.channel1)/files") {
                return (200, ["files": [
                    ["id": existingFileId, "workspace_id": workspace.id, "scope_id": Fixtures.scopeA,
                     "channel_id": Fixtures.channel1, "display_name": "old.pdf", "row_version": 12,
                     "archived": false, "created_at": "2026-12-20T09:00:00.000Z", "updated_at": "2026-12-20T09:00:00.000Z"],
                    ["id": newFileId, "workspace_id": workspace.id, "scope_id": Fixtures.scopeA,
                     "channel_id": Fixtures.channel1, "display_name": "new.pdf", "row_version": 4,
                     "archived": false, "created_at": "2026-12-20T10:01:00.000Z", "updated_at": "2026-12-20T10:01:00.000Z"]
                ], "has_more": false])
            }
            if path.hasSuffix("/channels/\(Fixtures.channel1)/file-folders") {
                return (200, ["folders": []])
            }
            if failFiles.value, path.contains("file_resource_view_states") {
                return (503, ["error": "file_partition_unavailable"])
            }
            return try tower.handle(request) ?? typed.handle(request)
        }

        let msgEvent = try XCTUnwrap(TowerEvent(json: [
            "row_version": 2, "cursor": "c2", "workspace_id": workspace.id,
            "entity_type": "message", "entity_id": messageId, "operation": "created",
            "channel_id": Fixtures.channel2, "entity_row_version": 1,
            "payload": ["thread_id": threadId]
        ]))
        let vsEvent = try XCTUnwrap(TowerEvent(json: [
            "row_version": 3, "cursor": "c3", "workspace_id": workspace.id,
            "entity_type": "resource_view_state", "entity_id": threadId, "operation": "updated",
            "channel_id": Fixtures.channel2, "entity_row_version": 2,
            "payload": ["resource_type": "thread", "resource_id": threadId]
        ]))
        let fileEvent = try XCTUnwrap(TowerEvent(json: [
            "row_version": 4, "cursor": "c4", "workspace_id": workspace.id,
            "entity_type": "file", "entity_id": newFileId, "operation": "created",
            "channel_id": Fixtures.channel1, "entity_row_version": 4
        ]))

        AppDataCapabilities.shared.optIn.enable(winnsOrigin)
        defer { AppDataCapabilities.shared.optIn.disable(winnsOrigin) }

        let sync = WorkspaceSync(store: w.winnsStore, engine: SyncEngine(), identity: w.identity,
                                 transport: w.transport)
        let feed = await sync.live.feed(workspace.id)
        await feed.push(msgEvent, after: "c1")
        await feed.push(vsEvent, after: "c2")
        await feed.push(fileEvent, after: "c3")

        do {
            try await sync.runEvents(connection, workspace)
            XCTFail("Expected file partition failure to throw so cursor is retained for retry")
        } catch {}

        // 1. Verified chat unread MUST ALREADY be published despite the file failure!
        let threadState = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .thread, id: threadId)
        XCTAssertEqual(threadState?.activityVersion, 8)
        XCTAssertEqual(threadState?.viewedActivityVersion, 7)
        XCTAssertTrue(threadState?.unread == true, "chat unread must publish before mixed file failure")
        let unreadChannels = try await w.winnsStore.reader.unreadChannelIds(workspaceId: workspace.id)
        XCTAssertTrue(unreadChannels.contains(Fixtures.channel2), "sidebar unread channel must update immediately")

        // 2. Stale good file state MUST be preserved (never wiped or pruned on failure).
        let keptFile = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .file, id: existingFileId)
        XCTAssertEqual(keptFile?.viewedActivityVersion, 5)
        XCTAssertEqual(keptFile?.inboxVersion, 2)

        // 3. Event cursor MUST remain at c1 so the batch is replayed without dropping work.
        let cursorAfterFail = try await w.winnsStore.reader.eventCursor(connectionId: connection.id, workspaceId: workspace.id)
        XCTAssertEqual(cursorAfterFail, "c1")

        // 4. User marks the chat thread read locally before retry; replay must not roll back the read position.
        try await w.winnsStore.writer.markViewedLocally(workspaceId: workspace.id, [(.thread, threadId, 8)])

        // 5. Clear the 503 fault and retry (restored batch replays cleanly and advances cursor).
        failFiles.value = false
        try await sync.runEvents(connection, workspace)

        let cursorAfterRetry = try await w.winnsStore.reader.eventCursor(connectionId: connection.id, workspaceId: workspace.id)
        XCTAssertEqual(cursorAfterRetry, "c4", "cursor advances once file work succeeds")
        let retriedThread = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .thread, id: threadId)
        XCTAssertEqual(retriedThread?.viewedActivityVersion, 8, "replay must preserve user's newer local read position")
        let syncedNewFile = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .file, id: newFileId)
        XCTAssertEqual(syncedNewFile?.activityVersion, 4)
        XCTAssertEqual(syncedNewFile?.channelId, Fixtures.channel1)
        let syncedOldFile = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .file, id: existingFileId)
        XCTAssertEqual(syncedOldFile?.viewedActivityVersion, 5)
    }

    func testMixedBatchUnscopedInboxPublishesChatUnreadBeforeFailingFilePagination() async throws {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 2
        w.winns.served = ["resource_view_states", "file_resource_view_states"]
        let workspace = w.winnsWorkspace
        let connection = w.winnsConnection
        let winnsOrigin = try TowerOrigin(connection.origin)
        let existingFileId = H.uuid(8551)
        let threadId = H.uuid(8552)

        try await w.winnsStore.writer.upsertFiles(workspaceId: workspace.id, [Self.makeFile(existingFileId, rowVersion: 7)])
        var existingFileState = ViewStateRecord(
            workspaceId: workspace.id, resourceType: .file, resourceId: existingFileId,
            scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
            activityVersion: 7, viewedActivityVersion: 7, attentionActivityVersion: 7,
            rowVersion: 0, updatedAt: "2026-12-20T09:00:00.000Z"
        )
        existingFileState.setInbox(1, dismissedThrough: nil, unreadOverride: nil)
        try await w.winnsStore.writer.upsertViewStates(workspaceId: workspace.id, [existingFileState], complete: false)
        try await w.winnsStore.writer.saveEventCursor(connectionId: connection.id, workspaceId: workspace.id, "c10")

        let failPage2 = LockedFlag(true)
        let tower = w.winns, typed = w.winnsTyped
        w.transport.setHandler { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/threads/\(threadId)") {
                return (200, ["thread": [
                    "id": threadId, "workspace_id": workspace.id, "channel_id": Fixtures.channel2,
                    "title": "Unscoped thread", "row_version": 1, "updated_at": "2026-12-20T10:05:00.000Z"
                ]])
            }
            if path.hasSuffix("/resource-view-states") {
                return (200, ["states": [[
                    "workspace_id": workspace.id, "resource_type": "thread", "resource_id": threadId,
                    "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel2,
                    "activity_version": 3, "viewed_activity_version": 0, "attention_activity_version": 3,
                    "row_version": 1, "updated_at": "2026-12-20T10:05:00.000Z"
                ]], "has_more": false])
            }
            if path.hasSuffix("/channels/\(Fixtures.channel1)/files") {
                let isPage2 = request.url?.query?.contains("cursor=p2") == true
                if isPage2 && failPage2.value { return (503, ["error": "page2_failed"]) }
                if !isPage2 {
                    return (200, ["files": [
                        ["id": existingFileId, "workspace_id": workspace.id, "scope_id": Fixtures.scopeA,
                         "channel_id": Fixtures.channel1, "display_name": "p1.pdf", "row_version": 7,
                         "archived": false, "created_at": "2026-12-20T09:00:00.000Z", "updated_at": "2026-12-20T09:00:00.000Z"]
                    ], "has_more": true, "next_cursor": "p2"])
                }
                return (200, ["files": [], "has_more": false])
            }
            if path.hasSuffix("/channels/\(Fixtures.channel1)/file-folders") {
                return (200, ["folders": []])
            }
            return try tower.handle(request) ?? typed.handle(request)
        }

        let unscopedVS = try XCTUnwrap(TowerEvent(json: [
            "row_version": 11, "cursor": "c11", "workspace_id": workspace.id,
            "entity_type": "resource_view_state", "operation": "created"
        ]))
        let fileEv = try XCTUnwrap(TowerEvent(json: [
            "row_version": 12, "cursor": "c12", "workspace_id": workspace.id,
            "entity_type": "file", "entity_id": existingFileId, "operation": "updated",
            "channel_id": Fixtures.channel1, "entity_row_version": 7
        ]))

        AppDataCapabilities.shared.optIn.enable(winnsOrigin)
        defer { AppDataCapabilities.shared.optIn.disable(winnsOrigin) }

        let sync = WorkspaceSync(store: w.winnsStore, engine: SyncEngine(), identity: w.identity, transport: w.transport)
        let feed = await sync.live.feed(workspace.id)
        await feed.push(unscopedVS, after: "c10")
        await feed.push(fileEv, after: "c11")

        do {
            try await sync.runEvents(connection, workspace)
            XCTFail("Expected page 2 failure")
        } catch {}

        let threadUnread = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .thread, id: threadId)
        XCTAssertTrue(threadUnread?.unread == true, "unscoped chat unread must publish before file pagination fails")
        let keptFile = try await w.winnsStore.reader.viewState(workspaceId: workspace.id, type: .file, id: existingFileId)
        XCTAssertEqual(keptFile?.viewedActivityVersion, 7, "stale good file state must survive file pagination failure")
        let cursor = try await w.winnsStore.reader.eventCursor(connectionId: connection.id, workspaceId: workspace.id)
        XCTAssertEqual(cursor, "c10")

        // Retry succeeds and advances cursor.
        failPage2.value = false
        try await sync.runEvents(connection, workspace)
        let cursorDone = try await w.winnsStore.reader.eventCursor(connectionId: connection.id, workspaceId: workspace.id)
        XCTAssertEqual(cursorDone, "c12")
    }

    func testPartialOrCancelledFileReconciliationNeverPrunesAndCompleteSnapshotPrunes() async throws {
        let w = try await AppDataWorld.make()
        let workspaceId = w.winnsWorkspace.id
        let activeFiles = (0..<220).map { Self.makeFile(H.uuid(8600 + $0), rowVersion: 2) }
        try await w.winnsStore.writer.upsertFiles(workspaceId: workspaceId, activeFiles)

        let orphans = (0..<10).map { i -> ViewStateRecord in
            var s = ViewStateRecord(workspaceId: workspaceId, resourceType: .file, resourceId: H.uuid(8900 + i),
                                    scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 1, viewedActivityVersion: 0, attentionActivityVersion: 1,
                                    rowVersion: 0, updatedAt: "2026-12-20T09:00:00.000Z")
            s.setInbox(0, dismissedThrough: nil, unreadOverride: nil)
            return s
        }
        try await w.winnsStore.writer.upsertViewStates(workspaceId: workspaceId, orphans, complete: false)

        let positions = FileInboxPositions(stored: [:])
        let batchesRun = LockedCounter()
        do {
            _ = try await FileInboxReconciler.reconcile(
                store: w.winnsStore, workspaceId: workspaceId, positions: positions,
                fileIds: nil, complete: true, batchSize: 50,
                afterBatch: {
                    if batchesRun.increment() >= 2 { throw CancellationError() }
                }
            )
            XCTFail("Expected cancellation after batch 2")
        } catch is CancellationError {}

        let afterPartial = try await w.winnsStore.reader.viewStates(workspaceId: workspaceId)
        let remainingOrphans = afterPartial.filter { s in orphans.contains { $0.resourceId == s.resourceId } }
        XCTAssertEqual(remainingOrphans.count, 10, "partial snapshot must never prune")

        _ = try await FileInboxReconciler.reconcile(
            store: w.winnsStore, workspaceId: workspaceId, positions: positions,
            fileIds: nil, complete: true, batchSize: 50
        )
        let afterComplete = try await w.winnsStore.reader.viewStates(workspaceId: workspaceId)
        XCTAssertEqual(afterComplete.count, 220)
        XCTAssertTrue(afterComplete.allSatisfy { s in !orphans.contains { $0.resourceId == s.resourceId } })
    }

    func testLargeFileReconciliationYieldsForConcurrentSendAndSupportsIncrementalMoveArchive() async throws {
        let w = try await AppDataWorld.make()
        let workspaceId = w.winnsWorkspace.id
        let count = 1500
        let seeded = (0..<count).map { Self.makeFile(H.uuid(10_000 + $0), channel: Fixtures.channel1, rowVersion: 3) }
        try await w.winnsStore.writer.upsertFiles(workspaceId: workspaceId, seeded)

        let positions = FileInboxPositions(stored: [:])
        let sendTarget = ChatTarget(connectionId: w.winnsConnection.id, workspaceId: workspaceId,
                                    channelId: Fixtures.channel2, threadId: nil)
        let sendCompletedBeforeReconcileFinished = LockedFlag(false)
        let reconcileDone = LockedFlag(false)
        let batchNumber = LockedCounter()
        let sendTaskBox = LockedTaskBox()

        let start = ContinuousClock.now
        _ = try await FileInboxReconciler.reconcile(
            store: w.winnsStore, workspaceId: workspaceId, positions: positions,
            fileIds: nil, complete: true, batchSize: 100,
            afterBatch: {
                if batchNumber.increment() == 1 {
                    let task = Task {
                        _ = try await w.winnsStore.writer.enqueueSend(
                            target: sendTarget, origin: w.winnsConnection.origin,
                            signerNpub: TestKeys.npub, appNpub: w.winnsWorkspace.appNpub,
                            body: "Send during large file reconciliation", mentions: []
                        )
                        if !reconcileDone.value {
                            sendCompletedBeforeReconcileFinished.value = true
                        }
                    }
                    sendTaskBox.set(task)
                    try await task.value
                }
            }
        )
        reconcileDone.value = true
        let elapsed = ContinuousClock.now - start
        if let pendingTask = sendTaskBox.get() { try await pendingTask.value }

        XCTAssertTrue(sendCompletedBeforeReconcileFinished.value,
                      "enqueueSend must complete between short writer batches instead of blocking behind all 1500 files (elapsed \(elapsed))")
        let allStates = try await w.winnsStore.reader.viewStates(workspaceId: workspaceId)
        XCTAssertEqual(allStates.count, count)
        let outbox = try await w.winnsStore.reader.outbox(connectionId: w.winnsConnection.id, signerNpub: TestKeys.npub)
        XCTAssertEqual(outbox.count, 1)

        // Steady-state incremental reconciliation: move 1 file, archive 1 file, leave 1,498 untouched.
        let movedId = H.uuid(10_000)
        let archivedId = H.uuid(10_001)
        let changed = try await w.winnsStore.writer.upsertFilesTrackingChanges(workspaceId: workspaceId, [
            Self.makeFile(movedId, channel: Fixtures.channel2, rowVersion: 4),
            Self.makeFile(archivedId, channel: Fixtures.channel1, rowVersion: 4, archived: true),
        ])
        XCTAssertEqual(changed, [movedId, archivedId])
        let deltaWrites = try await FileInboxReconciler.reconcile(
            store: w.winnsStore, workspaceId: workspaceId, positions: positions,
            fileIds: changed, complete: false
        )
        XCTAssertEqual(deltaWrites, 2, "only the moved upsert and archived prune should write")
        let movedState = try await w.winnsStore.reader.viewState(workspaceId: workspaceId, type: .file, id: movedId)
        XCTAssertEqual(movedState?.channelId, Fixtures.channel2)
        XCTAssertEqual(movedState?.activityVersion, 4)
        let archivedState = try await w.winnsStore.reader.viewState(workspaceId: workspaceId, type: .file, id: archivedId)
        XCTAssertNil(archivedState, "archived file state must be pruned incrementally")
        let remaining = try await w.winnsStore.reader.viewStates(workspaceId: workspaceId)
        XCTAssertEqual(remaining.count, count - 1)
    }

    func testConcurrentFileMoveDuringChunkedReconciliationLandsInNewChannel() async throws {
        let w = try await AppDataWorld.make()
        let workspaceId = w.winnsWorkspace.id
        let movedId = H.uuid(12_000)
        let seeded = (0..<200).map { Self.makeFile(H.uuid(12_000 + $0), channel: Fixtures.channel1, rowVersion: 5) }
        try await w.winnsStore.writer.upsertFiles(workspaceId: workspaceId, seeded)

        let positions = FileInboxPositions(stored: [:])
        let batch = LockedCounter()
        _ = try await FileInboxReconciler.reconcile(
            store: w.winnsStore, workspaceId: workspaceId, positions: positions,
            fileIds: nil, complete: true, batchSize: 50,
            afterBatch: {
                if batch.increment() == 1 {
                    _ = try await w.winnsStore.writer.upsertFilesTrackingChanges(
                        workspaceId: workspaceId,
                        [Self.makeFile(movedId, channel: Fixtures.channel2, rowVersion: 25)]
                    )
                }
            }
        )
        let finalState = try await w.winnsStore.reader.viewState(workspaceId: workspaceId, type: .file, id: movedId)
        XCTAssertEqual(finalState?.channelId, Fixtures.channel2, "concurrent move during batching must be caught by filesGeneration check")
        XCTAssertEqual(finalState?.activityVersion, 25)
    }

    // MARK: - 398: AgentCycleWakeup, ReadCoordinator coalescing, Bootstrap/Storage 7 gating, Revocation, Catalogue reuse

    func testAgentCycleWakeupAvoids1HzPollingAndWakesImmediately() async {
        let wakeup = AgentCycleWakeup()
        let recordedSleeps = LockedDurationList()

        await wakeup.wait(for: .seconds(120)) { duration in
            recordedSleeps.append(duration)
        }
        XCTAssertEqual(recordedSleeps.all, [.seconds(120)], "idle wait must issue one bounded sleep, never 1 Hz ticks")

        let started = ContinuousClock.now
        let waiter = Task {
            await wakeup.wait(for: .seconds(120)) { duration in
                try await Task.sleep(for: duration)
            }
        }
        try? await Task.sleep(for: .milliseconds(25))
        await wakeup.wake()
        await waiter.value
        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(elapsed, .seconds(2), "wake() must interrupt 120s idle sleep immediately")
    }

    func testAgentWorkspaceReadCoordinatorCoalescesOwnerAndEditorReadsAndInvalidatesOnWrite() async throws {
        let clock = LockedInstantClock()
        let coordinator = AgentWorkspaceReadCoordinator(maxAge: .seconds(5), now: { clock.value })
        let b1 = try Self.makeBoundary(workspaceId: Fixtures.workspaceId)
        let b2 = try Self.makeBoundary(workspaceId: Fixtures.workspaceId2)
        let owner = UUID().uuidString.lowercased()

        let deviceFetches = LockedCounter()
        let rowFetches = LockedCounter()
        let sampleDevice = try Self.makeDevice()
        let fakeStore = FakeCoalescedStore(onRows: {
            rowFetches.increment()
            try? await Task.sleep(for: .milliseconds(30))
            return AgentWorkspaceRows(editions: [], grants: [], machines: [], statuses: [], members: [owner])
        })

        async let d1 = coordinator.devices(for: b1) {
            deviceFetches.increment()
            try? await Task.sleep(for: .milliseconds(30))
            return [sampleDevice]
        }
        async let d2 = coordinator.devices(for: b1) {
            deviceFetches.increment()
            return []
        }
        let (resD1, resD2) = try await (d1, d2)
        XCTAssertEqual(resD1.count, 1)
        XCTAssertEqual(resD2.count, 1)
        XCTAssertEqual(deviceFetches.value, 1, "concurrent owner and editor device reads must coalesce")

        let ownerStore = CoalescedAgentDefinitionStore(base: fakeStore, boundary: b1, ownerActorId: owner, coordinator: coordinator)
        let editorStore = CoalescedAgentDefinitionStore(base: fakeStore, boundary: b1, ownerActorId: owner, coordinator: coordinator)
        async let r1 = ownerStore.rows()
        async let r2 = editorStore.rows()
        _ = try await (r1, r2)
        _ = try await ownerStore.rows()
        XCTAssertEqual(rowFetches.value, 1, "concurrent owner/editor and within-pass reads must share one fetch")

        let otherStore = CoalescedAgentDefinitionStore(base: fakeStore, boundary: b2, ownerActorId: owner, coordinator: coordinator)
        _ = try await otherStore.rows()
        XCTAssertEqual(rowFetches.value, 2, "distinct workspace boundaries must stay isolated")

        let offer = try AgentMachineOffer(bindingId: UUID().uuidString.lowercased(), label: "Mac", offered: true,
                                          modelIds: ["claude"], modelsReportedAt: "2026-12-20T10:00:00Z")
        try await ownerStore.saveMachine(offer, existingId: nil)
        _ = try await ownerStore.rows()
        XCTAssertEqual(rowFetches.value, 3, "mutation must invalidate cached rows immediately")

        let forcedStore = CoalescedAgentDefinitionStore(base: fakeStore, boundary: b1, ownerActorId: owner,
                                                        coordinator: coordinator, forceReads: true)
        _ = try await forcedStore.rows()
        XCTAssertEqual(rowFetches.value, 4)

        clock.advance(.seconds(6))
        _ = try await ownerStore.rows()
        XCTAssertEqual(rowFetches.value, 5)
        _ = try await ownerStore.authorizationRows()
        _ = try await editorStore.editorAuthorizationRows()
        XCTAssertEqual(rowFetches.value, 7, "host and editor authorization must bypass the display cache")
    }

    func testAgentOwnerGatePreservesBootstrapBeforeStorage7HandlesRevocationAndReusesCycleCatalogue() async throws {
        let clock = LockedInstantClock()
        let gate = AgentOwnerWorkspaceGate(now: { clock.value })
        let boundary = try Self.makeBoundary(workspaceId: Fixtures.workspaceId)
        let bindingId = UUID().uuidString.lowercased()

        // 1. Bootstrap before storage 7: device has no modelIds yet -> must report models!
        let unbootstrappedDevice = try Self.makeDevice(id: bindingId, modelIds: nil, reportedAt: nil)
        let reusableBefore = await gate.reusableModelReport(for: boundary, device: unbootstrappedDevice,
                                                            catalogue: ["sonnet"], force: false)
        XCTAssertNil(reusableBefore, "bootstrap before storage 7 must report models when device.modelIds is nil")

        // Record bootstrap report, then simulate storage 7 returning agents_profile_unavailable.
        await gate.recordModelReport(for: boundary, bindingId: bindingId, catalogue: ["sonnet"],
                                     modelIds: ["claude", "pi/sonnet"], reportedAt: "2026-12-20T10:00:00Z")
        await gate.recordStorage7Unavailable(for: boundary)

        let skipS7 = await gate.shouldSkipStorage7Work(for: boundary, force: false)
        XCTAssertTrue(skipS7, "pre-storage-7 workspace must gate expensive storage-7 reconciliation/consents")

        let echoedDevice = try Self.makeDevice(id: bindingId, modelIds: ["claude", "pi/sonnet"],
                                               reportedAt: "2026-12-20T10:00:00Z")
        let reused = await gate.reusableModelReport(for: boundary, device: echoedDevice,
                                                    catalogue: ["sonnet"], force: false)
        XCTAssertEqual(reused?.modelIds, ["claude", "pi/sonnet"])

        let changedCat = await gate.reusableModelReport(for: boundary, device: echoedDevice,
                                                        catalogue: ["sonnet", "opus"], force: false)
        XCTAssertNil(changedCat, "changed tariff catalogue must trigger fresh reportModels")

        await gate.resetWorkspace(workspaceId: boundary.workspaceId)
        let skipAfterUpgrade = await gate.shouldSkipStorage7Work(for: boundary, force: false)
        XCTAssertFalse(skipAfterUpgrade, "storage 7 approval/refresh must clear backoff immediately")

        // 2. Revocation clears cached model report and storage-7 state immediately.
        await gate.recordNotEnrolledOrRevoked(for: boundary)
        let afterRevoke = await gate.reusableModelReport(for: boundary, device: echoedDevice,
                                                         catalogue: ["sonnet"], force: false)
        XCTAssertNil(afterRevoke, "revocation must drop cached model report receipt")

        // 3. Unsupported Routines workspace backs off exponentially with bounded cap and recovers on reset.
        await gate.recordRoutinesFailure(for: boundary, error: FreshCoreError("routine_profile_unavailable"))
        let skipUnsupported = await gate.shouldSkipRoutinesCheck(for: boundary, force: false)
        XCTAssertTrue(skipUnsupported)
        clock.advance(.seconds(120))
        let dueAfterFirstBackoff = await gate.shouldSkipRoutinesCheck(for: boundary, force: false)
        XCTAssertFalse(dueAfterFirstBackoff)

        // 4. Cycle catalogue loads activeModels ONCE across 5 workspaces.
        let catalogueFetches = LockedCounter()
        let cycleCatalogue = AgentOwnerCycleCatalogue {
            catalogueFetches.increment()
            return ["sonnet", "haiku"]
        }
        for _ in 0..<5 {
            let list = await cycleCatalogue.models()
            XCTAssertEqual(list, ["sonnet", "haiku"])
        }
        XCTAssertEqual(catalogueFetches.value, 1, "activeModels must be fetched at most once per cycle")
    }

    // MARK: - 380: RoutineRequestReceiver coalescing, ineligible skip, bounded backoff, recovery, 30s pickup, auth

    func testRoutineRequestReceiverRecoversWhenRuntimeBecomesReadyWithoutNotification() async throws {
        let receiver = RoutineRequestReceiver()
        let ws = try Self.makeBoundary(workspaceId: Fixtures.workspaceId)
        let snapshots = LockedCounter()
        let polls = LockedCounter()
        await receiver.runLoop(
            isRunning: { polls.value == 0 },
            snapshot: { (true, [.init(boundary: ws, eligible: snapshots.increment() > 1)]) },
            fingerprint: { "device" },
            poll: { _, _, _ in polls.increment(); return .failed(stage: "Inputs unavailable") },
            sleep: { interval in XCTAssertEqual(interval, .seconds(30)) }
        )
        XCTAssertEqual(snapshots.value, 2)
        XCTAssertEqual(polls.value, 1)
        let failed = await receiver.health(for: ws)
        XCTAssertEqual(failed.problem, "Inputs unavailable")
        XCTAssertNil(failed.lastSuccess)
        await receiver.notifyEligibilityChanged()
        _ = await receiver.step(globallyEligible: true, targets: [.init(boundary: ws)],
            fingerprint: { "device" }, poll: { _, _, _ in .healthy(nextCursor: nil) })
        let recovered = await receiver.health(for: ws)
        XCTAssertNil(recovered.problem)
        XCTAssertNotNil(recovered.lastSuccess)
        await receiver.reset()
        let reset = await receiver.health(for: ws)
        XCTAssertNil(reset.lastSuccess)
    }

    func testRoutineRequestReceiverSkipsIneligibleCoalescesBacksOffRecoversAndMaintains30sPickup() async throws {
        let clock = LockedInstantClock()
        let receiver = RoutineRequestReceiver(now: { clock.value })
        let ws1 = try Self.makeBoundary(workspaceId: Fixtures.workspaceId)
        let ws2 = try Self.makeBoundary(workspaceId: Fixtures.workspaceId2)
        let key = String(repeating: "c", count: 64)
        let fpCalls = LockedCounter()
        let pollCalls = LockedCounter()

        // 1. Globally ineligible or zero eligible workspaces: skips fingerprint IPC and network polls completely.
        let idle1 = await receiver.step(
            globallyEligible: false,
            targets: [.init(boundary: ws1, eligible: true)],
            fingerprint: { fpCalls.increment(); return key },
            poll: { _, _, _ in pollCalls.increment(); return .healthy(nextCursor: nil) }
        )
        XCTAssertEqual(idle1, RoutineRequestReceiver.StepResult.waitIndefinitely)
        XCTAssertEqual(fpCalls.value, 0)
        XCTAssertEqual(pollCalls.value, 0)

        let idle2 = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: false)],
            fingerprint: { fpCalls.increment(); return key },
            poll: { _, _, _ in pollCalls.increment(); return .healthy(nextCursor: nil) }
        )
        XCTAssertEqual(idle2, RoutineRequestReceiver.StepResult.waitIndefinitely)
        XCTAssertEqual(fpCalls.value, 0)

        // 2. Unenrolled fingerprint backs off boundedly without hitting workspaces, and recovers on eligibility change.
        let noKey1 = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true)],
            fingerprint: { fpCalls.increment(); return nil },
            poll: { _, _, _ in pollCalls.increment(); return .healthy(nextCursor: nil) }
        )
        XCTAssertEqual(noKey1, RoutineRequestReceiver.StepResult.wait(.seconds(30)))
        XCTAssertEqual(fpCalls.value, 1)
        XCTAssertEqual(pollCalls.value, 0)
        clock.advance(.seconds(30))
        let noKey2 = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true)],
            fingerprint: { fpCalls.increment(); return nil },
            poll: { _, _, _ in pollCalls.increment(); return .healthy(nextCursor: nil) }
        )
        XCTAssertEqual(noKey2, RoutineRequestReceiver.StepResult.wait(.seconds(60)), "missing fingerprint must back off exponentially")
        await receiver.notifyEligibilityChanged()

        // 3. Healthy pickup maintains 30s cadence, persists cursor, and coalesces premature triggers.
        let seenCursors = LockedStringList()
        let healthy1 = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true), .init(boundary: ws2, eligible: true)],
            fingerprint: { fpCalls.increment(); return key },
            poll: { boundary, _, cursor in
                pollCalls.increment()
                if boundary == ws1 {
                    seenCursors.append(cursor ?? "<nil>")
                    return .healthy(nextCursor: "cur-1")
                }
                return .unsupportedOrDenied
            }
        )
        XCTAssertEqual(healthy1, RoutineRequestReceiver.StepResult.wait(.seconds(30)))
        XCTAssertEqual(seenCursors.all, ["<nil>"])
        XCTAssertEqual(pollCalls.value, 2)

        clock.advance(.seconds(5))
        let premature = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true), .init(boundary: ws2, eligible: true)],
            fingerprint: { fpCalls.increment(); return key },
            poll: { _, _, _ in pollCalls.increment(); return .healthy(nextCursor: nil) }
        )
        XCTAssertEqual(premature, RoutineRequestReceiver.StepResult.wait(.seconds(25)))
        XCTAssertEqual(pollCalls.value, 2, "premature trigger must not duplicate healthy checks")

        clock.advance(.seconds(25))
        let healthy2 = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true), .init(boundary: ws2, eligible: true)],
            fingerprint: { fpCalls.increment(); return key },
            poll: { boundary, _, cursor in
                pollCalls.increment()
                XCTAssertEqual(boundary, ws1, "backed-off ws2 must be skipped at 30s")
                seenCursors.append(cursor ?? "<nil>")
                return .healthy(nextCursor: "cur-2")
            }
        )
        XCTAssertEqual(healthy2, RoutineRequestReceiver.StepResult.wait(.seconds(30)))
        XCTAssertEqual(seenCursors.all, ["<nil>", "cur-1"])
        XCTAssertEqual(pollCalls.value, 3)

        // 4. Transient failure preserves cursor and applies bounded backoff (30 -> 60 -> 120 -> 240 -> 300 cap).
        let expectedDelays: [Duration] = [.seconds(30), .seconds(60), .seconds(120), .seconds(240), .seconds(300), .seconds(300)]
        for expected in expectedDelays {
            clock.advance(.seconds(300))
            let step = await receiver.step(
                globallyEligible: true,
                targets: [.init(boundary: ws1, eligible: true)],
                fingerprint: { key },
                poll: { _, _, cursor in
                    XCTAssertEqual(cursor, "cur-2", "failed poll must never drop saved cursor")
                    return .transientFailure
                }
            )
            XCTAssertEqual(step, RoutineRequestReceiver.StepResult.wait(expected))
        }

        // 5. Targeted eligibility recovery resets ws1 immediately without waiting 300s.
        await receiver.notifyEligibilityChanged(boundary: ws1)
        let recovered = await receiver.step(
            globallyEligible: true,
            targets: [.init(boundary: ws1, eligible: true)],
            fingerprint: { key },
            poll: { _, _, cursor in
                XCTAssertEqual(cursor, "cur-2")
                return .healthy(nextCursor: "cur-3")
            }
        )
        XCTAssertEqual(recovered, RoutineRequestReceiver.StepResult.wait(.seconds(30)))
        let savedCursor = await receiver.cursor(for: ws1)
        XCTAssertEqual(savedCursor, "cur-3")
    }

    func testPendingManualRunsPreservesNIP98AuthenticationSignatureAndErrorClassification() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boundary = try Self.makeBoundary(origin: "https://fixture.example", workspaceId: Fixtures.workspaceId)

        let statusToReturn = LockedInt(200)
        let seenNonces = LockedStringList()
        let transport = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "6")
            let auth = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertTrue(auth.hasPrefix("Nostr "), "pendingManualRuns must carry NIP-98 Authorization header")
            let encoded = String(auth.dropFirst("Nostr ".count))
            let eventData = try XCTUnwrap(Data(base64Encoded: encoded))
            let event = try JSONDecoder().decode(NostrEvent.self, from: eventData)
            XCTAssertEqual(event.kind, NIP98.kind)
            XCTAssertTrue(event.tags.contains(where: { $0.first == "u" && $0.dropFirst().first == request.url?.absoluteString }))
            XCTAssertTrue(event.tags.contains(where: { $0.first == "method" && $0.dropFirst().first == "POST" }))
            if let nonce = event.tags.first(where: { $0.first == "nonce" })?.dropFirst().first {
                seenNonces.append(nonce)
            }
            let code = statusToReturn.value
            if code != 200 { return (code, ["error": "denied"]) }
            return (200, ["pending": [], "next_cursor": "next-1"])
        }

        let runtime = try TypedInboxRuntime.make(
            boundary: boundary, store: LocalStore(directory: directory),
            signer: try await makeIdentity(), transport: transport,
            engine: SyncEngine(), writeActivity: WorkspaceActivity(), assignment: { nil }
        )
        let fp = String(repeating: "d", count: 64)

        let ok1 = try await runtime.pendingManualRuns(fingerprint: fp, cursor: nil)
        XCTAssertEqual(ok1.cursor, "next-1")
        let ok2 = try await runtime.pendingManualRuns(fingerprint: fp, cursor: ok1.cursor)
        XCTAssertEqual(ok2.cursor, "next-1")
        XCTAssertEqual(Set(seenNonces.all).count, 2, "each signed request must carry a distinct NIP-98 nonce")

        statusToReturn.value = 404
        do {
            _ = try await runtime.pendingManualRuns(fingerprint: fp, cursor: nil)
            XCTFail("Expected 404 to throw")
        } catch {
            XCTAssertEqual(RoutineRequestReceiver.classify(error), .unsupportedOrDenied)
        }

        statusToReturn.value = 503
        do {
            _ = try await runtime.pendingManualRuns(fingerprint: fp, cursor: nil)
            XCTFail("Expected 503 to throw")
        } catch {
            XCTAssertEqual(RoutineRequestReceiver.classify(error), .transientFailure)
        }
    }
}

// MARK: - Test Support

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: Bool
    init(_ initial: Bool) { raw = initial }
    var value: Bool {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: Int
    init(_ initial: Int) { raw = initial }
    var value: Int {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = 0
    var value: Int { lock.withLock { raw } }
    @discardableResult func increment() -> Int { lock.withLock { raw += 1; return raw } }
}

private final class LockedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?
    func set(_ t: Task<Void, Error>) { lock.withLock { task = t } }
    func get() -> Task<Void, Error>? { lock.withLock { task } }
}

private final class LockedDurationList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Duration] = []
    var all: [Duration] { lock.withLock { list } }
    func append(_ d: Duration) { lock.withLock { list.append(d) } }
}

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var all: [String] { lock.withLock { list } }
    func append(_ s: String) { lock.withLock { list.append(s) } }
}

private final class LockedInstantClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now
    var value: ContinuousClock.Instant { lock.withLock { current } }
    func advance(_ d: Duration) { lock.withLock { current = current.advanced(by: d) } }
}

private struct FakeCoalescedStore: AgentDefinitionStore, RemoteAgentEditorStore {
    let onRows: @Sendable () async throws -> AgentWorkspaceRows
    func rows() async throws -> AgentWorkspaceRows { try await onRows() }
    func insertEdition(_ edition: AgentEdition) async throws {}
    func insertStatus(_ status: AgentStatus) async throws {}
    func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws {}
    func insertGrant(granteeId: String) async throws {}
    func deleteGrant(rowId: String) async throws {}
}
