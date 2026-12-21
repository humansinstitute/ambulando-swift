import Foundation

/// Generic files use a separate personal partition. A failed read must never
/// become an empty replacement of the last verified Inbox snapshot.
struct FileInboxPositions: Sendable {
    let stored: [String: AppDataInbox.Row]

    func state(workspaceId: String, id: String, scope: String?, channel: String,
               version: Int, updated: String) -> ViewStateRecord {
        let row = stored[id]
        var state = ViewStateRecord(workspaceId: workspaceId, resourceType: .file, resourceId: id,
                                    scopeId: scope, channelId: channel, activityVersion: version,
                                    viewedActivityVersion: row.map { Int($0.viewed) } ?? 0,
                                    attentionActivityVersion: version, rowVersion: 0, updatedAt: updated)
        state.setInbox(row?.inboxVersion ?? 0, dismissedThrough: row?.dismissedThrough.map(Int.init),
                       unreadOverride: row?.unreadOverride.map(Int.init))
        return state
    }
}

struct FileInboxCandidate: Sendable, Equatable {
    let id: String
    let scopeId: String?
    let channelId: String
    let rowVersion: Int
    let updatedAt: String
}

struct StoredFileViewState: Sendable, Equatable {
    let scopeId: String?
    let channelId: String?
    let activityVersion: Int
    let viewedActivityVersion: Int
    let attentionActivityVersion: Int?
    let rowVersion: Int
    let inboxVersion: Int?
}

extension TowerAPI {
    /// Maximum changed files queried individually before falling back to one full partition `readAll`.
    static let targetedFilePositionLimit = 20

    func fileInboxPositions(workspaceId: String, appNpub: String, fileIds: Set<String>? = nil,
                            access existing: AppDataAccess? = nil) async throws -> FileInboxPositions? {
        let access: AppDataAccess
        if let existing { access = existing }
        else { access = await appDataAccess(.fileResourceViewState, workspaceId: workspaceId, appNpub: appNpub) }
        if access.route == .typed { return nil }
        guard access.route == .generic, access.profile?.hasInbox == true, let client = access.client else {
            throw Self.appDataSuspended
        }
        if let fileIds, fileIds.isEmpty {
            return FileInboxPositions(stored: [:])
        }
        var stored = [String: AppDataInbox.Row]()
        if let fileIds, fileIds.count <= Self.targetedFilePositionLimit {
            for targetId in fileIds.sorted() {
                try Task.checkCancellation()
                let filters = [AppDataTransport.Filter("resource_type", .eq, "file"),
                               AppDataTransport.Filter("resource_id", .eq, targetId)]
                let rows = try await client.readAll(.fileResourceViewState, where: filters).upserts
                for row in rows {
                    guard let typed = row.typedObject, typed["resource_type"] as? String == "file",
                          let id = lowerUUID(typed["resource_id"] as? String), id == targetId,
                          let parsed = AppDataInbox.Row(row),
                          stored.updateValue(parsed, forKey: id) == nil else {
                        throw TowerError.malformed("file read position")
                    }
                }
            }
            return FileInboxPositions(stored: stored)
        }
        let rows = try await client.readAll(.fileResourceViewState).upserts
        for row in rows {
            guard let typed = row.typedObject, typed["resource_type"] as? String == "file",
                  let id = lowerUUID(typed["resource_id"] as? String), let parsed = AppDataInbox.Row(row),
                  stored.updateValue(parsed, forKey: id) == nil else { throw TowerError.malformed("file read position") }
        }
        return FileInboxPositions(stored: stored)
    }
}

/// Reconciles generic file inbox states off `StoreWriter`, writing only changed rows in short writer batches so
/// user sends (`enqueueSend`) can interleave promptly even with thousands of cached files.
enum FileInboxReconciler {
    static let defaultBatchSize = 100

    struct DiffPlan: Sendable {
        let upsertIds: [String]
        let pruneIds: [String]
    }

    static func needsUpsert(_ desired: ViewStateRecord, existing: StoredFileViewState?) -> Bool {
        guard let existing else { return true }
        if desired.rowVersion != existing.rowVersion { return true }
        if desired.activityVersion != existing.activityVersion { return true }
        if desired.channelId != existing.channelId || desired.scopeId != existing.scopeId { return true }
        if desired.viewedActivityVersion > existing.viewedActivityVersion { return true }
        if desired.attentionActivityVersion != existing.attentionActivityVersion { return true }
        if let desiredInbox = desired.inboxVersion, desiredInbox > (existing.inboxVersion ?? -1) { return true }
        return false
    }

