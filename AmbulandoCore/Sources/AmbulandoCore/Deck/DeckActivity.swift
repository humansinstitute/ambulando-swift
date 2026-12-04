import Foundation

/// Deck's Inbox and Recent cards, built from the local store with the web app's rules (sol
/// `autopilot-overview-manager.js`: `buildAutopilotOverviewThreads/Tasks/Documents/Files`, `buildAutopilotOverviewInbox`,
/// `filterAutopilotOverviewInbox`, `buildRecentChannels`).
///
/// Deck's Inbox is an activity feed for the current Scope | Channel: conversations, open tasks (finished ones only while
/// unread), documents and files, newest first. Unread comes from Tower's view states, "working" from agent
/// activity that has not ended. It is not the unread-only list the build 3–8 Inbox tab showed.
public enum DeckActivity {
    public enum Kind: String, Sendable, CaseIterable, Codable { case chat, task, document, file }

    public struct Item: Sendable, Equatable, Identifiable {
        public let kind: Kind
        public let recordId: String
        public let channelId: String?
        public let scopeId: String?
        public let title: String
        /// Chat: latest message; task: state label; document: summary; file: description or type.
        public let subtitle: String
        /// Why it is here ("2 recent comments", "Task updated", …).
        public let reason: String
        public let activityAt: String
        public let isUnread: Bool
        /// Server time until which an agent is working on this record (its live lifecycles' lease deadline plus grace),
        /// evaluated when shown so a lease that passes while the list is on screen clears without a reload.
        public let workingUntil: Date?
        public let taskState: String?
        /// Chat: false for a legacy saved message requiring explicit canonical thread adoption.
        public var isThread = true
        /// The viewer's personal "done with this" for Home and Deck. Never touches the record, anyone else's inbox, chat or
        /// channel badges, Activity or notifications.
        public var isDismissed = false
        /// Lower-cased text searched by the Inbox search field.
        public let searchText: String
        public var id: String { "\(kind.rawValue):\(recordId)" }
        public func isWorking(at serverNow: Date) -> Bool { workingUntil.map { serverNow < $0 } ?? false }
    }

    /// One conversation with its latest stored message (a Deck chat card or a Recent channel row).
    public struct ThreadActivity: Sendable, Equatable {
        public let threadId: String
        public let channelId: String
        /// False for a legacy saved message requiring explicit canonical thread adoption.
        public let isThread: Bool
        public let title: String?
        public let rootBody: String?
        public let latestBody: String
        public let latestAt: String
        public let messageCount: Int
        public init(threadId: String, channelId: String, isThread: Bool, title: String?, rootBody: String?, latestBody: String,
                    latestAt: String, messageCount: Int) {
            self.threadId = threadId; self.channelId = channelId; self.isThread = isThread; self.title = title; self.rootBody = rootBody
            self.latestBody = latestBody; self.latestAt = latestAt; self.messageCount = messageCount
        }
    }

    /// Comment activity per parent record: count and newest time (tasks: comments by others; documents: open comments).
    public struct CommentActivity: Sendable, Equatable {
        public var count: Int
        public var latestAt: String?
        public init(count: Int, latestAt: String?) { self.count = count; self.latestAt = latestAt }
    }

    public struct Sources: Sendable {
        public var threads: [ThreadActivity] = []
        public var tasks: [TaskRecord] = []
        public var docs: [DocRecord] = []
        public var files: [FileRecord] = []
        public var viewStates: [ViewStateRecord] = []
        public var taskComments: [String: CommentActivity] = [:]
        public var docComments: [String: CommentActivity] = [:]
        public var activities: [AgentActivityRecord] = []
        /// Tower's time when the sources were read (lifecycles whose lease already passed are not working).
        public var now = Date()
        /// Channel → scope, for records stored without a scope id.
        public var channelScopes: [String: String] = [:]
        public init() {}
    }

    /// Task states the web counts as "completed": shown only while unread.
    static let completedStates: Set<String> = ["done", "complete", "completed"]
    static let terminalStates: Set<String> = ["done", "complete", "completed", "archive", "archived", "cancelled", "canceled"]

    /// Resolve persisted read positions for caller-selected resources within the context.
    /// UI bulk actions use `visibleReadResources` to bound this selection to displayed rows.
    public static func readResources(_ states: [ViewStateRecord], kinds: Set<Kind>, context: WorkContext,
                                     channelScopes: [String: String]) -> [ViewStateRecord] {
        states.filter { state in
            let kind: Kind = switch state.resourceType { case .thread: .chat; case .task: .task; case .document: .document; case .file: .file }
            guard kinds.contains(kind), state.underlyingUnread || state.needsAttention || state.inboxMarkedUnread else { return false }
            guard let scope = context.scopeId else { return true }
            if let channel = context.channelId { return state.channelId == channel }
            return (state.scopeId ?? state.channelId.flatMap { channelScopes[$0] }) == scope
        }
    }

