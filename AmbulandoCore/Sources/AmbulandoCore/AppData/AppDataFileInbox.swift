import Foundation

/// The file's private inbox state token is its CURRENT `row_version`: the same generic comparison, read and command rules as every other card.
/// A file edit or new revision moves the row version and resurfaces the card; comment-only activity does not, so it never resets the state.
extension TowerAPI {
    /// File inbox cards of a workspace that activated release 2: the viewer's authorized, unarchived cached files whose own activity time lies
    /// inside the five-day window at Tower's clock, newest first, each joined onto the viewer's own row of the file partition. No extra request
    /// per file is made.
    public func fileInboxStates(files: [FileRecord], workspaceId: String, appNpub: String, now: Date, limit: Int = 60) async -> [ViewStateRecord] {
        let access = await appDataAccess(.fileResourceViewState, workspaceId: workspaceId, appNpub: appNpub)
        guard access.route == .generic, access.profile?.families.contains(.fileResourceViewState) == true, let client = access.client,
              let rows = try? await client.readAll(.fileResourceViewState).upserts else { return [] }
        var stored: [String: AppDataInbox.Row] = [:]
        for row in rows { if let typed = row.typedObject, let id = (typed["resource_id"] as? String)?.lowercased(), let parsed = AppDataInbox.Row(row) { stored[id] = parsed } }
        let candidates = files.filter { !$0.archived && $0.rowVersion > 0 && DeckActivity.withinWindow($0.updatedAt, now: now) }
            .sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id }
        return candidates.prefix(limit).map { file in
            var state = ViewStateRecord(workspaceId: workspaceId, resourceType: .file, resourceId: file.id, scopeId: file.scopeId, channelId: file.channelId,
                                        activityVersion: file.rowVersion, viewedActivityVersion: stored[file.id].map { Int($0.viewed) } ?? 0, attentionActivityVersion: file.rowVersion,
                                        rowVersion: 0, updatedAt: file.updatedAt)
            let row = stored[file.id]
            state.setInbox(row?.inboxVersion ?? 0, dismissedThrough: row?.dismissedThrough.map(Int.init), unreadOverride: row?.unreadOverride.map(Int.init))
            return state
        }
    }
}
