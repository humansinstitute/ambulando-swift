import Foundation

/// Deliberately small search language. User input is never passed through as FTS syntax.
public struct ConversationQuery: Sendable, Equatable {
    public enum Field: String, Sendable { case title, body }
    public struct Clause: Sendable, Equatable {
        public let field: Field?
        public let words: [String]
        public let phrase: Bool
        var match: String {
            let literal = words.map { "\"\($0)\"" }.joined(separator: phrase ? " + " : " AND ")
            return field.map { "\($0.rawValue) : (\(literal))" } ?? "(\(literal))"
        }
    }
    public let clauses: [Clause]
    public enum Invalid: LocalizedError, Equatable {
        case input(String)
        public var errorDescription: String? { if case .input(let text) = self { text } else { nil } }
    }
    public init(_ input: String) throws {
        guard input.count <= 2048 else { throw Invalid.input("Use a search of at most 2,048 characters.") }
        let text = Array(input.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\""))
        var index = 0
        var result: [Clause] = []
        while index < text.count {
            if text[index].isWhitespace { index += 1; continue }
            var field: Field?
            let start = index
            while index < text.count && text[index].isLetter { index += 1 }
            if index < text.count && text[index] == ":" {
                guard let parsed = Field(rawValue: String(text[start..<index]).lowercased()) else {
                    throw Invalid.input("Use title: or body: to choose a search field.")
                }
                field = parsed; index += 1
                while index < text.count && text[index].isWhitespace { index += 1 }
            } else { index = start }
            guard index < text.count else { throw Invalid.input("Add a word or quoted phrase after the field name.") }
            let phrase = text[index] == "\""
            if phrase { index += 1 }
            let valueStart = index
            while index < text.count && (phrase ? text[index] != "\"" : !text[index].isWhitespace) { index += 1 }
            let value = String(text[valueStart..<index])
            if phrase {
                guard index < text.count else { throw Invalid.input("Close the quoted phrase with a quotation mark.") }
                index += 1
                guard index == text.count || text[index].isWhitespace else { throw Invalid.input("Put a space after a quoted phrase.") }
            } else if value.contains("\"") || value.contains(":") {
                throw Invalid.input("Put phrases in quotes and use only title: or body: fields.")
            }
            let words = value.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard !words.isEmpty else { throw Invalid.input("Enter a word or a nonempty quoted phrase.") }
            if phrase { result.append(Clause(field: field, words: words, phrase: true)) }
            else { result += words.map { Clause(field: field, words: [$0], phrase: false) } }
            guard result.count <= 32 else { throw Invalid.input("Use at most 32 search terms.") }
        }
        clauses = result
    }
}

public enum ConversationFilter: String, CaseIterable, Sendable { case all = "All", unread = "Unread", mine = "Mine" }
public struct ConversationRow: Sendable, Equatable, Identifiable {
    public let summary: ThreadSummary
    public let participants: [String]
    public let unread: Bool
    public let hitMessageId: String?
    /// FTS highlight delimiters are separate from user Markdown and rendered as plain attributed text.
    public let excerpt: String
    public var standalone = false
    public var id: String { summary.id }
}

