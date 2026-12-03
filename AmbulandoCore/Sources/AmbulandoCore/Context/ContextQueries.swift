import Foundation

/// Reads bounded by the shared `WorkContext`. A scope context matches records whose own scope is the scope or whose
/// channel belongs to it (older records may carry only a channel); a channel context matches that channel only. Home
/// spans the workspace. Every query stays inside one workspace.
extension StoreReader {
    /// SQL condition on a table with `scope_id` and `channel_id` columns, and its bindings.
    static func contextFilter(_ context: WorkContext, workspaceId: String) -> (sql: String, bindings: [SQLValue]) {
        guard let scopeId = context.scopeId else { return ("1 = 1", []) }
        if let channelId = context.channelId { return ("channel_id = ?", [.text(channelId)]) }
        return ("(scope_id = ? OR channel_id IN (SELECT id FROM channels WHERE workspace_id = ? AND scope_id = ?))",
                [.text(scopeId), .text(workspaceId), .text(scopeId)])
    }

    public func tasks(workspaceId: String, context: WorkContext, includeArchived: Bool = false, limit: Int = 500) throws -> [TaskRecord] {
        let filter = Self.contextFilter(context, workspaceId: workspaceId)
        let s = try db.prepare("""
        SELECT \(Self.taskColumns) FROM tasks WHERE workspace_id = ? AND \(filter.sql)
          AND (? = 1 OR state NOT IN ('archive', 'archived')) ORDER BY updated_at DESC, id LIMIT ?
        """)
        try s.bind([.text(workspaceId)] + filter.bindings + [.int(includeArchived ? 1 : 0), .int(Int64(limit))])
        var rows: [TaskRecord] = []
        while try s.step() { rows.append(Self.task(s, workspaceId: workspaceId)) }
        return rows
    }

    public func docs(workspaceId: String, context: WorkContext, limit: Int = 500) throws -> [DocRecord] {
        let filter = Self.contextFilter(context, workspaceId: workspaceId)
        let s = try db.prepare("""
        SELECT \(Self.docColumns) FROM docs WHERE workspace_id = ? AND \(filter.sql) AND archived = 0
        ORDER BY updated_at DESC, id LIMIT ?
        """)
        try s.bind([.text(workspaceId)] + filter.bindings + [.int(Int64(limit))])
        var rows: [DocRecord] = []
        while try s.step() { rows.append(Self.doc(s, workspaceId: workspaceId)) }
        return rows
    }

    public func files(workspaceId: String, context: WorkContext, limit: Int = 500) throws -> [FileRecord] {
        let filter = Self.contextFilter(context, workspaceId: workspaceId)
        let s = try db.prepare("""
        SELECT \(Self.fileColumns) FROM files WHERE workspace_id = ? AND \(filter.sql) AND archived = 0
        ORDER BY display_name COLLATE NOCASE, id LIMIT ?
        """)
        try s.bind([.text(workspaceId)] + filter.bindings + [.int(Int64(limit))])
        var rows: [FileRecord] = []
        while try s.step() { rows.append(Self.file(s, workspaceId: workspaceId)) }
        return rows
    }

    // Only an explicitly stored lifecycle excludes attention. A missing parent can
    // be unloaded or paginated and must retain its real unread state.
    static let attentionEligibleSQL = """
      NOT EXISTS (SELECT 1 FROM tasks t WHERE view_states.resource_type = 'task'
        AND t.workspace_id = view_states.workspace_id AND t.id = view_states.resource_id
        AND lower(trim(t.state)) IN ('archive', 'archived', 'cancelled', 'canceled'))
      AND NOT EXISTS (SELECT 1 FROM docs d WHERE view_states.resource_type = 'document'
        AND d.workspace_id = view_states.workspace_id AND d.id = view_states.resource_id AND d.archived = 1)
      AND NOT EXISTS (SELECT 1 FROM threads t WHERE view_states.resource_type = 'thread'
        AND t.workspace_id = view_states.workspace_id AND t.id = view_states.resource_id AND (t.archived = 1 OR t.deleted = 1))
      """

