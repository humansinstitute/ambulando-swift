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
    public enum ScopeFilter: String, Sendable, CaseIterable, Codable { case all = "All", unread = "Unread", mine = "Mine" }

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
        /// Assigned to, created by, participated in, or mentioning the current viewer (for the Mine filter).
        public var isMine = false
        /// Chat: reply count (messages after the root post).
        public var replyCount = 0
        /// Agent npub actively working on this record, when `workingUntil` is set.
        public var workingAgentNpub: String? = nil
        /// Task assignee npub, when set.
        public var assigneeNpub: String? = nil
        /// Chat: sender npub of the latest message, when known.
        public var latestSenderNpub: String? = nil
        /// Lower-cased text searched by the Inbox search field.
        public let searchText: String
        public var id: String { "\(kind.rawValue):\(recordId)" }
        public func isWorking(at serverNow: Date) -> Bool { workingUntil.map { serverNow < $0 } ?? false }
    }

    /// One task currently in `in_progress` state for the Deck supporting column (independent of the 5-day activity filter).
    public struct InProgressTask: Sendable, Equatable, Identifiable {
        public let id: String
        public let channelId: String
        public let scopeId: String?
        public let title: String
        public let activityAt: String
        public let assigneeNpub: String?
        /// Non-nil when a live agent lifecycle is actively working on this task's linked thread.
        public let workingUntil: Date?
        public let workingAgentNpub: String?
        public func isAgentWorking(at serverNow: Date) -> Bool { workingUntil.map { serverNow < $0 } ?? false }
    }

    /// Bounded summary of strictly `in_progress` tasks in the current context.
    public struct InProgressSummary: Sendable, Equatable {
        public var totalCount: Int = 0
        public var visible: [InProgressTask] = []
        public init(totalCount: Int = 0, visible: [InProgressTask] = []) {
            self.totalCount = totalCount
            self.visible = visible
        }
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
        public let latestSenderNpub: String?
        public let viewerParticipated: Bool
        public init(threadId: String, channelId: String, isThread: Bool, title: String?, rootBody: String?, latestBody: String,
                    latestAt: String, messageCount: Int, latestSenderNpub: String? = nil, viewerParticipated: Bool = false) {
            self.threadId = threadId; self.channelId = channelId; self.isThread = isThread; self.title = title; self.rootBody = rootBody
            self.latestBody = latestBody; self.latestAt = latestAt; self.messageCount = messageCount
            self.latestSenderNpub = latestSenderNpub; self.viewerParticipated = viewerParticipated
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
        /// Current viewer's npub, used to evaluate `isMine` without network calls.
        public var viewerNpub: String? = nil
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
        guard let at = activityDate(activityAt) else { return false }
        return at >= now.addingTimeInterval(-Double(windowDays) * 24 * 60 * 60) && at <= now
    }

    /// Every Deck Inbox item in `context`, newest first: the latest five days for Deck and Home, or the full history
    /// (`windowed: false`) for Activity.
    public static func inbox(_ sources: Sources, context: WorkContext, windowed: Bool = true) -> [Item] {
        // Unread as Home and Deck show it: new activity, or marked unread by the viewer (the override Tower keeps for them).
        let unread = Dictionary(sources.viewStates.map { ("\($0.resourceType.rawValue):\($0.resourceId)", $0.unread || $0.inboxMarkedUnread) }, uniquingKeysWith: { a, b in a || b })
        let dismissed = Dictionary(sources.viewStates.map { ("\($0.resourceType.rawValue):\($0.resourceId)", $0.isInboxDismissed) }, uniquingKeysWith: { a, b in a || b })
        let mentionedOrAttention = Dictionary(sources.viewStates.map {
            ("\($0.resourceType.rawValue):\($0.resourceId)", ($0.mentionActivityVersion ?? 0) > 0 || $0.needsAttention)
        }, uniquingKeysWith: { a, b in a || b })
        let mutedChannels = Set(sources.viewStates.filter(\.channelMentionsOnly).compactMap(\.channelId))
        let working = workingAgents(sources.activities, now: sources.now)
        let viewer = sources.viewerNpub.flatMap { $0.isEmpty ? nil : $0 }
        func showsWorking(_ key: String, _ channelId: String?) -> (until: Date, agentNpub: String)? {
            channelId.map { mutedChannels.contains($0) } ?? false ? nil : working[key]
        }
        func rawCreator(_ raw: Data) -> String? {
            guard !raw.isEmpty, let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return nil }
            return (o["created_by_actor_npub"] as? String) ?? (o["uploaded_by_npub"] as? String) ?? (o["sender_npub"] as? String)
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
            let work = showsWorking("thread:\(thread.threadId)", thread.channelId)
            let mine = viewer != nil && (thread.viewerParticipated || thread.latestSenderNpub == viewer || mentionedOrAttention["thread:\(thread.threadId)"] == true)
            items.append(Item(kind: .chat, recordId: thread.threadId, channelId: thread.channelId, scopeId: scope(nil, thread.channelId),
                              title: title, subtitle: MentionCodec.plain(thread.latestBody), reason: thread.messageCount == 0 ? "Conversation updated" : thread.messageCount == 1 ? "1 message" : "\(thread.messageCount) messages",
                              activityAt: thread.latestAt, isUnread: unread["thread:\(thread.threadId)"] == true,
                              workingUntil: work?.until, taskState: nil, isThread: thread.isThread,
                              isDismissed: dismissed["thread:\(thread.threadId)"] == true,
                              isMine: mine, replyCount: max(0, thread.messageCount - 1),
                              workingAgentNpub: work?.agentNpub, latestSenderNpub: thread.latestSenderNpub,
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
            let work = showsWorking("task:\(task.id)", task.channelId) ?? task.threadId.flatMap { showsWorking("thread:\($0)", task.channelId) }
            let mine = viewer != nil && (task.assignedToNpub == viewer || task.createdByNpub == viewer || mentionedOrAttention["task:\(task.id)"] == true)
            items.append(Item(kind: .task, recordId: task.id, channelId: task.channelId, scopeId: scope(task.scopeId, task.channelId),
                              title: task.title.isEmpty ? "Untitled task" : task.title, subtitle: label,
                              reason: commentDrove ? "\(comments!.count) recent \(comments!.count == 1 ? "comment" : "comments")"
                                                   : (task.updatedAt.isEmpty ? "Task created" : "Task updated"),
                              activityAt: activity, isUnread: isUnread, workingUntil: work?.until, taskState: task.state,
                              isDismissed: dismissed["task:\(task.id)"] == true,
                              isMine: mine, workingAgentNpub: work?.agentNpub, assigneeNpub: task.assignedToNpub,
                              searchText: [task.title, task.description ?? "", task.state, label].joined(separator: " ").lowercased()))
        }
        for doc in sources.docs where !doc.archived && matches(doc.scopeId, doc.channelId) {
            let comments = sources.docComments[doc.id]
            let updated = doc.updatedAt.isEmpty ? doc.createdAt : doc.updatedAt
            let activity = max(updated, comments?.latestAt ?? "")
            guard !activity.isEmpty else { continue }
            let open = comments?.count ?? 0
            let work = showsWorking("document:\(doc.id)", doc.channelId)
            let mine = viewer != nil && (mentionedOrAttention["document:\(doc.id)"] == true || rawCreator(doc.raw) == viewer)
            items.append(Item(kind: .document, recordId: doc.id, channelId: doc.channelId, scopeId: scope(doc.scopeId, doc.channelId),
                              title: doc.title.isEmpty ? "Untitled document" : doc.title, subtitle: doc.summary ?? "Document",
                              reason: open > 0 ? "\(open) unresolved \(open == 1 ? "comment" : "comments")" : (doc.updatedAt.isEmpty ? "Document created" : "Document updated"),
                              activityAt: activity, isUnread: unread["document:\(doc.id)"] == true, workingUntil: work?.until, taskState: nil,
                              isDismissed: dismissed["document:\(doc.id)"] == true,
                              isMine: mine, workingAgentNpub: work?.agentNpub,
                              searchText: [doc.title, doc.summary ?? ""].joined(separator: " ").lowercased()))
        }
        for file in sources.files where !file.archived && matches(file.scopeId, file.channelId) {
            let activity = file.updatedAt.isEmpty ? file.createdAt : file.updatedAt
            let mine = viewer != nil && (mentionedOrAttention["file:\(file.id)"] == true || rawCreator(file.raw) == viewer)
            items.append(Item(kind: .file, recordId: file.id, channelId: file.channelId, scopeId: scope(file.scopeId, file.channelId),
                              title: file.displayName, subtitle: file.description ?? file.contentType ?? "File",
                              reason: file.updatedAt.isEmpty || file.updatedAt == file.createdAt ? "Uploaded file" : "Edited file",
                              activityAt: activity, isUnread: unread["file:\(file.id)"] == true, workingUntil: nil, taskState: nil,
                              isDismissed: dismissed["file:\(file.id)"] == true, isMine: mine,
                              searchText: [file.displayName, file.description ?? "", file.contentType ?? ""].joined(separator: " ").lowercased()))
        }
        return items.filter { !windowed || withinWindow($0.activityAt, now: sources.now) }
            .sorted { a, b in a.activityAt != b.activityAt ? a.activityAt > b.activityAt : a.id < b.id }
    }

    /// Strictly `in_progress` tasks in `context`, ordered by most recent meaningful activity, independent of the 5-day window.
    public static func inProgressTasks(_ sources: Sources, context: WorkContext, limit: Int = 5) -> InProgressSummary {
        let working = workingAgents(sources.activities, now: sources.now)
        let workingUpdated: [String: String] = {
            var map: [String: String] = [:]
            for a in sources.activities where AgentLiveness.isWorking(a, now: sources.now) {
                guard let thread = a.threadId else { continue }
                let key = "thread:\(thread)"
                let at = a.updatedAt.isEmpty ? a.createdAt : a.updatedAt
                if at > (map[key] ?? "") { map[key] = at }
            }
            return map
        }()
        func scope(_ scopeId: String?, _ channelId: String?) -> String? { scopeId ?? channelId.flatMap { sources.channelScopes[$0] } }
        func matches(_ scopeId: String?, _ channelId: String?) -> Bool {
            guard let wanted = context.scopeId else { return true }
            if let channel = context.channelId { return channelId == channel }
            return scope(scopeId, channelId) == wanted
        }
        var rows: [InProgressTask] = []
        for task in sources.tasks where task.state.lowercased() == TaskState.inProgress.rawValue && matches(task.scopeId, task.channelId) {
            let updated = task.updatedAt.isEmpty ? task.createdAt : task.updatedAt
            let commentAt = sources.taskComments[task.id]?.latestAt ?? ""
            let work = task.threadId.flatMap { working["thread:\($0)"] }
            let liveAt = task.threadId.flatMap { workingUpdated["thread:\($0)"] } ?? ""
            let activity = max(max(updated, commentAt), liveAt)
            rows.append(InProgressTask(id: task.id, channelId: task.channelId, scopeId: scope(task.scopeId, task.channelId),
                                       title: task.title.isEmpty ? "Untitled task" : task.title,
                                       activityAt: activity, assigneeNpub: task.assignedToNpub,
                                       workingUntil: work?.until, workingAgentNpub: work?.agentNpub))
        }
        rows.sort { a, b in a.activityAt != b.activityAt ? a.activityAt > b.activityAt : a.id < b.id }
        return InProgressSummary(totalCount: rows.count, visible: Array(rows.prefix(max(0, limit))))
    }

    /// Human date-section heading for chronological activity lists ("Today", "Yesterday", weekday, or short date).
    public static func daySection(_ activityAt: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = activityDate(activityAt) else { return "Earlier" }
        return heading(date, now: now, calendar: calendar)
    }

    private static func activityDate(_ text: String) -> Date? {
        // FormatStyle reuses Foundation's parser. Preserve legacy Tower spellings on the slow path.
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text))
            ?? ISO8601DateFormatter.tower.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func heading(_ date: Date, now: Date, calendar: Calendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day
        if days == 0 { return "Today" }
        if days == 1 { return "Yesterday" }
        // Calendar(identifier:) can carry an empty ICU locale that abbreviates even wide weekdays.
        let locale = calendar.locale.flatMap { $0.identifier.isEmpty ? nil : $0 } ?? .current
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if let days, (2..<7).contains(days) { return date.formatted(style.weekday(.wide)) }
        let short = style.day().month(.abbreviated)
        return date.formatted(calendar.component(.year, from: date) == calendar.component(.year, from: now) ? short : short.year())
    }

    public static func groupedByDay(_ items: ArraySlice<Item>, now: Date = Date(), calendar: Calendar = .current)
        -> [(day: String, items: [Item])] {
        var headings: [Date: String] = [:]
        var order: [String] = []
        var groups: [String: [Item]] = [:]
        for item in items {
            var label = "Earlier"
            if let date = activityDate(item.activityAt) {
                let start = calendar.startOfDay(for: date)
                if headings[start] == nil { headings[start] = heading(date, now: now, calendar: calendar) }
                label = headings[start] ?? label
            }
            if groups[label] == nil { order.append(label) }
            groups[label, default: []].append(item)
        }
        return order.map { ($0, groups[$0] ?? []) }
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

    /// The web's type toggles, scope shortcut (All / Unread / Mine) and search: any combination of kinds, then a
    /// case-insensitive substring match.
    public static func filter(_ items: [Item], kinds: Set<Kind>, scope: ScopeFilter = .all, query: String) -> [Item] {
        let needle = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return items.filter { item in
            guard kinds.contains(item.kind) else { return false }
            switch scope {
            case .all: break
            case .unread: if !item.isUnread { return false }
            case .mine: if !item.isMine { return false }
            }
            return needle.isEmpty || item.searchText.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(needle)
        }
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
        workingAgents(activities, now: now).mapValues(\.until)
    }

    static func workingAgents(_ activities: [AgentActivityRecord], now: Date) -> [String: (until: Date, agentNpub: String)] {
        var keys: [String: (until: Date, agentNpub: String)] = [:]
        for a in activities where AgentLiveness.isWorking(a, now: now) {
            guard let thread = a.threadId, let until = AgentLiveness.clearsAt(a) else { continue }
            let key = "thread:\(thread)"
            if let existing = keys[key], existing.until >= until { continue }
            keys[key] = (until, a.agentNpub)
        }
        return keys
    }
}

extension StoreReader {
    /// Newest `limit` conversations with their latest stored message, optionally limited to `channelIds`.
    public func deckThreads(workspaceId: String, channelIds: [String]?, limit: Int = 300, viewerNpub: String? = nil) throws -> [DeckActivity.ThreadActivity] {
        if let channelIds, channelIds.isEmpty { return [] }
        let filter = channelIds.map { "AND m.channel_id IN (\($0.indices.map { "?\($0 + 4)" }.joined(separator: ",")))" } ?? ""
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
          SELECT m.id, m.channel_id, m.created_at, m.sender_npub, COALESCE(m.thread_id, t.thread_id) AS canonical_thread_id,
            CASE WHEN m.thread_id IS NULL OR m.thread_id = t.thread_id THEN t.source_message_id END AS canonical_source_id
          FROM messages m
          LEFT JOIN source_threads t ON t.channel_id = m.channel_id AND t.source_message_id = m.id
          WHERE m.workspace_id = ?1 AND m.deleted = 0 \(filter)
        ), latest AS (
          SELECT COALESCE(canonical_thread_id, id) AS tid, MIN(channel_id) AS channel, MAX(created_at) AS at, COUNT(*) AS n,
                 MAX(canonical_thread_id IS NOT NULL) AS threaded, MIN(canonical_source_id) AS source_id,
                 MAX(CASE WHEN ?2 <> '' AND sender_npub = ?2 THEN 1 ELSE 0 END) AS viewer_in
          FROM conversations GROUP BY tid ORDER BY at DESC, tid LIMIT ?3
        ), resolved AS (
          SELECT latest.tid, latest.channel, latest.at, latest.n, latest.threaded, latest.source_id, latest.viewer_in,
            CASE WHEN latest.threaded THEN
              (SELECT l.id FROM (
                SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = latest.tid
                UNION SELECT latest.source_id) ids
                CROSS JOIN messages l ON l.workspace_id = ?1 AND l.id = ids.id
                WHERE l.deleted = 0 \(filter.replacingOccurrences(of: "m.channel_id", with: "l.channel_id")) ORDER BY l.created_at DESC, l.id DESC LIMIT 1)
            ELSE latest.tid END AS latest_msg_id
          FROM latest
          WHERE NOT EXISTS (SELECT 1 FROM threads x WHERE x.workspace_id = ?1 AND x.id = latest.tid AND (x.deleted = 1 OR x.archived = 1))
        )
        SELECT r.tid, r.channel, r.at, r.n, r.threaded,
          (SELECT t.title FROM threads t WHERE t.workspace_id = ?1 AND t.id = r.tid AND t.deleted = 0),
          (SELECT root.body FROM (
            SELECT id FROM messages WHERE workspace_id = ?1 AND thread_id = r.tid AND thread_source_id = id AND deleted = 0
            UNION SELECT r.source_id) ids
            CROSS JOIN messages root ON root.workspace_id = ?1 AND root.id = ids.id
            WHERE root.deleted = 0 \(filter.replacingOccurrences(of: "m.channel_id", with: "root.channel_id")) LIMIT 1),
          lm.body,
          lm.sender_npub,
          r.viewer_in
        FROM resolved r
        LEFT JOIN messages lm ON lm.workspace_id = ?1 AND lm.id = r.latest_msg_id
        ORDER BY r.at DESC, r.tid
        """)
        try s.bind([.text(workspaceId), .text(viewerNpub ?? ""), .int(Int64(limit))] + (channelIds ?? []).map { .text($0) })
        var rows: [DeckActivity.ThreadActivity] = []
        while try s.step() {
            rows.append(.init(threadId: s.text(0)!, channelId: s.text(1)!, isThread: s.int(4) != 0, title: s.text(5), rootBody: s.text(6),
                              latestBody: s.text(7) ?? "", latestAt: s.text(2) ?? "", messageCount: Int(s.int(3)),
                              latestSenderNpub: s.text(8), viewerParticipated: s.int(9) != 0))
        }
        // Inbox hydration and live events fetch canonical thread metadata before its
        // transcript. A message-only projection hides that conversation until opened,
        // and an old cached message can incorrectly date it below newer documents.
        let summaryFilter = channelIds.map { "AND t.channel_id IN (\($0.indices.map { "?\($0 + 2)" }.joined(separator: ",")))" } ?? ""
        let summaries = try db.prepare("""
        SELECT t.id, t.channel_id, t.title, t.latest, t.updated_at FROM threads t
        WHERE t.workspace_id = ?1 AND t.deleted = 0 AND t.archived = 0 \(summaryFilter)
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
                               latestAt: max(updated, cached?.latestAt ?? ""), messageCount: cached?.messageCount ?? 0,
                               latestSenderNpub: cached?.latestSenderNpub, viewerParticipated: cached?.viewerParticipated ?? false)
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