extension StoreReader {
    static func searchVisible(_ raw: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return false }
        let state = (object["record_state"] as? String ?? "active").lowercased()
        return !["deleted", "access_removed", "revoked"].contains(state) && (object["deleted_at"] == nil || object["deleted_at"] is NSNull)
    }
    public func cachedThreadIds(workspaceId: String, channelId: String) throws -> [String] {
        let statement = try db.prepare("SELECT thread_id FROM messages WHERE workspace_id = ?1 AND channel_id = ?2 AND deleted = 0 AND thread_id IS NOT NULL UNION SELECT id FROM threads WHERE workspace_id = ?1 AND channel_id = ?2 AND deleted = 0 ORDER BY 1")
        try statement.bind([.text(workspaceId), .text(channelId)])
        var ids: [String] = []
        while try statement.step() { if let id = statement.text(0) { ids.append(id) } }
        return ids
    }

    public func threadParticipantNpubs(workspaceId: String, threadId: String) throws -> [String] {
        try participants(workspaceId, [threadId])[threadId] ?? []
    }

    // This connection is read-only. Any committed writer change (including sync,
    // membership replacement and revocation) advances its SQLite data version.
    private func participants(_ workspace: String, _ ids: [String]) throws -> [String: [String]] {
        guard !ids.isEmpty else { return [:] }
        let version = try db.prepare("PRAGMA data_version")
        guard try version.step() else { throw SQLiteError(code: 1, message: "Missing SQLite data version") }
        let generation = version.int(0)
        if participantCache.workspace != workspace || participantCache.version != generation {
            participantCache = (workspace, generation, [:])
        }
        let missing = ids.filter { participantCache.values[$0] == nil }
        var result = Dictionary(ids.map { ($0, participantCache.values[$0] ?? []) }, uniquingKeysWith: { a, _ in a })
        for start in stride(from: 0, to: missing.count, by: 400) {
            let chunk = missing[start...].prefix(400)
            let placeholders = chunk.map { _ in "(?)" }.joined(separator: ",")
            let statement = try db.prepare("""
            WITH requested(tid) AS (VALUES \(placeholders)),
            ids(tid,id) AS (
              SELECT tid, m.id FROM requested CROSS JOIN messages m ON m.workspace_id = ? AND m.thread_id = tid
              UNION SELECT tid, b.message_id FROM requested CROSS JOIN thread_membership b ON b.workspace_id = ? AND b.thread_id = tid
            )
            SELECT DISTINCT tid, m.sender_npub FROM ids CROSS JOIN messages m ON m.workspace_id = ? AND m.id = ids.id
            WHERE m.deleted = 0 AND m.sender_npub IS NOT NULL ORDER BY tid, m.sender_npub
            """)
            try statement.bind(chunk.map(SQLValue.text) + Array(repeating: SQLValue.text(workspace), count: 3))
            while try statement.step() {
                result[statement.text(0)!, default: []].append(statement.text(1)!)
            }
            if participantCache.values.count + chunk.count > 1024 { participantCache.values.removeAll() }
            for id in chunk { participantCache.values[id] = result[id] }
        }
        return result
    }

    public func channelFeedLimit(workspaceId: String, channelId: String, through messageId: String) throws -> Int {
        let statement = try db.prepare("SELECT COUNT(*) FROM messages WHERE workspace_id = ?1 AND channel_id = ?2 AND deleted = 0 AND created_at >= (SELECT created_at FROM messages WHERE workspace_id = ?1 AND id = ?3)")
        try statement.bind([.text(workspaceId), .text(channelId), .text(messageId)])
        return try statement.step() ? Int(statement.int(0)) + 1 : 150
    }

    public func channelMessageCount(workspaceId: String, channelId: String) throws -> Int {
        let statement = try db.prepare("SELECT COUNT(*) FROM messages WHERE workspace_id = ? AND channel_id = ? AND deleted = 0")
        try statement.bind([.text(workspaceId), .text(channelId)])
        return try statement.step() ? Int(statement.int(0)) : 0
    }

    public func conversations(workspaceId: String, context: WorkContext, viewer: String?,
                              filter: ConversationFilter = .all, query: String = "", limit: Int = .max) throws -> [ConversationRow] {
        let parsed = try ConversationQuery(query)
        let scopes = Dictionary(try scopes(workspaceId: workspaceId).map { ($0.id, $0.raw) }, uniquingKeysWith: { _, b in b })
        let accessible = try channels(workspaceId: workspaceId).filter {
            Self.searchVisible($0.raw) && (scopes[$0.scopeId].map(Self.searchVisible) ?? true)
        }
        let allowed = Set(accessible.map(\.id))
        let channels = accessible.filter { context.contains(scopeId: $0.scopeId, channelId: $0.id) }
        guard limit > 0 else { return [] }
        var hidden = Set<String>(), created = Set<String>()
        var checked = Set<String>()
        func checkVisibility(_ ids: [String]) throws {
            let missing = ids.filter { checked.insert($0).inserted }
            for start in stride(from: 0, to: missing.count, by: 400) {
                let chunk = missing[start...].prefix(400)
                let placeholders = chunk.map { _ in "?" }.joined(separator: ",")
                let metadata = try db.prepare("SELECT id, channel_id, deleted, raw FROM threads WHERE workspace_id = ? AND id IN (\(placeholders))")
                try metadata.bind([.text(workspaceId)] + chunk.map(SQLValue.text))
                while try metadata.step() {
                    let id = metadata.text(0)!
                    guard metadata.int(2) == 0, allowed.contains(metadata.text(1)!), Self.searchVisible(metadata.blob(3)) else {
                        hidden.insert(id)
                        continue
                    }
                    if filter == .mine, let viewer,
                       let raw = try? JSONSerialization.jsonObject(with: metadata.blob(3)) as? [String: Any],
                       raw["created_by_actor_npub"] as? String == viewer { created.insert(id) }
                }
            }
        }
        let states = Dictionary(try viewStates(workspaceId: workspaceId).filter { $0.resourceType == .thread }.map { ($0.resourceId, $0.unread) }, uniquingKeysWith: { _, b in b })
        var matching: Set<String>?
        var excerpts: [String: (String?, String)] = [:]
        for clause in parsed.clauses {
            guard hasFTS else { throw ConversationQuery.Invalid.input("Indexed search is unavailable in this SQLite build.") }
            let sql = try db.prepare("""
            SELECT kind, record_id, snippet(search_index, 4, '⟦', '⟧', '…', 32), highlight(search_index, 3, '⟦', '⟧'),
                   m.thread_id, m.channel_id, m.raw, m.body, b.thread_id, owner.channel_id, owner.deleted, owner.raw
            FROM search_index
            LEFT JOIN messages m ON kind = 'message' AND m.workspace_id = search_index.workspace_id AND m.id = record_id AND m.deleted = 0
            LEFT JOIN threads owner ON owner.workspace_id = m.workspace_id AND owner.id = m.thread_id
            LEFT JOIN thread_membership b ON b.workspace_id = m.workspace_id AND b.message_id = m.id
            WHERE search_index MATCH ? AND search_index.workspace_id = ? AND kind IN ('message', 'thread')
            """)
            try sql.bind([.text(clause.match), .text(workspaceId)])
            var ids = Set<String>()
            while try sql.step() {
                guard let record = sql.text(1) else { continue }
                if sql.text(0) == "thread" {
                    ids.insert(record)
                    if excerpts[record] == nil { excerpts[record] = (nil, sql.text(3) ?? "") }
                } else if let channel = sql.text(5), allowed.contains(channel), Self.searchVisible(sql.blob(6)) {
                    // Check canonical ownership even when the visible hit is an inherited branch.
                    if let ownerChannel = sql.text(9) {
                        guard sql.int(10) == 0, allowed.contains(ownerChannel), Self.searchVisible(sql.blob(11)) else { continue }
                    }
                    for id in [sql.text(4) ?? record, sql.text(8)].compactMap({ $0 }) {
                        ids.insert(id)
                        excerpts[id] = (record, sql.text(2) ?? sql.text(7) ?? "")
                    }
                }
            }
            matching = matching.map { $0.intersection(ids) } ?? ids
        }
        var rows: [ConversationRow] = []
        for channel in channels {
            // Grow the prefix only if visibility or filtering removed candidates.
            var bound = limit
            while true {
                let summaries = try channelThreads(workspaceId: workspaceId, channelId: channel.id,
                                                  limit: bound, minimumMessages: 0, inboxOrder: true)
                let candidates = summaries.filter {
                    (matching?.contains($0.id) ?? true)
                        && (filter != .unread || states[$0.id] == true)
                }
                try checkVisibility(candidates.map(\.id))
                let eligible = candidates.filter { !hidden.contains($0.id) }
                let people = try participants(workspaceId, eligible.map(\.id))
                let page = eligible.compactMap { summary -> ConversationRow? in
                    let participants = people[summary.id] ?? []
                    if filter == .mine {
                        guard let viewer, participants.contains(viewer) || created.contains(summary.id) else { return nil }
                    }
                    let hit = excerpts[summary.id]
                    return ConversationRow(summary: summary, participants: participants, unread: states[summary.id] ?? false,
                                           hitMessageId: hit?.0, excerpt: hit?.1 ?? summary.latestBody)
                }
                if page.count >= limit || summaries.count < bound {
                    rows.append(contentsOf: page.prefix(limit))
                    break
                }
                bound = bound > Int.max / 2 ? Int.max : bound * 2
            }
            guard filter != .unread else { continue }
            let posts = try db.prepare("SELECT id, body, sender_npub, created_at, raw FROM messages WHERE workspace_id = ? AND channel_id = ? AND thread_id IS NULL AND deleted = 0 ORDER BY created_at DESC, id DESC")
            try posts.bind([.text(workspaceId), .text(channel.id)])
            var remaining = limit
            while remaining > 0, try posts.step() {
                guard let id = posts.text(0), Self.searchVisible(posts.blob(4)) else { continue }
                if let matching, !matching.contains(id) { continue }
                let sender = posts.text(2), body = posts.text(1) ?? ""
                if filter == .mine && (viewer == nil || sender != viewer) { continue }
                remaining -= 1
                let summary = ThreadSummary(id: id, channelId: channel.id, title: nil, rootBody: body, rootSender: sender,
                                            latestBody: body, latestSender: sender, replyCount: 0, lastActivityAt: posts.text(3)!)
                rows.append(ConversationRow(summary: summary, participants: sender.map { [$0] } ?? [], unread: false,
                                            hitMessageId: excerpts[id]?.0, excerpt: excerpts[id]?.1 ?? body, standalone: true))
            }
        }
        return Array(rows.sorted { ($0.summary.lastActivityAt, $0.id) > ($1.summary.lastActivityAt, $1.id) }.prefix(limit))
    }
}