    /// A UI bulk acknowledgement is bounded by the rows actually displayed after preference, type, search and paging filters.
    public static func visibleReadResources(_ states: [ViewStateRecord], items: [Item], kinds: Set<Kind>, query: String,
                                            limit: Int, context: WorkContext, channelScopes: [String: String]) -> [ViewStateRecord] {
        let ids = Set(filter(items, kinds: kinds, query: query).prefix(max(0, limit)).map(\.id))
        let visible = states.filter { state in
            let kind = state.resourceType == .thread ? "chat" : state.resourceType.rawValue
            return ids.contains("\(kind):\(state.resourceId)")
        }
        return readResources(visible, kinds: kinds, context: context, channelScopes: channelScopes)
    }

    /// Deck and Home show the latest five days of activity; older records stay reachable from Activity and search.
    public static let windowDays = 5

    /// True when `activityAt` is inside the window ending at `now` (inclusive: exactly five days old is still shown). Shared vectors
    /// (`ambulando-inbox-source-join` v1): a time that cannot be read, or that lies after Tower's `now`, is not shown in the five-day
    /// views (Activity, which is unwindowed, still lists it), so a malformed or forged stamp can neither pin nor hide a card.
    public static func withinWindow(_ activityAt: String, now: Date) -> Bool {
        guard let at = ISO8601DateFormatter.tower.date(from: activityAt) ?? ISO8601DateFormatter().date(from: activityAt) else { return false }
        return at >= now.addingTimeInterval(-Double(windowDays) * 24 * 60 * 60) && at <= now
    }

