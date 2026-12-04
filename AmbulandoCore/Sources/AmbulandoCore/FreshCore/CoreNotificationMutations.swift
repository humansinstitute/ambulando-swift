import Foundation

extension CoreNotifications {
    func update(_ table: String, _ row: CoreApplicationRow, _ fields: [String: CoreJSON]) -> CoreJSON {
        .object(["kind": .string("row_update"), "table": .string(table), "key": .string(row.id), "expected_row_version": row.row["row_version"]!, "data": .object(fields)])
    }
    func mutate(method: String, path: [String], input: CoreJSON, actor: String) async throws -> CoreJSON {
        guard let mutation = input["mutation_id"]?.text else { throw FreshCoreError("fresh_notification_operation_unsupported") }
        if method == "PUT", path == ["rules"], let edits = input["rules"]?.values, !edits.isEmpty, edits.count <= 49 {
            _ = try await operations.mutations.transact(intentId: mutation, input: input) {
                let head = try await head(actor), revision = try sequence(head, "rules_revision")
                guard revision < Int64.max else { throw FreshCoreError("notification_sequence_exhausted") }
                let current = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor))
                var seen = Set<String>(), ops: [CoreJSON] = []
                for edit in edits {
                    guard edit["source_app_id"]?.text == "ambulando", let category = edit["category"]?.text, Self.categories.contains(category),
                          let client = edit["client_app_id"]?.text, ["*", "ambulando"].contains(client), let channel = edit["channel"]?.text, ["inbox", "alert"].contains(channel),
                          let mode = edit["mode"]?.text, ["on", "off", "default"].contains(mode), let expected = edit["expected_row_version"]?.number, expected >= 0 else { throw FreshCoreError("invalid_notification_rule", status: 422) }
                    let key = category + "|" + client + "|" + channel
                    guard seen.insert(key).inserted else { throw FreshCoreError("duplicate_notification_rule", status: 422) }
                    let matches = current.filter { $0.row["source_app_id"]?.text == "ambulando" && $0.row["category"]?.text == category && $0.row["client_app_id"]?.text == client && $0.row["channel"]?.text == channel }
                    guard matches.count <= 1, (matches.first?.row["row_version"]?.text ?? "0") == String(expected) else { throw FreshCoreError("rules_conflict", status: 409) }
                    if let row = matches.first { ops.append(update("notification_rules", row, ["mode": .string(mode)])) }
                    else { ops.append(try operations.insert("notification_rules", id: CoreApplicationMutations.transactionId("inbox-rule:" + actor + ":" + key, boundary: app.boundary), data: ["owner_actor_id": .string(actor), "source_app_id": .string("ambulando"), "category": .string(category), "client_app_id": .string(client), "channel": .string(channel), "mode": .string(mode)])) }
                }
                ops.append(update("notification_heads", head, ["rules_revision": .string(String(revision + 1))]))
                return ops
            }
            let rows = try await app.queryRows(table: "notification_rules", column: "owner_actor_id", equals: .string(actor)), current = try await head(actor)
            return .object(["rules": .array(rows.map { item in var fields = item.row.fields!; fields["row_version"] = .integer(Int64(item.row["row_version"]!.text!)!); return .object(fields) }), "rules_revision": .integer(try sequence(current, "rules_revision"))])
        }
        let single = method == "PATCH" && path.count == 2 && path[0] == "items"
        let bulk = method == "POST" && path == ["bulk"]
        guard single || bulk else { throw FreshCoreError("fresh_notification_operation_unsupported") }
        let receipt = try await operations.mutations.transact(intentId: mutation, input: input) {
            let original = try await head(actor), seq = try sequence(original, "head_seq")
            var rows: [CoreApplicationRow] = [], patch: [String: CoreJSON] = [:]
            if single {
                guard let expected = input["expected_row_version"]?.number, let observed = input["observed_change_seq"]?.number,
                      let fields = input["patch"]?.fields, !fields.isEmpty, fields.keys.allSatisfy({ ["read", "dismissed", "archived"].contains($0) }), fields.values.allSatisfy({ $0.flag != nil }) else { throw FreshCoreError("invalid_notification_patch", status: 422) }
                let row = try await app.read(table: "notification_items", key: path[1])
                guard row.row["owner_actor_id"]?.text == actor else { throw FreshCoreError("unavailable", status: 404) }
                guard row.row["row_version"]?.text == String(expected), row.row["change_seq"]?.text == String(observed) else { throw FreshCoreError("state_conflict", status: 409) }
                rows = [row]; patch = fields
            } else {
                guard let op = input["op"]?.text, ["mark_read", "dismiss", "archive"].contains(op), let selector = input["selector"] else { throw FreshCoreError("invalid_notification_bulk", status: 422) }
                let ids = selector["ids"]?.values?.compactMap(\.text), through = selector["up_to_seq"]?.number
                guard (ids != nil) != (through != nil), ids?.count ?? 0 <= 49, through.map({ $0 >= 0 && $0 <= seq }) ?? true else { throw FreshCoreError("notification_bulk_limit", status: 413) }
                rows = try await app.queryRows(table: "notification_items", column: "owner_actor_id", equals: .string(actor)).filter { row in
                    (ids.map { $0.contains(row.id) } ?? ((row.row["change_seq"]?.text.flatMap(Int64.init) ?? Int64.max) <= through!)) &&
                    (selector["category"]?.text.map { row.row["category"]?.text == $0 } ?? true) && row.row["archived"]?.flag != true && row.row["dismissed"]?.flag != true
                }
                guard rows.count <= 49 else { throw FreshCoreError("notification_bulk_limit", status: 413) }
                patch[op == "mark_read" ? "read" : op == "dismiss" ? "dismissed" : "archived"] = .bool(true)
            }
            guard seq <= Int64.max - Int64(rows.count) else { throw FreshCoreError("notification_sequence_exhausted") }
            var ops: [CoreJSON] = []
            for (index, row) in rows.enumerated() {
                let next = seq + Int64(index) + 1
                var fields = patch; fields["change_seq"] = .string(String(next))
                if patch["read"]?.flag == true || patch["dismissed"]?.flag == true || patch["archived"]?.flag == true { fields["read"] = .bool(true); fields["read_reason"] = .string("user") }
                ops.append(update("notification_items", row, fields))
                let change = CoreCanonicalIds.notificationName("ambulando:fresh-notification:change:\(app.boundary.workspaceId):\(actor):\(next)")
                guard let version = row.row["row_version"]?.text.flatMap(Int64.init), version < Int64.max else { throw FreshCoreError("invalid_notification_version") }
                ops.append(try operations.insert("notification_changes", id: change, data: ["owner_actor_id": .string(actor), "change_seq": .string(String(next)), "item_id": .string(row.id), "change_type": .string("upsert"), "item_row_version": .string(String(version + 1))]))
            }
            if !rows.isEmpty { ops.append(update("notification_heads", original, ["head_seq": .string(String(seq + Int64(rows.count)))])) }
            else { ops.append(update("notification_heads", original, ["rules_revision": original.row["rules_revision"]!])) }
            return ops
        }
        if single {
            let item = try await app.read(table: "notification_items", key: path[1])
            return .object(["item": try await presentation(item, actor: actor)])
        }
        return .object(["affected": .integer(Int64((receipt["results"]?.values ?? []).filter { $0["table"]?.text == "notification_items" }.count))])
    }
}