    static func diff(store: LocalStore, workspaceId: String, positions: FileInboxPositions,
                     fileIds: Set<String>?) async throws -> DiffPlan {
        let candidates = try await store.reader.fileInboxCandidates(workspaceId: workspaceId, fileIds: fileIds)
        let existing = try await store.reader.storedFileViewStates(workspaceId: workspaceId, fileIds: fileIds)
        var upsertIds: [String] = []
        var eligibleIds = Set<String>()
        eligibleIds.reserveCapacity(candidates.count)
        for c in candidates {
            eligibleIds.insert(c.id)
            let desired = positions.state(workspaceId: workspaceId, id: c.id, scope: c.scopeId,
                                          channel: c.channelId, version: c.rowVersion, updated: c.updatedAt)
            if needsUpsert(desired, existing: existing[c.id]) {
                upsertIds.append(c.id)
            }
        }
        let pruneIds = existing.keys.filter { !eligibleIds.contains($0) }.sorted()
        return DiffPlan(upsertIds: upsertIds, pruneIds: pruneIds)
    }

    /// Reconciles either a complete validated snapshot (`complete: true`, `fileIds: nil`) or an incremental subset
    /// of changed files (`complete: false`, `fileIds: changed`). Never prunes partial or cancelled snapshots.
    @discardableResult
    static func reconcile(
        store: LocalStore,
        workspaceId: String,
        positions: FileInboxPositions,
        fileIds: Set<String>? = nil,
        complete: Bool,
        batchSize: Int = FileInboxReconciler.defaultBatchSize,
        afterBatch: (@Sendable () async throws -> Void)? = nil
    ) async throws -> Int {
        let effectiveBatchSize = max(1, batchSize)
        var totalChanged = 0
        do {
            let genBefore = await store.writer.filesGeneration(workspaceId: workspaceId)
            let plan = try await diff(store: store, workspaceId: workspaceId, positions: positions, fileIds: fileIds)
            for start in stride(from: 0, to: plan.upsertIds.count, by: effectiveBatchSize) {
                try Task.checkCancellation()
                let slice = Array(plan.upsertIds[start..<min(start + effectiveBatchSize, plan.upsertIds.count)])
                totalChanged += try await store.writer.reconcileFileInboxBatch(
                    workspaceId: workspaceId, fileIds: slice, positions: positions)
                if let afterBatch { try await afterBatch() }
                await Task.yield()
            }
            // Catch any concurrent file move/insert/update that occurred while yielding between batches.
            if await store.writer.filesGeneration(workspaceId: workspaceId) != genBefore {
                try Task.checkCancellation()
                let catchUp = try await diff(store: store, workspaceId: workspaceId, positions: positions, fileIds: fileIds)
                for start in stride(from: 0, to: catchUp.upsertIds.count, by: effectiveBatchSize) {
                    try Task.checkCancellation()
                    let slice = Array(catchUp.upsertIds[start..<min(start + effectiveBatchSize, catchUp.upsertIds.count)])
                    totalChanged += try await store.writer.reconcileFileInboxBatch(
                        workspaceId: workspaceId, fileIds: slice, positions: positions)
                    await Task.yield()
                }
            }
            try Task.checkCancellation()
            if complete {
                totalChanged += try await store.writer.pruneOrphanedFileViewStates(workspaceId: workspaceId)
            } else if !plan.pruneIds.isEmpty {
                totalChanged += try await store.writer.pruneFileViewStatesIfIneligible(
                    workspaceId: workspaceId, fileIds: plan.pruneIds)
            }
            if totalChanged > 0 {
                await store.writer.touch([ChangeKey(.viewStates, workspaceId)])
            }
            return totalChanged
        } catch {
            if totalChanged > 0 {
                await store.writer.touch([ChangeKey(.viewStates, workspaceId)])
            }
            throw error
        }
    }
}