    /// Every Deck Inbox item in `context`, newest first: the latest five days for Deck and Home, or the full history
    /// (`windowed: false`) for Activity.
    public static func inbox(_ sources: Sources, context: WorkContext, windowed: Bool = true) -> [Item] {
        // Unread as Home and Deck show it: new activity, or marked unread by the viewer (the override Tower keeps for them).
        let unread = Dictionary(sources.viewStates.map { ("\($0.resourceType.rawValue):\($0.resourceId)", $0.unread || $0.inboxMarkedUnread) }, uniquingKeysWith: { a, b in a || b })
        let dismissed = Dictionary(sources.viewStates.map { ("\($0.resourceType.rawValue):\($0.resourceId)", $0.isInboxDismissed) }, uniquingKeysWith: { a, b in a || b })
        let mutedChannels = Set(sources.viewStates.filter(\.channelMentionsOnly).compactMap(\.channelId))
        let working = workingKeys(sources.activities, now: sources.now)
        func showsWorking(_ key: String, _ channelId: String?) -> Date? {
            channelId.map { mutedChannels.contains($0) } ?? false ? nil : working[key]
        }
        func scope(_ scopeId: String?, _ channelId: String?) -> String? { scopeId ?? channelId.flatMap { sources.channelScopes[$0] } }
        func matches(_ scopeId: String?, _ channelId: String?) -> Bool {
            guard let wanted = context.scopeId else { return true }
            if let channel = context.channelId { return channelId == channel }
            return scope(scopeId, channelId) == wanted
        }
        var items: [Item] = []
        for thread in sources.threads where matches(nil, thread.channelId) {
            let title = threadTitle(thread)
            items.append(Item(kind: .chat, recordId: thread.threadId, channelId: thread.channelId, scopeId: scope(nil, thread.channelId),
                              title: title, subtitle: MentionCodec.plain(thread.latestBody), reason: thread.messageCount == 0 ? "Conversation updated" : thread.messageCount == 1 ? "1 message" : "\(thread.messageCount) messages",
                              activityAt: thread.latestAt, isUnread: unread["thread:\(thread.threadId)"] == true,
                              workingUntil: showsWorking("thread:\(thread.threadId)", thread.channelId), taskState: nil, isThread: thread.isThread,
                              isDismissed: dismissed["thread:\(thread.threadId)"] == true,
                              searchText: [title, thread.latestBody, thread.rootBody ?? ""].joined(separator: " ").lowercased()))
        }
        for task in sources.tasks where matches(task.scopeId, task.channelId) {
            let state = task.state.lowercased()
            let isUnread = unread["task:\(task.id)"] == true
            if terminalStates.contains(state) && !(completedStates.contains(state) && isUnread) { continue }
            let comments = sources.taskComments[task.id]
            let updated = task.updatedAt.isEmpty ? task.createdAt : task.updatedAt
            let commentDrove = (comments?.latestAt ?? "") > updated
            let activity = max(updated, comments?.latestAt ?? "")
            guard !activity.isEmpty else { continue }
            let label = task.taskState?.label ?? task.state.capitalized
            items.append(Item(kind: .task, recordId: task.id, channelId: task.channelId, scopeId: scope(task.scopeId, task.channelId),
                              title: task.title.isEmpty ? "Untitled task" : task.title, subtitle: label,
                              reason: commentDrove ? "\(comments!.count) recent \(comments!.count == 1 ? "comment" : "comments")"
                                                   : (task.updatedAt.isEmpty ? "Task created" : "Task updated"),
                              activityAt: activity, isUnread: isUnread, workingUntil: showsWorking("task:\(task.id)", task.channelId), taskState: task.state,
                              isDismissed: dismissed["task:\(task.id)"] == true,
                              searchText: [task.title, task.description ?? "", task.state, label].joined(separator: " ").lowercased()))
        }
        for doc in sources.docs where !doc.archived && matches(doc.scopeId, doc.channelId) {
            let comments = sources.docComments[doc.id]
            let updated = doc.updatedAt.isEmpty ? doc.createdAt : doc.updatedAt
            let activity = max(updated, comments?.latestAt ?? "")
            guard !activity.isEmpty else { continue }
            let open = comments?.count ?? 0
            items.append(Item(kind: .document, recordId: doc.id, channelId: doc.channelId, scopeId: scope(doc.scopeId, doc.channelId),
                              title: doc.title.isEmpty ? "Untitled document" : doc.title, subtitle: doc.summary ?? "Document",
                              reason: open > 0 ? "\(open) unresolved \(open == 1 ? "comment" : "comments")" : (doc.updatedAt.isEmpty ? "Document created" : "Document updated"),
                              activityAt: activity, isUnread: unread["document:\(doc.id)"] == true, workingUntil: showsWorking("document:\(doc.id)", doc.channelId), taskState: nil,
                              isDismissed: dismissed["document:\(doc.id)"] == true,
                              searchText: [doc.title, doc.summary ?? ""].joined(separator: " ").lowercased()))
        }
        for file in sources.files where !file.archived && matches(file.scopeId, file.channelId) {
            let activity = file.updatedAt.isEmpty ? file.createdAt : file.updatedAt
            items.append(Item(kind: .file, recordId: file.id, channelId: file.channelId, scopeId: scope(file.scopeId, file.channelId),
                              title: file.displayName, subtitle: file.description ?? file.contentType ?? "File",
                              reason: file.updatedAt.isEmpty || file.updatedAt == file.createdAt ? "Uploaded file" : "Edited file",
                              activityAt: activity, isUnread: unread["file:\(file.id)"] == true, workingUntil: nil, taskState: nil,
                              isDismissed: dismissed["file:\(file.id)"] == true,
                              searchText: [file.displayName, file.description ?? "", file.contentType ?? ""].joined(separator: " ").lowercased()))
        }
        return items.filter { !windowed || withinWindow($0.activityAt, now: sources.now) }
            .sorted { a, b in a.activityAt != b.activityAt ? a.activityAt > b.activityAt : a.id < b.id }
    }

    /// Shown where a record's channel cannot be named (not synced yet, or no longer visible to this person).
    public static let unavailableSource = "Unavailable channel"

    /// The source line of a card: what it is, then where it lives, so a row reads at a glance in Deck, Home and Activity
    /// ("Thread · #design", "Task · Review · #launch"). A channel this person cannot name gets a neutral fallback, never the
    /// record's id or private text.
    public static func sourceLabel(_ item: Item, channelLabels: [String: String]) -> String {
        let channel = item.channelId.map { id in channelLabels[id].map { "#\($0)" } ?? unavailableSource }
        let kind: String = switch item.kind {
        case .chat: "Thread"
        case .task: "Task · \(item.subtitle)"
        case .document: "Document"
        case .file: "File"
        }
        return [kind, channel].compactMap { $0 }.joined(separator: " · ")
    }

    /// What changed, in one line: a conversation's latest words, otherwise the reason it is here with the document or file summary.
    public static func updateLine(_ item: Item) -> String {
        switch item.kind {
        case .chat: item.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? item.reason : item.subtitle
        case .task: item.reason
        case .document, .file:
            item.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.subtitle == "Document" || item.subtitle == "File"
                ? item.reason : "\(item.reason) · \(item.subtitle)"
        }
    }

