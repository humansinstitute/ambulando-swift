import Foundation

/// Native inbox consumer. Producer rows contain references only; presentation is hydrated with this recipient's signer.
struct CoreNotifications: Sendable {
    let services: CoreNativeServices
    var app: CoreApplicationClient { services.app }
    var operations: CoreNativeOperations { .init(app: app, store: services.store) }
    static let categories = ["mention", "task_assignment", "comment_tag"]
    func recipient() async throws -> String { try await app.actor(app.authority()) }
    func head(_ actor: String) async throws -> CoreApplicationRow {
        let rows = try await app.queryRows(table: "notification_heads", column: "owner_actor_id", equals: .string(actor))
        guard rows.count == 1, let head = rows.first, !head.deleted else { throw FreshCoreError("recipient_inbox_not_started", status: 501) }
        return head
    }
    /// Explicit user action only. Initialization grants no producer permission and imports no earlier activity.
    func initialize() async throws {
        let actor = try await recipient()
        if !(try await app.queryRows(table: "notification_heads", column: "owner_actor_id", equals: .string(actor))).isEmpty { return }
        let id = CoreCanonicalIds.notificationName("ambulando:fresh-notification:head:\(app.boundary.workspaceId):\(actor)")
        let row = try operations.insert("notification_heads", id: id, data: ["owner_actor_id": .string(actor), "head_seq": .string("0"), "rules_revision": .string("1"), "inbox_started_at": .string(ISO8601DateFormatter().string(from: Date()))])
        _ = try await operations.mutations.transact(intentId: "start-inbox:" + id, input: .object(["id": .string(id), "owner": .string(actor)])) { [row] }
    }
    func sequence(_ row: CoreApplicationRow, _ column: String) throws -> Int64 {
        guard let value = row.row[column]?.text.flatMap(Int64.init), value >= 0 else { throw FreshCoreError("invalid_notification_sequence") }; return value
    }
    func stable(_ original: CoreApplicationRow, actor: String, graph: CoreJSON) async throws {
        let latest = try await head(actor), current = try await app.graph()
        guard latest.row["row_version"] == original.row["row_version"], current["access_revision"] == graph["access_revision"] else { throw FreshCoreError("reset_required", status: 410) }
    }
    func query(_ table: String, actor: String, after: String?, limit: Int, changesAfter: Int64? = nil) async throws -> CoreJSON {
        var predicates: [CoreJSON] = [.object(["column": .string("owner_actor_id"), "op": .string("eq"), "value": .string(actor)])]
        if let changesAfter { predicates.append(.object(["column": .string("change_seq"), "op": .string("gt"), "value": .string(String(changesAfter))])) }
        let page = try await app.send("POST", "/tables/\(table)/query", .object(["where": .array(predicates), "order": .array([.object(["column": .string("change_seq"), "direction": .string(changesAfter == nil ? "desc" : "asc")])]), "limit": .integer(Int64(limit)), "after": after.map(CoreJSON.string) ?? .null]))
        guard let rows = page["rows"]?.values, rows.count <= limit, let more = page["has_more"]?.flag, !more || page["after"]?.text != nil else { throw FreshCoreError("malformed_notification_page") }
        for row in rows { try app.schema.validate(row: row, table: table, workspace: app.boundary.workspaceId, actor: actor); guard row["owner_actor_id"]?.text == actor else { throw FreshCoreError("notification_recipient_mismatch") } }
        return page
    }
    func presentation(_ entry: CoreApplicationRow, actor: String) async throws -> CoreJSON {
        let row = entry.row
        guard row["owner_actor_id"]?.text == actor, row["source_app_id"]?.text == "ambulando", Self.categories.contains(row["category"]?.text ?? "") else { throw FreshCoreError("notification_recipient_mismatch") }
        var value: [String: CoreJSON] = ["schema": .string(NotificationItem.schema), "version": .integer(1), "id": .string(entry.id), "workspace_id": .string(app.boundary.workspaceId), "recipient_actor_id": .string(actor),
            "row_version": .integer(try sequence(entry, "row_version")), "change_seq": .integer(try sequence(entry, "change_seq")), "category": row["category"]!, "status": row["status"]!, "occurred_at": row["occurred_at"]!, "updated_at": row["updated_at"] ?? row["occurred_at"]!,
            "source": .object(["app_id": .string("ambulando"), "label": .string("Ambulando")]), "origin": .string("live"), "access": .string("unavailable"), "state": .object(["read": row["read"] ?? .bool(false), "dismissed": row["dismissed"] ?? .bool(false), "archived": row["archived"] ?? .bool(false), "read_reason": row["read_reason"] ?? .null])]
        if ["withdrawn", "expired", "revoked"].contains(row["status"]?.text ?? "") { return .object(value) }
        do {
            guard let table = row["source_table"]?.text, ["messages", "tasks", "task_comments", "doc_comments", "file_comments", "docs", "files"].contains(table), let id = row["source_id"]?.text else { throw FreshCoreError("notification_source_unsupported") }
            let source = try await app.read(table: table, key: id)
            guard !source.deleted, (table.hasSuffix("_comments") || source.row["created_by_actor_id"] == row["source_actor_id"]), try sequence(source, "row_version") >= sequence(entry, "source_row_version") else { return .object(value) }
            if table == "messages" {
                let directory = try await app.authority()
                guard let eventId = row["source_event_id"]?.text else { return .object(value) }
                _ = try await app.verifiedMessageEvent(source, eventId: eventId, authority: directory)
            }
            if table.hasSuffix("_comments") {
                let directory = try await app.authority()
                guard let eventId = row["source_event_id"]?.text else { return .object(value) }
                let event = try await app.verifiedCommentEvent(source, eventId: eventId, authority: directory)
                guard directory["members"]?.values?.contains(where: { $0["actor_id"] == row["source_actor_id"] && $0["npub"]?.text == NostrKeys.npub(publicKeyHex: event.pubkey) }) == true else { return .object(value) }
            }
            let target = try CoreJSON.parse(Data((row["target_json"]?.text ?? "{}").utf8), limit: 4096)
            var nativeTarget = target.fields ?? [:]
            if nativeTarget["kind"]?.text == "chat" { nativeTarget["kind"] = .string("thread") }
            // A producer target cannot redirect a notification away from its independently read canonical source.
            if table == "messages" {
                nativeTarget = ["kind": .string("thread"), "channel_id": source.row["container_id"]!, "thread_id": source.row["thread_id"]!, "message_id": .string(id)]
            } else if table == "tasks" { nativeTarget = ["kind": .string("task"), "task_id": .string(id)] }
            else if table == "task_comments" { nativeTarget = ["kind": .string("task"), "task_id": source.row["task_id"]!] }
            else if table == "doc_comments" { nativeTarget = ["kind": .string("doc"), "doc_id": source.row["doc_id"]!] }
            else if table == "file_comments" { nativeTarget = ["kind": .string("file"), "file_id": source.row["file_id"]!] }
            else { nativeTarget = ["kind": .string(table == "docs" ? "doc" : "file"), table == "docs" ? "doc_id" : "file_id": .string(id)] }
            value["action"] = .object(["target": .object(nativeTarget)]); value["access"] = .string("ok")
            let title = source.row["title"]?.text ?? source.row["display_name"]?.text ?? NotificationCategories.label(row["category"]!.text!)
            let text = source.row["body"]?.text ?? source.row["description"]?.text ?? ""
            value["presentation"] = .object(["title": .string(title), "body": .string(String(text.prefix(400)))])
            value["reasons"] = try CoreJSON.parse(Data((row["reasons_json"]?.text ?? "[]").utf8), limit: 2048)
        } catch let error as FreshCoreError where error.status == 404 { /* Content-free denial; references grant no access. */ }
        return .object(value)
    }
    func allowed(_ row: CoreJSON, rules: [CoreApplicationRow]) -> Bool {
        let category = row["category"]?.text
        let candidates = rules.filter { $0.row["source_app_id"]?.text == "ambulando" && $0.row["category"]?.text == category && $0.row["channel"]?.text == "inbox" && $0.row["mode"]?.text != "default" }
        if let own = candidates.first(where: { $0.row["client_app_id"]?.text == "ambulando" }) { return own.row["mode"]?.text == "on" }
        if let shared = candidates.first(where: { $0.row["client_app_id"]?.text == "*" }) { return shared.row["mode"]?.text == "on" }
        return Self.categories.contains(category ?? "") // Approved app registry v1, inbox-on defaults.
    }
    func route(method: String, path: [String], query q: [String: String], input: CoreJSON) async throws -> CoreJSON {
        let actor = try await recipient()
        if method == "POST", path == ["initialize"] { try await initialize(); return .object(["started": .bool(true)]) }
        if method == "GET", path == ["categories"] {
            return .object(["sources": .array([.object(["app_id": .string("ambulando"), "label": .string("Ambulando"), "categories": .array(Self.categories.map { .object(["category": .string($0), "label": .string(NotificationCategories.label($0)), "mandatory": .bool(false), "default_inbox": .string("on")]) })])])])
        }
        let original = try await head(actor), graph = try await app.graph()
        let headSeq = try sequence(original, "head_seq"), rules = try sequence(original, "rules_revision")
        if method == "GET", path == ["rules"] {
            let rows = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor))
            try await stable(original, actor: actor, graph: graph)
            return .object(["rules": .array(rows.map { row in var fields = row.row.fields!; fields["row_version"] = .integer(Int64(row.row["row_version"]!.text!)!); return .object(fields) }), "rules_revision": .integer(rules)])
        }
        if method == "GET", path == ["items"] {
            let page = try await query("notification_items", actor: actor, after: q["cursor"], limit: min(200, max(1, Int(q["limit"] ?? "50") ?? 50)))
            let selectedRules = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor))
            var items: [CoreJSON] = []
            for row in page["rows"]!.values! where allowed(row, rules: selectedRules) {
                let item = try await presentation(.init(table: "notification_items", row: row, operation: "upsert"), actor: actor)
                let archived = item["state"]?["archived"]?.flag == true
                if q["view"] == "archive" ? archived : !archived && item["state"]?["dismissed"]?.flag != true { items.append(item) }
            }
            try await stable(original, actor: actor, graph: graph)
            return .object(["items": .array(items), "next_cursor": page["has_more"]?.flag == true ? page["after"]! : .null, "head_seq": .integer(headSeq), "rules_revision": .integer(rules), "inbox_started_at": original.row["inbox_started_at"]!])
        }
        if method == "GET", path == ["changes"], let after = q["after_seq"].flatMap(Int64.init), after >= 0 {
            guard q["rules_revision"].map({ Int64($0) == rules }) ?? true else { throw FreshCoreError("reset_required", status: 410) }
            let page = try await query("notification_changes", actor: actor, after: nil, limit: min(200, max(1, Int(q["limit"] ?? "200") ?? 200)), changesAfter: after)
            let selectedRules = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor))
            var changes: [CoreJSON] = [], through = after
            for row in page["rows"]!.values! {
                guard let id = row["item_id"]?.text, let seq = row["change_seq"]?.text.flatMap(Int64.init), seq > through else { throw FreshCoreError("invalid_notification_change") }
                through = seq
                if row["change_type"]?.text == "remove" { changes.append(.object(["id": .string(id), "change_seq": .integer(seq), "change_type": .string("remove"), "removal_reason": row["removal_reason"] ?? .null])); continue }
                do {
                    let item = try await app.read(table: "notification_items", key: id)
                    if allowed(item.row, rules: selectedRules) { changes.append(try await presentation(item, actor: actor)) }
                    else { changes.append(.object(["id": .string(id), "change_seq": .integer(seq), "change_type": .string("remove")])) }
                }
                catch let error as FreshCoreError where error.status == 404 { changes.append(.object(["id": .string(id), "change_seq": .integer(seq), "change_type": .string("remove")])) }
            }
            let more = page["has_more"]!.flag!
            if !more { through = headSeq }
            try await stable(original, actor: actor, graph: graph)
            return .object(["changes": .array(changes), "through_seq": .integer(through), "head_seq": .integer(headSeq), "has_more": .bool(more), "rules_revision": .integer(rules)])
        }
        if method == "GET", path.count == 2, path[0] == "items" {
            let item = try await app.read(table: "notification_items", key: path[1]), value = try await presentation(item, actor: actor)
            try await stable(original, actor: actor, graph: graph); return .object(["item": value])
        }
        if method == "GET", path == ["counts"] {
            let rows = try await app.queryRows(table: "notification_items", column: "owner_actor_id", equals: .string(actor))
            let selectedRules = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor))
            var categories: [String: CoreJSON] = [:], total: Int64 = 0
            for row in rows where row.row["read"]?.flag != true && row.row["dismissed"]?.flag != true && row.row["archived"]?.flag != true && ["active", "resolved"].contains(row.row["status"]?.text ?? "") {
                let value = try await presentation(row, actor: actor)
                if allowed(row.row, rules: selectedRules), value["access"]?.text == "ok" { total += 1; let category = value["category"]!.text!; categories[category] = .integer((categories[category]?.number ?? 0) + 1) }
            }
            try await stable(original, actor: actor, graph: graph)
            return .object(["unread_total": .integer(total), "by_category": .object(categories), "head_seq": .integer(headSeq), "rules_revision": .integer(rules), "inbox_started_at": original.row["inbox_started_at"]!])
        }
        return try await mutate(method: method, path: path, input: input, actor: actor)
    }
}