extension StoreReader {
    func fileInboxCandidates(workspaceId: String, fileIds: Set<String>? = nil) throws -> [FileInboxCandidate] {
        var rows: [FileInboxCandidate] = []
        if let fileIds {
            guard !fileIds.isEmpty else { return [] }
            let sorted = fileIds.sorted()
            for start in stride(from: 0, to: sorted.count, by: 200) {
                let chunk = Array(sorted[start..<min(start + 200, sorted.count)])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let s = try db.prepare("""
                SELECT id, scope_id, channel_id, row_version, updated_at FROM files
                WHERE workspace_id = ? AND archived = 0 AND row_version > 0 AND id IN (\(placeholders))
                ORDER BY id
                """)
                try s.bind([.text(workspaceId)] + chunk.map(SQLValue.text))
                while try s.step() {
                    rows.append(FileInboxCandidate(id: s.text(0)!, scopeId: s.text(1), channelId: s.text(2)!,
                                                   rowVersion: Int(s.int(3)), updatedAt: s.text(4) ?? ""))
                }
            }
            return rows
        }
        let s = try db.prepare("""
        SELECT id, scope_id, channel_id, row_version, updated_at FROM files
        WHERE workspace_id = ? AND archived = 0 AND row_version > 0
        ORDER BY id
        """)
        try s.bind([.text(workspaceId)])
        while try s.step() {
            rows.append(FileInboxCandidate(id: s.text(0)!, scopeId: s.text(1), channelId: s.text(2)!,
                                           rowVersion: Int(s.int(3)), updatedAt: s.text(4) ?? ""))
        }
        return rows
    }

    func storedFileViewStates(workspaceId: String, fileIds: Set<String>? = nil) throws -> [String: StoredFileViewState] {
        var rows: [String: StoredFileViewState] = [:]
        func read(_ s: SQLiteConnection.Statement) throws {
            while try s.step() {
                rows[s.text(0)!] = StoredFileViewState(
                    scopeId: s.text(1),
                    channelId: s.text(2),
                    activityVersion: Int(s.int(3)),
                    viewedActivityVersion: Int(s.int(4)),
                    attentionActivityVersion: s.isNull(5) ? nil : Int(s.int(5)),
                    rowVersion: Int(s.int(6)),
                    inboxVersion: s.isNull(7) ? nil : Int(s.int(7))
                )
            }
        }
        if let fileIds {
            guard !fileIds.isEmpty else { return [:] }
            let sorted = fileIds.sorted()
            for start in stride(from: 0, to: sorted.count, by: 200) {
                let chunk = Array(sorted[start..<min(start + 200, sorted.count)])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let s = try db.prepare("""
                SELECT resource_id, scope_id, channel_id, activity_version, viewed_activity_version,
                       attention_activity_version, row_version, inbox_version
                FROM view_states
                WHERE workspace_id = ? AND resource_type = 'file' AND resource_id IN (\(placeholders))
                """)
                try s.bind([.text(workspaceId)] + chunk.map(SQLValue.text))
                try read(s)
            }
            return rows
        }
        let s = try db.prepare("""
        SELECT resource_id, scope_id, channel_id, activity_version, viewed_activity_version,
               attention_activity_version, row_version, inbox_version
        FROM view_states
        WHERE workspace_id = ? AND resource_type = 'file'
        """)
        try s.bind([.text(workspaceId)])
        try read(s)
        return rows
    }
}

extension StoreWriter {
    /// Re-reads the exact batch of files inside the writer transaction so concurrent moves or archives
    /// use the latest live file location and version.
    func reconcileFileInboxBatch(workspaceId: String, fileIds: [String], positions: FileInboxPositions) throws -> Int {
        guard !fileIds.isEmpty else { return 0 }
        return try db.transaction {
            var rows: [ViewStateRecord] = []
            rows.reserveCapacity(fileIds.count)
            for start in stride(from: 0, to: fileIds.count, by: 200) {
                let chunk = Array(fileIds[start..<min(start + 200, fileIds.count)])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let query = try db.prepare("""
                SELECT id, scope_id, channel_id, row_version, updated_at FROM files
                WHERE workspace_id = ? AND archived = 0 AND row_version > 0 AND id IN (\(placeholders))
                """)
                try query.bind([.text(workspaceId)] + chunk.map(SQLValue.text))
                while try query.step() {
                    rows.append(positions.state(workspaceId: workspaceId, id: query.text(0)!, scope: query.text(1),
                                                channel: query.text(2)!, version: Int(query.int(3)), updated: query.text(4) ?? ""))
                }
            }
            guard !rows.isEmpty else { return 0 }
            return try upsertViewStatesInTransaction(workspaceId: workspaceId, rows: rows, complete: false,
                                                     authoritative: false, scope: .fileOnly)
        }
    }