    /// Channels with unread or attention-needing activity (any resource in them), for the sidebar.
    public func unreadChannelIds(workspaceId: String) throws -> Set<String> {
        let types = try attentionTypes(workspaceId: workspaceId)
        let allowed = ["thread", "task", "document"].filter { types.allows($0 == "thread" ? "chat" : $0) }
        guard !allowed.isEmpty else { return [] }
        let query = try db.prepare("""
        SELECT DISTINCT channel_id FROM view_states
        WHERE workspace_id = ? AND channel_id IS NOT NULL
          AND resource_type IN (\(allowed.map { _ in "?" }.joined(separator: ",")))
          AND (\(Self.attentionEligibleSQL))
          AND (CASE WHEN channel_mentions_only = 1 THEN COALESCE(mention_activity_version, 0)
               ELSE MAX(activity_version, COALESCE(attention_activity_version, 0)) END) > viewed_activity_version
        """)
        try query.bind([.text(workspaceId)] + allowed.map(SQLValue.text))
        var ids = Set<String>()
        while try query.step() { if let id = query.text(0) { ids.insert(id) } }
        return ids
    }
}

/// A conversation inside a channel, for the channel's thread list: what it is about, how much was said and when.
public struct ThreadSummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let channelId: String
    /// Tower's thread title (derived from the source message when not set), or nil when only messages are stored.
    public let title: String?
    /// The first stored message (the root), as shown in the channel.
    public let rootBody: String
    public let rootSender: String?
    /// The newest message and its sender (activity cue).
    public let latestBody: String
    public let latestSender: String?
    public let replyCount: Int
    public let lastActivityAt: String
    public let archived: Bool

    public init(id: String, channelId: String, title: String?, rootBody: String, rootSender: String?, latestBody: String = "",
                latestSender: String? = nil, replyCount: Int, lastActivityAt: String, archived: Bool = false) {
        self.id = id; self.channelId = channelId; self.title = title; self.rootBody = rootBody; self.rootSender = rootSender
        self.latestBody = latestBody; self.latestSender = latestSender; self.replyCount = replyCount
        self.lastActivityAt = lastActivityAt; self.archived = archived
    }
}

extension StoreReader {
    /// Threads of a channel with replies, newest activity first. Threads known only from their messages (no thread
    /// record, or no stored source message) are included, so no synced conversation is hidden.
    public func channelThreads(workspaceId: String, channelId: String, limit: Int = 200, minimumMessages: Int = 2) throws -> [ThreadSummary] {
        // Resolve canonical and inherited IDs with their composite indexes first.
        // An OR with a correlated membership EXISTS scans the whole workspace for
        // every summary field and monopolizes the reader shared with Deck.
        let s = try db.prepare("""
        WITH ids(id) AS (
          SELECT id FROM threads WHERE workspace_id = ?1 AND channel_id = ?2 AND deleted = 0
          UNION SELECT DISTINCT thread_id FROM messages WHERE workspace_id = ?1 AND channel_id = ?2 AND thread_id IS NOT NULL AND deleted = 0
        ),
        stats AS (
          SELECT ids.id AS id,
            (SELECT COUNT(*) FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = ids.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = ids.id) AND m.deleted = 0) AS total,
            (SELECT MAX(m.created_at) FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = ids.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = ids.id) AND m.deleted = 0) AS last_at
          FROM ids
        )
        SELECT stats.id, t.title, t.archived, stats.total, COALESCE(stats.last_at, t.latest, t.updated_at),
          (SELECT body FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = stats.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = stats.id) AND m.deleted = 0 ORDER BY created_at, id LIMIT 1),
          (SELECT COALESCE(sender_label, sender_npub) FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = stats.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = stats.id) AND m.deleted = 0 ORDER BY created_at, id LIMIT 1),
          (SELECT body FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = stats.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = stats.id) AND m.deleted = 0 ORDER BY created_at DESC, id DESC LIMIT 1),
          (SELECT sender_npub FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = stats.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = stats.id) AND m.deleted = 0 ORDER BY created_at DESC, id DESC LIMIT 1),
          (SELECT sender_npub FROM messages m WHERE m.workspace_id = ?1 AND m.id IN (SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = stats.id UNION SELECT message_id FROM thread_membership WHERE workspace_id = ?1 AND thread_id = stats.id) AND m.deleted = 0 ORDER BY created_at, id LIMIT 1)
        FROM stats LEFT JOIN threads t ON t.workspace_id = ?1 AND t.id = stats.id
        WHERE stats.total >= ?4 AND coalesce(t.deleted, 0) = 0
        ORDER BY COALESCE(stats.last_at, t.latest, t.updated_at) DESC, stats.id LIMIT ?3
        """)
        try s.bind([.text(workspaceId), .text(channelId), .int(Int64(limit)), .int(Int64(minimumMessages))])
        var rows: [ThreadSummary] = []
        while try s.step() {
            let total = Int(s.int(3))
            rows.append(ThreadSummary(id: s.text(0)!, channelId: channelId, title: s.text(1), rootBody: s.text(5) ?? "",
                                      rootSender: s.text(9) ?? s.text(6), latestBody: s.text(7) ?? "", latestSender: s.text(8),
                                      replyCount: max(0, total - 1), lastActivityAt: s.text(4) ?? "", archived: s.int(2) != 0))
        }
        return rows
    }

