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

extension TowerAPI {
    func fileInboxPositions(workspaceId: String, appNpub: String) async throws -> FileInboxPositions? {
        let access = await appDataAccess(.fileResourceViewState, workspaceId: workspaceId, appNpub: appNpub)
        if access.route == .typed { return nil }
        guard access.route == .generic, access.profile?.hasInbox == true, let client = access.client else {
            throw Self.appDataSuspended
        }
        let rows = try await client.readAll(.fileResourceViewState).upserts
        var stored = [String: AppDataInbox.Row]()
        for row in rows {
            guard let typed = row.typedObject, typed["resource_type"] as? String == "file",
                  let id = lowerUUID(typed["resource_id"] as? String), let parsed = AppDataInbox.Row(row),
                  stored.updateValue(parsed, forKey: id) == nil else { throw TowerError.malformed("file read position") }
        }
        return FileInboxPositions(stored: stored)
    }
}

extension StoreWriter {
    /// Join on the writer just before replacement so moves during the fetch
    /// use the latest file location. Avoid loading file bodies or UI limits.
    func replaceInbox(workspaceId: String, states: [ViewStateRecord], files: FileInboxPositions?) async throws {
        var rows = states
        if let files {
            let query = try db.prepare("""
                SELECT id, scope_id, channel_id, row_version, updated_at FROM files
                WHERE workspace_id = ? AND archived = 0 AND row_version > 0
                """)
            try query.bind([.text(workspaceId)])
            while try query.step() {
                rows.append(files.state(workspaceId: workspaceId, id: query.text(0)!, scope: query.text(1),
                                        channel: query.text(2)!, version: Int(query.int(3)), updated: query.text(4) ?? ""))
            }
        }
        try Task.checkCancellation()
        try await upsertViewStates(workspaceId: workspaceId, rows, complete: true)
    }
}
