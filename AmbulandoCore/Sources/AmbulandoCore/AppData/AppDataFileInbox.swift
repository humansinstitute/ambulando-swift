import Foundation

/// The approved provider selection for file revisions: the alias and the profile header that selects it. nil in production until a selection is
/// approved; while nil no file state exists, no file command is accepted and no snapshot request is made.
public struct AppDataSourceSelection: Sendable, Equatable {
    public let alias: String, profileHeader: String
    /// The approved provider's checksum (the installation-approved immutable identity behind the alias).
    public let providerChecksum: String
    public init(alias: String, profileHeader: String, providerChecksum: String = "") { self.alias = alias; self.profileHeader = profileHeader; self.providerChecksum = providerChecksum }
    /// What a stored file command is bound to: a command decided under one selection is never reinterpreted under another.
    public var identity: String { "\(alias)|\(profileHeader)|\(providerChecksum)" }
}

public enum AppDataSourceSelections {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: AppDataSourceSelection?
    public static var files: AppDataSourceSelection? { lock.withLock { current } }
    /// Enables (or with nil disables) file inbox cards. Allows the alias for the signable path in the same step.
    public static func setFiles(_ selection: AppDataSourceSelection?) {
        guard selection == nil || AppDataFixtureGate.open else { return }   // fixture/test only: never reachable in the real app
        lock.withLock { current = selection }
        if let selection { AppDataSourceAliases.allow(selection.alias) } else { AppDataSourceAliases.reset() }
    }
}

extension TowerAPI {
    /// File inbox cards of a workspace that activated release 2 and has an approved selection. Candidates are the viewer's already authorized,
    /// unarchived cached files whose own activity time lies inside the five-day window at Tower's clock, newest first; each gets an exact
    /// activity token by full recapture (bounded per round) joined onto the viewer's own row of the file partition. A file that is eligible but
    /// not captured this round (budget, or a withheld capture: not available, retention incomplete, bounds, quota, unusable reply) gets NO state
    /// here; the caller keeps its source card and any stored private state and holds its controls. Nothing partial or approximate is shown.
    public func fileInboxStates(files: [FileRecord], workspaceId: String, appNpub: String, now: Date, limit: Int = 60) async -> [ViewStateRecord] {
        guard let selection = AppDataSourceSelections.files else { return [] }
        let access = await appDataAccess(.fileResourceViewState, workspaceId: workspaceId, appNpub: appNpub)
        guard access.route == .generic, access.profile?.families.contains(.fileResourceViewState) == true, let client = access.client,
              let rows = try? await client.readAll(.fileResourceViewState).upserts else { return [] }
        var stored: [String: AppDataInbox.Row] = [:]
        for row in rows { if let typed = row.typedObject, let id = (typed["resource_id"] as? String)?.lowercased(), let parsed = AppDataInbox.Row(row) { stored[id] = parsed } }
        let candidates = files.filter { !$0.archived && DeckActivity.withinWindow($0.updatedAt, now: now) }
            .sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id }
        var out: [ViewStateRecord] = []
        for file in candidates.prefix(limit) {
            guard case .token(let token, let head) = await client.sourceSnapshot(alias: selection.alias, parentId: file.id, profileHeader: selection.profileHeader),
                  let activity = Int(exactly: token) else { continue }
            await AppDataSourceTokens.shared.store(file.id, token: token, head: head)
            var state = ViewStateRecord(workspaceId: workspaceId, resourceType: .file, resourceId: file.id, scopeId: file.scopeId, channelId: file.channelId,
                                        activityVersion: activity, viewedActivityVersion: stored[file.id].map { Int($0.viewed) } ?? 0, attentionActivityVersion: activity,
                                        rowVersion: 0, updatedAt: file.updatedAt)
            let row = stored[file.id]
            state.setInbox(row?.inboxVersion ?? 0, dismissedThrough: row?.dismissedThrough.map(Int.init), unreadOverride: row?.unreadOverride.map(Int.init))
            out.append(state)
        }
        return out
    }
}