    /// Prunes file view states whose underlying file is no longer eligible (archived, deleted or row_version <= 0).
    /// Safe against concurrent file inserts because eligibility is checked live inside the writer transaction.
    func pruneOrphanedFileViewStates(workspaceId: String) throws -> Int {
        try db.transaction {
            try db.prepare("""
            DELETE FROM view_states
            WHERE workspace_id = ? AND resource_type = 'file'
              AND NOT EXISTS (
                SELECT 1 FROM files f
                WHERE f.workspace_id = view_states.workspace_id
                  AND f.id = view_states.resource_id
                  AND f.archived = 0
                  AND f.row_version > 0
              )
            """).run([.text(workspaceId)])
            return db.changes
        }
    }

    /// Targeted prune for incremental reconciliation: only removes file states in `fileIds` that are no longer eligible.
    func pruneFileViewStatesIfIneligible(workspaceId: String, fileIds: [String]) throws -> Int {
        guard !fileIds.isEmpty else { return 0 }
        return try db.transaction {
            var removed = 0
            for start in stride(from: 0, to: fileIds.count, by: 200) {
                let chunk = Array(fileIds[start..<min(start + 200, fileIds.count)])
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                try db.prepare("""
                DELETE FROM view_states
                WHERE workspace_id = ? AND resource_type = 'file' AND resource_id IN (\(placeholders))
                  AND NOT EXISTS (
                    SELECT 1 FROM files f
                    WHERE f.workspace_id = view_states.workspace_id
                      AND f.id = view_states.resource_id
                      AND f.archived = 0
                      AND f.row_version > 0
                  )
                """).run([.text(workspaceId)] + chunk.map(SQLValue.text))
                removed += db.changes
            }
            return removed
        }
    }

    /// Join on the writer just before replacement so moves during the fetch
    /// use the latest file location. Avoid loading file bodies or UI limits.
    func replaceInbox(workspaceId: String, states: [ViewStateRecord], files: FileInboxPositions?) async throws {
        guard let files else {
            try Task.checkCancellation()
            try await upsertViewStates(workspaceId: workspaceId, states, complete: true)
            return
        }
        try Task.checkCancellation()
        let changed: Int = try db.transaction {
            var total = try upsertViewStatesInTransaction(workspaceId: workspaceId, rows: states.filter { $0.workspaceId == workspaceId && $0.resourceType != .file },
                                                          complete: true, authoritative: false, scope: .nonFile)
            var existing: [String: StoredFileViewState] = [:]
            let existingQuery = try db.prepare("""
                SELECT resource_id, scope_id, channel_id, activity_version, viewed_activity_version,
                       attention_activity_version, row_version, inbox_version
                FROM view_states WHERE workspace_id = ? AND resource_type = 'file'
                """)
            try existingQuery.bind([.text(workspaceId)])
            while try existingQuery.step() {
                existing[existingQuery.text(0)!] = StoredFileViewState(
                    scopeId: existingQuery.text(1),
                    channelId: existingQuery.text(2),
                    activityVersion: Int(existingQuery.int(3)),
                    viewedActivityVersion: Int(existingQuery.int(4)),
                    attentionActivityVersion: existingQuery.isNull(5) ? nil : Int(existingQuery.int(5)),
                    rowVersion: Int(existingQuery.int(6)),
                    inboxVersion: existingQuery.isNull(7) ? nil : Int(existingQuery.int(7))
                )
            }
            var changedRows: [ViewStateRecord] = []
            let query = try db.prepare("""
                SELECT id, scope_id, channel_id, row_version, updated_at FROM files
                WHERE workspace_id = ? AND archived = 0 AND row_version > 0
                """)
            try query.bind([.text(workspaceId)])
            while try query.step() {
                let id = query.text(0)!
                let state = files.state(workspaceId: workspaceId, id: id, scope: query.text(1),
                                        channel: query.text(2)!, version: Int(query.int(3)), updated: query.text(4) ?? "")
                if FileInboxReconciler.needsUpsert(state, existing: existing[id]) {
                    changedRows.append(state)
                }
            }
            if !changedRows.isEmpty {
                total += try upsertViewStatesInTransaction(workspaceId: workspaceId, rows: changedRows, complete: false,
                                                           authoritative: false, scope: .fileOnly)
            }
            try db.prepare("""
                DELETE FROM view_states
                WHERE workspace_id = ? AND resource_type = 'file'
                  AND NOT EXISTS (
                    SELECT 1 FROM files f
                    WHERE f.workspace_id = view_states.workspace_id
                      AND f.id = view_states.resource_id
                      AND f.archived = 0
                      AND f.row_version > 0
                  )
                """).run([.text(workspaceId)])
            total += db.changes
            return total
        }
        if changed > 0 { await emit([ChangeKey(.viewStates, workspaceId)]) }
    }
}