    /// The web's type toggles and search: any combination of kinds, then a case-insensitive substring match.
    public static func filter(_ items: [Item], kinds: Set<Kind>, query: String) -> [Item] {
        let needle = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return items.filter { kinds.contains($0.kind) && (needle.isEmpty || $0.searchText.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(needle)) }
    }

    /// Recent channels: each channel's newest conversation in the scope (the channel choice is ignored, as on the web),
    /// at most `limit`.
    public static func recentChannels(_ threads: [ThreadActivity], scopeId: String?, channelScopes: [String: String], limit: Int = 10) -> [ThreadActivity] {
        var seen = Set<String>(), rows: [ThreadActivity] = []
        for thread in threads.sorted(by: { $0.latestAt != $1.latestAt ? $0.latestAt > $1.latestAt : $0.threadId < $1.threadId }) {
            if let scopeId, channelScopes[thread.channelId] != scopeId { continue }
            guard seen.insert(thread.channelId).inserted else { continue }
            rows.append(thread)
            if rows.count == limit { break }
        }
        return rows
    }

    public static func threadTitle(_ thread: ThreadActivity) -> String {
        let source = [thread.title, thread.rootBody, thread.latestBody].compactMap { $0 }.map { MentionCodec.plain($0) }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? "Conversation"
        var line = source.split(whereSeparator: \.isNewline).first.map(String.init) ?? source
        // A Markdown heading's marks are not part of the title.
        if line.hasPrefix("#") { line = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces) }
        return line.count > 90 ? String(line.prefix(90)) + "…" : line
    }

    /// Records an agent is working on now (`thread:<id>`), with the server time each stops counting as worked on: the
    /// latest clear point of its live lifecycles. A lifecycle whose lease (plus grace) already passed is not working.
    static func workingKeys(_ activities: [AgentActivityRecord], now: Date) -> [String: Date] {
        var keys: [String: Date] = [:]
        for a in activities where AgentLiveness.isWorking(a, now: now) {
            guard let thread = a.threadId, let until = AgentLiveness.clearsAt(a) else { continue }
            keys["thread:\(thread)"] = max(keys["thread:\(thread)"] ?? until, until)
        }
        return keys
    }
}

