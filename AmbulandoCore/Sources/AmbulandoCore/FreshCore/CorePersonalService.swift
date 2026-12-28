import Foundation

extension CoreApplicationClient {
    /// Bounded generic reads retain complete row shapes and verify actor-private rows against the current directory.
    public func queryRows(table: String, column: String? = nil, equals value: CoreJSON? = nil) async throws -> [CoreApplicationRow] {
        let declaration = try schema.table(table)
        if let column { guard column == "container_id" || declaration["columns"]?[column] != nil, value != nil else { throw FreshCoreError("invalid_app_filter") } }
        let directory = try await authority(), actor = try actor(directory), before = try await graph()
        var cursor: CoreJSON = .null, seen = Set<String>(), result: [CoreApplicationRow] = []
        let predicate: [CoreJSON] = column.map { [.object(["column": .string($0), "op": .string("eq"), "value": value!])] } ?? []
        for _ in 0..<500 {
            let page = try await send("POST", "/tables/\(table)/query", .object(["where": .array(predicate), "order": .array([.object(["column": .string("id"), "direction": .string("asc")])]), "limit": .integer(200), "after": cursor]))
            guard let rows = page["rows"]?.values, rows.count <= 200, let more = page["has_more"]?.flag else { throw FreshCoreError("malformed_app_query") }
            for row in rows {
                try schema.validate(row: row, table: table, workspace: boundary.workspaceId, actor: actor)
                result.append(.init(table: table, row: row, operation: "upsert"))
            }
            if !more {
                let after = try await graph()
                guard before["access_revision"] == after["access_revision"] else { throw FreshCoreError("reset_required", status: 409) }
                try await requireBoundary(); return result
            }
            guard let next = page["after"]?.text, seen.insert(next).inserted else { throw FreshCoreError("app_query_cursor_repeated") }; cursor = .string(next)
        }
        throw FreshCoreError("app_query_page_limit")
    }
}

/// Personal state never grants access to its referenced source and never simulates an agent/notification producer.
public struct CorePersonalService: Sendable {
    let app: CoreApplicationClient
    let operations: CoreNativeOperations
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; operations = CoreNativeOperations(app: app, store: store) }
    private func upsert(table: String, naturalColumn: String, value: CoreJSON, fields: [String: CoreJSON], mutationId: String, expectedVersion: String? = nil) async throws -> CoreJSON {
        guard try app.schema.table(table)["policy"]?["mode"]?.text == "owner_only" else { throw FreshCoreError("personal_policy_mismatch") }
        if let replayed = try await operations.mutations.replay(intentId: mutationId) { return replayed }
        let queried = try await app.queryRows(table: table, column: naturalColumn, equals: value)
        let matches = queried.filter { row in fields["resource_type"].map { row.row["resource_type"] == $0 } ?? true }
        guard matches.count <= 1 else { throw FreshCoreError("ambiguous_personal_key") }
        if let expectedVersion, expectedVersion != (matches.first?.row["row_version"]?.text ?? "0") { throw FreshCoreError("thread_pin_conflict", status: 409) }
        if let current = matches.first {
            var patch = fields; patch[naturalColumn] = nil
            return try await operations.patch(table: table, id: current.id, data: patch, expectedVersion: current.row["row_version"]!.text!, mutationId: mutationId)
        }
        let row = try operations.insert(table, id: UUID().uuidString.lowercased(), data: fields.merging([naturalColumn: value]) { a, _ in a })
        return try await operations.mutations.transact(intentId: mutationId, input: row) { [row] }
    }
    public func pin(type: String, id: String, pinned: Bool, mutationId: String, position: Int? = nil, expectedVersion: String? = nil) async throws -> CoreJSON {
        let source: String
        switch type { case "thread": source = "threads"; case "task": source = "tasks"; case "document": source = "docs"; case "file": source = "files"; case "channel": source = "channels"; default: throw FreshCoreError("unsupported_pin_source") }
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: .object(["operation": .string("pin"), "type": .string(type), "id": .string(id), "pinned": .bool(pinned), "position": position.map { .integer(Int64($0)) } ?? .null, "expected_version": expectedVersion.map(CoreJSON.string) ?? .null]))
        if let replayed = try await operations.mutations.replay(intentId: mutationId) { return replayed }
        if pinned { _ = try await app.read(table: source, key: id) }
        return try await upsert(table: "personal_pins", naturalColumn: "resource_id", value: .string(CoreValidation.uuid(id)),
            fields: ["resource_type": .string(type), "pinned": .bool(pinned), "order_position": position.map { .integer(Int64($0)) } ?? .null,
                     "pinned_at": pinned ? .string(ISO8601DateFormatter().string(from: Date())) : .null], mutationId: mutationId, expectedVersion: expectedVersion)
    }
    public func scopeOrder(scopeId: String, position: Int, collapsed: Bool, mutationId: String) async throws -> CoreJSON {
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: .object(["operation": .string("scope_order"), "id": .string(scopeId), "position": .integer(Int64(position)), "collapsed": .bool(collapsed)]))
        if let replayed = try await operations.mutations.replay(intentId: mutationId) { return replayed }
        _ = try await app.read(table: "scopes", key: scopeId)
        return try await upsert(table: "scope_orders", naturalColumn: "scope_id", value: .string(CoreValidation.uuid(scopeId)), fields: ["order_position": .integer(Int64(position)), "collapsed": .bool(collapsed)], mutationId: mutationId)
    }
    public func preference(key: String, text: String?, flag: Bool?, integer: Int?, mutationId: String, expectedVersion: String? = nil) async throws -> CoreJSON {
        guard !key.isEmpty, key.utf16.count <= 128 else { throw FreshCoreError("unsupported_private_preference") }
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: .object(["operation": .string("preference"), "key": .string(key), "text": text.map(CoreJSON.string) ?? .null, "flag": flag.map(CoreJSON.bool) ?? .null, "integer": integer.map { .integer(Int64($0)) } ?? .null]))
        return try await upsert(table: "private_preferences", naturalColumn: "preference_key", value: .string(key), fields: ["value_text": text.map(CoreJSON.string) ?? .null, "value_bool": flag.map(CoreJSON.bool) ?? .null, "value_int": integer.map { .integer(Int64($0)) } ?? .null], mutationId: mutationId, expectedVersion: expectedVersion)
    }
    public func view(type: String, id: String, observedVersion: String, mutationId: String) async throws -> CoreJSON {
        let table: String
        switch type { case "thread": table = "threads"; case "task": table = "tasks"; case "document": table = "docs"; case "file": table = "files"; default: throw FreshCoreError("unsupported_view_source") }
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: .object(["operation": .string("view"), "type": .string(type), "id": .string(id), "observed": .string(observedVersion)]))
        if let replayed = try await operations.mutations.replay(intentId: mutationId) { return replayed }
        let source = try await app.read(table: table, key: id)
        guard let requested = Int64(observedVersion), requested >= 0, String(requested) == observedVersion,
              let current = source.row["activity_version"]?.text.flatMap(Int64.init), requested <= current else { throw FreshCoreError("invalid_view_activity") }
        let existing = try await app.queryRows(table: "resource_view_states", column: "resource_id", equals: .string(id))
        guard existing.count <= 1 else { throw FreshCoreError("ambiguous_view_key") }
        let previous = existing.first?.row["viewed_activity_version"]?.text.flatMap(Int64.init) ?? 0
        return try await upsert(table: "resource_view_states", naturalColumn: "resource_id", value: .string(id), fields: ["resource_type": .string(type), "viewed_activity_version": .string(String(max(previous, requested)))], mutationId: mutationId)
    }
}