    /// Thread titles for a channel, for labelling thread roots in its message list.
    public func threadTitles(workspaceId: String, channelId: String) throws -> [String: String] {
        let s = try db.prepare("SELECT id, title FROM threads WHERE workspace_id = ? AND channel_id = ? AND deleted = 0 AND title IS NOT NULL AND title <> ''")
        try s.bind([.text(workspaceId), .text(channelId)])
        var titles: [String: String] = [:]
        while try s.step() { titles[s.text(0)!] = s.text(1)! }
        return titles
    }
}


extension StoreReader {
    /// Only saved message creation timestamps establish recent conversation activity.
    /// Retained revoked records, including revoked parents, must not keep a DM active.
    public func conversationActivity(workspaceId: String) throws -> [String: String] {
        func eligible(_ alias: String) -> String {
            "coalesce(json_extract(\(alias).raw, '$.access_removed'), 0) = 0 AND coalesce(json_extract(\(alias).raw, '$.record_state'), 'active') NOT IN ('deleted', 'revoked', 'access_removed') AND json_extract(\(alias).raw, '$.deleted_at') IS NULL"
        }
        let statement = try db.prepare("""
        SELECT m.channel_id, MAX(m.created_at) FROM messages m
        WHERE m.workspace_id = ?1 AND m.deleted = 0 AND \(eligible("m"))
          AND NOT EXISTS (SELECT 1 FROM threads t WHERE t.workspace_id = m.workspace_id AND t.id = m.thread_id AND (t.deleted != 0 OR NOT (\(eligible("t")))))
          AND NOT EXISTS (SELECT 1 FROM channels c WHERE c.workspace_id = m.workspace_id AND c.id = m.channel_id AND NOT (\(eligible("c"))))
          AND NOT EXISTS (SELECT 1 FROM channels c JOIN scopes s ON s.workspace_id = c.workspace_id AND s.id = c.scope_id WHERE c.workspace_id = m.workspace_id AND c.id = m.channel_id AND NOT (\(eligible("s"))))
          AND NOT EXISTS (SELECT 1 FROM workspaces w WHERE w.workspace_id = m.workspace_id AND NOT (\(eligible("w"))))
        GROUP BY m.channel_id
        """)
        try statement.bind([.text(workspaceId)])
        var result: [String: String] = [:]
        while try statement.step() {
            if let channel = statement.text(0), let activity = statement.text(1) { result[channel] = activity }
        }
        return result
    }
}