extension StoreReader {
    /// Newest `limit` conversations with their latest stored message, optionally limited to `channelIds`.
    public func deckThreads(workspaceId: String, channelIds: [String]?, limit: Int = 300) throws -> [DeckActivity.ThreadActivity] {
        if let channelIds, channelIds.isEmpty { return [] }
        let filter = channelIds.map { "AND m.channel_id IN (\($0.indices.map { "?\($0 + 2)" }.joined(separator: ",")))" } ?? ""
        // Group lightweight identities once, then fetch bodies through the existing message indexes.
        // Looking up each card in a materialized workspace-wide conversations CTE makes
        // the 300-card feed quadratic and holds the same reader needed by thread opens.
        // Candidate IDs must drive each body lookup. CROSS JOIN preserves that order:
        // otherwise a channel filter can make SQLite scan the channel for every card,
        // rebuilding its correlated IN list for every scanned message.
        let s = try db.prepare("""
        WITH source_threads AS (
          SELECT source_message_id, MIN(id) AS thread_id, MIN(channel_id) AS channel_id
          FROM threads WHERE workspace_id = ?1 AND source_message_id IS NOT NULL
          GROUP BY source_message_id HAVING COUNT(*) = 1
        ), conversations AS (
          SELECT m.id, m.channel_id, m.created_at, COALESCE(m.thread_id, t.thread_id) AS canonical_thread_id,
            CASE WHEN m.thread_id IS NULL OR m.thread_id = t.thread_id THEN t.source_message_id END AS canonical_source_id
          FROM messages m
          LEFT JOIN source_threads t ON t.channel_id = m.channel_id AND t.source_message_id = m.id
          WHERE m.workspace_id = ?1 AND m.deleted = 0 \(filter)
        ), latest AS (
          SELECT COALESCE(canonical_thread_id, id) AS tid, MIN(channel_id) AS channel, MAX(created_at) AS at, COUNT(*) AS n,
                 MAX(canonical_thread_id IS NOT NULL) AS threaded, MIN(canonical_source_id) AS source_id
          FROM conversations GROUP BY tid ORDER BY at DESC, tid LIMIT ?)
        SELECT latest.tid, latest.channel, latest.at, latest.n, latest.threaded,
          (SELECT t.title FROM threads t WHERE t.workspace_id = ?1 AND t.id = latest.tid AND t.deleted = 0),
          (SELECT r.body FROM (
            SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = latest.tid AND thread_source_id = id AND deleted = 0
            UNION SELECT latest.source_id) ids
            CROSS JOIN messages r ON r.workspace_id = ?1 AND r.id = ids.id
            WHERE r.deleted = 0 \(filter.replacingOccurrences(of: "m.channel_id", with: "r.channel_id")) LIMIT 1),
          CASE WHEN latest.threaded THEN
            (SELECT l.body FROM (
              SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = latest.tid
              UNION SELECT latest.source_id) ids
              CROSS JOIN messages l ON l.workspace_id = ?1 AND l.id = ids.id
              WHERE l.deleted = 0 \(filter.replacingOccurrences(of: "m.channel_id", with: "l.channel_id")) ORDER BY l.created_at DESC, l.id DESC LIMIT 1)
          ELSE (SELECT l.body FROM messages l WHERE l.workspace_id = ?1 AND l.id = latest.tid) END
        FROM latest
        WHERE NOT EXISTS (SELECT 1 FROM threads x WHERE x.workspace_id = ?1 AND x.id = latest.tid AND (x.deleted = 1 OR x.archived = 1))
        ORDER BY latest.at DESC, latest.tid
        """)
        try s.bind([.text(workspaceId)] + (channelIds ?? []).map { .text($0) } + [.int(Int64(limit))])
        var rows: [DeckActivity.ThreadActivity] = []
        while try s.step() {
            rows.append(.init(threadId: s.text(0)!, channelId: s.text(1)!, isThread: s.int(4) != 0, title: s.text(5), rootBody: s.text(6),
                              latestBody: s.text(7) ?? "", latestAt: s.text(2) ?? "", messageCount: Int(s.int(3))))
        }
        // Inbox hydration and live events fetch canonical thread metadata before its
        // transcript. A message-only projection hides that conversation until opened,
        // and an old cached message can incorrectly date it below newer documents.
        let summaries = try db.prepare("""
        SELECT t.id, t.channel_id, t.title, t.latest, t.updated_at FROM threads t
        WHERE t.workspace_id = ? AND t.deleted = 0 AND t.archived = 0 \(filter.replacingOccurrences(of: "m.channel_id", with: "t.channel_id"))
        ORDER BY t.updated_at DESC, t.id LIMIT ?
        """)
        try summaries.bind([.text(workspaceId)] + (channelIds ?? []).map { .text($0) } + [.int(Int64(limit))])
        var merged = Dictionary(uniqueKeysWithValues: rows.map { ($0.threadId, $0) })
        while try summaries.step() {
            let id = summaries.text(0)!, cached = merged[id], updated = summaries.text(4) ?? ""
            let newer = updated > (cached?.latestAt ?? "")
            let summaryBody = summaries.text(3)
            let body: String
            if newer { body = summaryBody ?? cached?.latestBody ?? "" }
            else { body = cached?.latestBody ?? summaryBody ?? "" }
            merged[id] = .init(threadId: id, channelId: summaries.text(1)!, isThread: true,
                               title: summaries.text(2) ?? cached?.title, rootBody: cached?.rootBody,
                               latestBody: body,
                               latestAt: max(updated, cached?.latestAt ?? ""), messageCount: cached?.messageCount ?? 0)
        }
        return Array(merged.values.sorted { $0.latestAt != $1.latestAt ? $0.latestAt > $1.latestAt : $0.threadId < $1.threadId }.prefix(max(0, limit)))
    }

    /// Comment counts and newest times per task (comments by anyone but `viewerNpub`) or per document (open comments).
    public func deckCommentActivity(workspaceId: String, parent: CommentRecord.Parent, viewerNpub: String?) throws -> [String: DeckActivity.CommentActivity] {
        let condition = parent == .task ? "AND (sender_npub IS NULL OR sender_npub <> ?)" : "AND COALESCE(status, 'open') = 'open'"
        let s = try db.prepare("""
        SELECT parent_id, COUNT(*), MAX(updated_at) FROM comments
        WHERE workspace_id = ? AND parent = ? AND deleted = 0 \(condition) GROUP BY parent_id
        """)
        var binds: [SQLValue] = [.text(workspaceId), .text(parent.rawValue)]
        if parent == .task { binds.append(.text(viewerNpub ?? "")) }
        try s.bind(binds)
        var rows: [String: DeckActivity.CommentActivity] = [:]
        while try s.step() { rows[s.text(0)!] = .init(count: Int(s.int(1)), latestAt: s.text(2)) }
        return rows
    }
}
