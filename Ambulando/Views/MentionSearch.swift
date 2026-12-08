import AmbulandoCore
import SwiftUI

/// The `@` lookahead's record search, shared by every composer that tags workspace records as chat does (the chat composer
/// and the Inbox Quick Capture sheet). It reads the authorized local store first, then refreshes channel files and personal
/// goals, and publishes only while the boundary it started in is still the selected one.
@MainActor
@Observable
final class MentionSearchState {
    private(set) var records: (query: MentionQuery, rows: [MentionSuggestion]) = (MentionQuery(""), [])
    /// What this person tagged most recently, for the bare `@` list.
    private(set) var recent: [Mention] = []
    private(set) var goalStatus: String?
    private(set) var boundary: WorkspaceBoundary?
    private var recordRevision = ""
    private var recentRevision = ""

    func clearStatus() { goalStatus = nil }

    func reset() {
        records = (MentionQuery(""), [])
        goalStatus = nil
        recent = []
    }

    /// The `@` lookahead as on the web: people and agents from the directory, and documents, tasks, conversations,
    /// channels and scopes from the local store, filtered by the name typed so far (a `doc:` style prefix narrows it).
    func suggestions(typed: String, members: [MentionCandidate], boundary current: WorkspaceBoundary?, revision: String,
                     includeRecords: Bool = true, requireValidActors: Bool = false) -> [MentionSuggestion] {
        let query = MentionQuery(typed)
        let fresh = boundary == current
        let rows = includeRecords && records.query == query && fresh && recordRevision == revision ? records.rows : []
        let actors = requireValidActors ? members.filter { NostrKeys.isValidNpub($0.member.npub) } : members
        return MentionRanking.merge(actors: actors.map { (Mention(member: $0.member), $0.member.npub) }, records: rows, query: query,
                                    recent: recentRevision == revision && fresh ? recent : [])
    }

    /// Records matching the active `@` query, read off the main actor as it changes. `authorized` is the caller's own gate
    /// (unlocked, same connection and workspace); the selected boundary and cancellation are checked here at every step.
    func lookUp(typed: String?, model: AppModel, workspace: WorkspaceRecord, workspaceId: String, channelId: String, revision: String,
                authorized: @MainActor @escaping () -> Bool) async {
        reset()
        guard let typed, let store = model.store, authorized() else { return }
        let query = MentionQuery(typed)
        let started = model.selectedWorkspaceBoundary
        let epoch = (try? await store.reader.state("local-content.epoch")) ?? ""
        func current() -> Bool { !Task.isCancelled && authorized() && started == model.selectedWorkspaceBoundary }
        guard current() else { return }
        boundary = started
        recordRevision = revision
        recentRevision = revision
        records = (query, [])
        goalStatus = query.isGoalOnly ? "Loading goals…" : nil
        if typed.isEmpty, let me = model.identity.npub, let rows = try? await store.reader.recentMentions(workspaceId: workspaceId, senderNpub: me) {
            guard current() else { return }
            recent = rows
        }
        func localRows() async -> [MentionSuggestion]? {
            guard let rows = try? await store.reader.mentionSuggestions(workspaceId: workspaceId, query: query, limit: query.limit),
                  current(), ((try? await store.reader.state("local-content.epoch")) ?? "") == epoch else { return nil }
            let navigation = model.navigation.value
            return rows.map { row in
                guard row.mention.type == .channel, let channel = navigation.channel(row.mention.id) else { return row }
                return MentionSuggestion(mention: Mention(type: .channel, npub: row.mention.id, label: navigation.label(channel)), detail: row.detail, updatedAt: row.updatedAt)
            }
        }
        // Publish the authorized local snapshot before any debounce or unrelated network work.
        guard let cached = await localRows() else { return }
        records = (query, cached)
        do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        guard current() else { return }
        var fileWarning: String?
        if query.allows(.file), !query.isGoalOnly, let sync = model.sync, let connection = model.connection {
            do { try await sync.refreshMentionFiles(connection, workspace, channelId: channelId) }
            catch is CancellationError { return }
            catch { fileWarning = "Couldn’t refresh channel files. Saved matches are shown; type again to retry." }
        }
        guard current(), var labelled = await localRows() else { return }
        // Cold and paginated File/whiteboard discoveries become visible without waiting for personal Goals.
        records = (query, labelled)
        goalStatus = fileWarning
        if query.allows(.file) {
            do {
                guard let sync = model.sync, let connection = model.connection else { return }
                let goals = try await sync.goals(connection, workspace).mentionSuggestions(query: query)
                guard current(), ((try? await store.reader.state("local-content.epoch")) ?? "") == epoch else { return }
                labelled += goals
                goalStatus = query.isGoalOnly && goals.isEmpty ? "No matching personal goals." : fileWarning
            } catch is CancellationError { return }
            catch {
                guard current() else { return }
                goalStatus = "Couldn’t load personal goals. Type again to retry."
            }
        }
        guard current(), ((try? await store.reader.state("local-content.epoch")) ?? "") == epoch else { return }
        records = (query, labelled)
    }
}
