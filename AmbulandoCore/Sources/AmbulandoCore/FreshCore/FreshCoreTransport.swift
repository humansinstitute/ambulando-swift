import Foundation

/// Native API compatibility inside Ambulando. No legacy request is sent to the backend.
/// Unknown native operations fail explicitly; there is no typed-network fallback.
public struct FreshCoreTransport: HTTPTransport {
    public let app: CoreApplicationClient
    public let operations: CoreNativeOperations
    let store: LocalStore
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; self.store = store; operations = CoreNativeOperations(app: app, store: store) }
    private var legacy: String { "/api/v4/flightdeck-pg/workspaces/" + app.boundary.workspaceId }
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await app.requireBoundary()
        guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              try TowerOrigin("\(parts.scheme ?? "")://\(parts.host ?? "")" + (parts.port.map { ":\($0)" } ?? "")).description == app.boundary.origin,
              request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub").map({ $0 == app.boundary.appNpub }) ?? true else { throw FreshCoreError("native_request_boundary_mismatch") }
        do {
            let path = url.path
            if request.httpMethod == "GET", path.hasPrefix(legacy + "/") {
                let p = path.dropFirst(legacy.count + 1).split(separator: "/").map(String.init)
                if p.count == 5, p[0] == "files", p[2] == "versions", p[4] == "object" {
                    _ = try await app.read(table: "files", key: p[1])
                    let version = try await app.read(table: "file_versions", key: p[3])
                    guard version.row["file_id"]?.text == p[1] else { throw FreshCoreError("file_version_binding_mismatch") }
                    let bytes = try await CoreFileService(app: app, store: store).versionBytes(versionId: p[3])
                    try await app.requireBoundary()
                    return (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": version.row["content_type"]?.text ?? "application/octet-stream", "Cache-Control": "no-store"])!)
                }
            }
            let value = try await route(request)
            try await app.requireBoundary()
            return (try value.canonicalData(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        } catch let error as FreshCoreError {
            try await app.requireBoundary()
            let code = error.code
            return (try CoreJSON.object(["code": .string(code)]).canonicalData(), HTTPURLResponse(url: url, statusCode: error.status ?? 501, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }
    private func project(_ entry: CoreApplicationRow, graph: CoreJSON? = nil, authority: CoreJSON? = nil, participants: [CoreApplicationRow]? = nil) async throws -> CoreJSON {
        if entry.table == "doc_comments", let doc = entry.row["doc_id"]?.text {
            return try await CoreDocComments(services: .init(app: app, store: store)).read(doc: doc, comment: entry.id)
        }
        let currentGraph: CoreJSON
        if let graph { currentGraph = graph } else { currentGraph = try await app.graph() }
        let currentAuthority: CoreJSON
        if let authority { currentAuthority = authority } else { currentAuthority = try await app.authority() }
        var actualParticipants = participants
        if entry.table == "channels", entry.row["kind"]?.text == "dm", actualParticipants == nil {
            actualParticipants = try await app.queryRows(table: "channel_participants", column: "container_id", equals: .string(entry.id))
        }
        return try CoreJSON.parse(CoreNativeProjection.row(entry, boundary: app.boundary, schema: app.schema, graph: currentGraph, authority: currentAuthority, participants: actualParticipants))
    }
    private func result(_ receipt: CoreJSON, table: String, id: String) async throws -> CoreJSON {
        guard let row = receipt["results"]?.values?.first(where: { $0["table"]?.text == table && ($0["key"]?.text == id || $0["row"]?["id"]?.text == id) })?["row"] else { throw FreshCoreError("missing_transaction_row") }
        return try await project(.init(table: table, row: row, operation: "upsert"))
    }
    private func query(table: String, column: String? = nil, value: String? = nil, limit: Int, after: String?) async throws -> CoreJSON {
        _ = try app.schema.table(table)
        let graph = try await app.graph(), authority = try await app.authority()
        let participants = table == "channels" ? try await app.queryRows(table: "channel_participants") : nil
        let scopeScan = table == "channels" && column == "scope_id"
        var predicates: [CoreJSON] = []
        if let column, let value, !scopeScan { predicates = [.object(["column": .string(column == "channel_id" ? "container_id" : column), "op": .string("eq"), "value": .string(value)])] }
        let response = try await app.send("POST", "/tables/\(table)/query", .object(["where": .array(predicates), "order": .array([.object(["column": .string("id"), "direction": .string("asc")])]), "limit": .integer(Int64(limit)), "after": after.map(CoreJSON.string) ?? .null]))
        guard let rows = response["rows"]?.values, rows.count <= limit, let more = response["has_more"]?.flag,
              !more || response["after"]?.text?.isEmpty == false else { throw FreshCoreError("malformed_app_query") }
        let finalGraph = try await app.graph()
        guard graph["access_revision"] == finalGraph["access_revision"] else { throw FreshCoreError("reset_required", status: 409) }
        var mapped: [CoreJSON] = []
        for row in rows {
            let projected = try await project(.init(table: table, row: row, operation: "upsert"), graph: graph, authority: authority, participants: participants)
            if !scopeScan || projected["scope_id"]?.text == value { mapped.append(projected) }
        }
        return .object([["task_comments", "doc_comments"].contains(table) ? "comments" : table: .array(mapped), "next_cursor": response["after"] ?? .null, "has_more": .bool(more)])
    }
    private func route(_ request: URLRequest) async throws -> CoreJSON {
        let path = request.url!.path, method = request.httpMethod ?? "GET"
        let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard Set(queryItems.map(\.name)).count == queryItems.count else { throw FreshCoreError("native_duplicate_query") }
        let q = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
        let input = try request.httpBody.map { try CoreJSON.parse($0, limit: 1_000_000) } ?? .object([:])
        if method == "GET", path == "/api/v4/flightdeck-pg/workspaces" || path == legacy {
            let w = try await app.backend.workspace(app.boundary.workspaceId)
            let authority = try await app.authority()
            let role = authority["members"]?.values?.first { $0["npub"]?.text == app.boundary.signerNpub }?["role"] ?? .string("member")
            let record: CoreJSON = .object(["identity": .object(["workspace_id": .string(w.id), "app_npub": .string(app.boundary.appNpub), "workspace_owner_npub": .string(w.ownerNpub), "workspace_service_npub": .string(w.namespaceNpub), "tower_service_npub": .string(w.serviceNpub)]), "label": .string(w.name), "tower_base_url": .string(app.boundary.origin), "membership": .object(["role": role])])
            return path == legacy ? .object(["workspace": record]) : .object(["workspaces": .array([record]), "next_cursor": .null])
        }
        guard path.hasPrefix(legacy + "/") else { throw TowerError.unsafePath }
        let p = path.dropFirst(legacy.count + 1).split(separator: "/").map(String.init)
        if p == ["me", "preferences", WorkspaceSync.personalChiefKey], method == "PUT" || method == "GET" {
            let key = WorkspaceSync.personalChiefKey
            if method == "PUT" {
                guard let value = input["value"]?.text, let version = input["expected_row_version"]?.number,
                      let id = input["mutation_id"]?.text else { throw FreshCoreError("invalid_preference") }
                _ = try await CorePersonalService(app: app, store: store).preference(key: key, text: value, flag: nil,
                    integer: nil, mutationId: id, expectedVersion: String(version))
            }
            let rows = try await app.queryRows(table: "private_preferences", column: "preference_key", equals: .string(key))
            guard rows.count <= 1 else { throw FreshCoreError("ambiguous_personal_key") }
            guard let row = rows.first?.row else { return .object(["preference": .null]) }
            return .object(["preference": .object(["workspace_id": .string(app.boundary.workspaceId),
                "preference_key": .string(key), "value": row["value_text"] ?? .null, "row_version": row["row_version"] ?? .null])])
        }
        if method == "GET", p == ["workspace-agents"] {
            return .object(["workspace_agents": .array(try await CoreAgents(services: .init(app: app, store: store)).roster())])
        }
        if method == "GET", p == ["agent-activities"], let channel = q["channel_id"] {
            let values = try await CoreAgents(services: .init(app: app, store: store)).activities(channel: channel, thread: q["thread_id"], activityId: q["activity_id"], after: q["after_commentary_cursor"], historyLimit: min(200, max(0, Int(q["history_limit"] ?? "0") ?? 0)), limit: min(200, max(1, Int(q["limit"] ?? "20") ?? 20)))
            return .object(["agent_activities": .array(values), "server_time": .string(ISO8601DateFormatter().string(from: Date()))])
        }
        if p.first == "reactions" {
            if method == "GET", p.count == 1, q["target_type"] == "message", let target = q["target_id"] {
                let source = try await app.read(table: "messages", key: target)
                let rows = try await app.queryRows(table: "reactions", column: "target_id", equals: .string(target))
                var values: [CoreJSON] = []
                for row in rows where !row.deleted {
                    guard row.row["target_type"]?.text == "message", row.row["container_id"] == source.row["container_id"] else { throw FreshCoreError("reaction_source_mismatch") }
                    values.append(try await project(row))
                }
                return .object(["reactions": .array(values), "next_cursor": .null])
            }
            guard let context = CoreNativeWriteContext.intent, context.matches(app.boundary) else { throw FreshCoreError("fresh_durable_write_context_required") }
            let mutation = "reaction:" + context.id
            if method == "POST", p.count == 1, input["target_type"]?.text == "message", let target = input["target_id"]?.text,
               let emoji = input["emoji"]?.text, ReactionEmoji(rawValue: emoji) != nil {
                let receipt = try await operations.mutations.transact(intentId: mutation, input: input) {
                    let source = try await app.read(table: "messages", key: target), actor = try await app.actor(app.authority())
                    let existing = try await app.queryRows(table: "reactions", column: "target_id", equals: .string(target)).filter { !$0.deleted && $0.row["created_by_actor_id"]?.text == actor && $0.row["reaction"]?.text == emoji }
                    guard existing.count <= 1 else { throw FreshCoreError("ambiguous_reaction") }
                    if let current = existing.first { return [.object(["kind": .string("row_update"), "table": .string("reactions"), "key": .string(current.id), "expected_row_version": current.row["row_version"]!, "data": .object(["reaction": .string(emoji)])])] }
                    return [try operations.insert("reactions", id: stable("reaction", context.id), data: ["target_type": .string("message"), "target_id": .string(target), "reaction": .string(emoji)], container: source.row["container_id"]!.text!)]
                }
                guard let row = receipt["results"]?.values?.first(where: { $0["table"]?.text == "reactions" })?["row"] else { throw FreshCoreError("missing_transaction_row") }
                return .object(["reaction": try await project(.init(table: "reactions", row: row, operation: "upsert"))])
            }
            if method == "DELETE", p.count == 2 {
                _ = try await operations.mutations.transact(intentId: mutation, input: .object(["delete": .string(p[1])])) {
                    let row = try await app.read(table: "reactions", key: p[1]), actor = try await app.actor(app.authority())
                    guard row.row["created_by_actor_id"]?.text == actor, let source = row.row["target_id"]?.text else { throw FreshCoreError("reaction_owner_required", status: 403) }
                    let message = try await app.read(table: "messages", key: source)
                    guard message.row["container_id"] == row.row["container_id"] else { throw FreshCoreError("reaction_source_mismatch") }
                    return [.object(["kind": .string("row_delete"), "table": .string("reactions"), "key": .string(p[1]), "expected_row_version": row.row["row_version"]!])]
                }
                return .object(["deleted": .bool(true)])
            }
            throw FreshCoreError("fresh_reaction_operation_unsupported")
        }
        if p.first == "notifications" {
            return try await CoreNotifications(services: .init(app: app, store: store)).route(method: method, path: Array(p.dropFirst()), query: q, input: input)
        }
        if p.count >= 3, p[0] == "canvases", ["elements", "naplets"].contains(p[2]) {
            let service = CoreCanvasService(app: app, store: store)
            let mutation = UUID().uuidString.lowercased()
            if method == "POST", p.count == 3, let layout = input["layout"] {
                let id = UUID().uuidString.lowercased(), isInline = p[2] == "elements"
                guard let kind = isInline ? input["kind"]?.text : input["source"]?["type"]?.text else { throw FreshCoreError("invalid_canvas_element") }
                _ = try await service.addElement(canvasId: p[1], id: id, kind: kind, sourceType: isInline ? "inline" : kind,
                    sourceId: isInline ? nil : input["source"]?["id"]?.text, layout: layout, data: input["data"] ?? .object([:]), mutationId: mutation)
                return .object([isInline ? "element" : "naplet": .object(["id": .string(id)])])
            }
            if p.count == 4, let version = input["expected_row_version"]?.number, version > 0 {
                if method == "DELETE" {
                    _ = try await service.removeElement(canvasId: p[1], elementId: p[3], expectedVersion: String(version), mutationId: mutation)
                    return .object(["deleted": .bool(true)])
                }
                if method == "PATCH" {
                    let row = try await app.read(table: "canvas_elements", key: p[3])
                    let metadata = try row.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
                    let layout = input["layout"] ?? metadata["layout"] ?? row.row["geometry"] ?? .object([:])
                    _ = try await service.updateLayout(canvasId: p[1], elementId: p[3], expectedVersion: String(version), layout: layout, mutationId: mutation, data: input["data"])
                    return .object(["updated": .bool(true)])
                }
            }
        }
        if method == "GET", p.count == 3, p[0] == "files", p[2] == "versions" {
            let head = try await app.read(table: "files", key: p[1])
            let versions = try await app.queryRows(table: "file_versions", column: "file_id", equals: .string(p[1]))
            let directory = try await app.authority()["members"]?.values ?? []
            let projected = try versions.map { entry -> CoreJSON in
                let metadata = try entry.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
                return .object(["id": .string(entry.id), "workspace_id": .string(app.boundary.workspaceId),
                    "file_id": entry.row["file_id"] ?? .null, "storage_object_id": entry.row["storage_object_id"] ?? .null,
                    "content_type": entry.row["content_type"] ?? .null, "size_bytes": entry.row["size_bytes"] ?? .null,
                    "version_number": entry.row["saved_row_version"] ?? .null, "created_at": entry.row["created_at"] ?? .null,
                    "created_by_actor_npub": directory.first { $0["actor_id"] == entry.row["created_by_actor_id"] }?["npub"] ?? .null,
                    "summary": metadata["summary"] ?? .string(""), "sha256_hex": entry.row["sha256_hex"] ?? .null])
            }
            return .object(["file_id": .string(p[1]), "current_version_id": head.row["current_version_id"] ?? .null, "versions": .array(projected)])
        }
        if method == "PUT", p.count == 4, p[0] == "me", p[1] == "pins",
           let pinned = input["pinned"]?.flag, let expected = input["expected_row_version"]?.number, expected >= 0, let mutation = input["mutation_id"]?.text {
            let service = CorePersonalService(app: app, store: store)
            _ = try await service.pin(type: p[2], id: p[3], pinned: pinned, mutationId: mutation, expectedVersion: String(expected))
            let native = TowerAPI(client: TowerClient(origin: try TowerOrigin(app.boundary.origin), transport: self, signer: app.backend.signer))
            let pins = try await native.personalPins(workspaceId: app.boundary.workspaceId, appNpub: app.boundary.appNpub).pins
            guard let pin = pins.first(where: { $0.resourceId == p[3] && $0.resourceType.rawValue == p[2] }) else { throw FreshCoreError("pin_confirmation_unavailable") }
            return .object(["pin": try CoreJSON.parse(pin.raw)])
        }
        if method == "PUT", p.count == 3, p[0] == "resource-view-states", let observed = input["viewed_activity_version"]?.number {
            guard let context = CoreNativeWriteContext.intent, context.matches(app.boundary) else { throw FreshCoreError("fresh_durable_write_context_required") }
            _ = try await CorePersonalService(app: app, store: store).view(type: p[1], id: p[2], observedVersion: String(observed), mutationId: context.id)
            let table = ["thread": "threads", "task": "tasks", "document": "docs", "file": "files"][p[1]]!
            let target = try await app.read(table: table, key: p[2]), mapped = try await project(target)
            let saved = try await app.queryRows(table: "resource_view_states", column: "resource_id", equals: .string(p[2]))
            guard let row = saved.first(where: { $0.row["resource_type"]?.text == p[1] }) else { throw FreshCoreError("view_confirmation_unavailable") }
            var fields = row.row.fields!; fields["scope_id"] = mapped["scope_id"] ?? .null; fields["channel_id"] = mapped["channel_id"] ?? .null
            fields["activity_version"] = target.row["activity_version"]!
            return .object(["state": .object(fields)])
        }
        if method == "GET", p == ["canvases"] {
            let rows = try await app.queryRows(table: "canvases")
            var projected: [CoreJSON] = []
            for row in rows { var fields = try await project(row).fields!; fields["visibility"] = .object(["mode": row.row["visibility_mode"] ?? .string("selected")]); projected.append(.object(fields)) }
            return .object(["workspace_id": .string(app.boundary.workspaceId), "complete": .bool(true), "canvases": .array(projected)])
        }
        if method == "GET", p.count == 3, p[0] == "canvases", p[2] == "snapshot" {
            let service = CoreCanvasService(app: app, store: store)
            let snapshot = try await service.snapshot(canvasId: p[1])
            var fields = try CoreJSON.parse(snapshot.bytes).fields!
            let row = try await app.read(table: "canvases", key: p[1])
            var canvas = try await project(row).fields!; canvas["visibility"] = .object(["mode": row.row["visibility_mode"] ?? .string("selected")])
            fields["canvas"] = .object(canvas); fields["workspace_id"] = .string(app.boundary.workspaceId); fields["complete"] = .bool(true)
            return .object(fields)
        }
        if method == "GET", p.count == 4, p[0] == "scopes", p[2] == "context", p[3] == "components" {
            let components = try await CoreContextService(app: app).components(scopeId: p[1])
            return .object(["components": .array(try components.map { try CoreJSON.parse($0.raw) }), "next_cursor": .null])
        }
        if method == "GET", p.count == 6, p[0] == "scopes", p[2] == "context", p[3] == "components", p[5] == "references" {
            let references = try await CoreContextService(app: app).references(scopeId: p[1], componentId: p[4])
            return .object(["references": .array(try references.map { try CoreJSON.parse($0.raw) }), "next_cursor": .null])
        }
        if method == "GET", p.count == 3, p[0] == "tasks", p[2] == "relationships" {
            let root = try await app.read(table: "tasks", key: p[1]), rows = try await app.queryRows(table: "tasks")
            let graph = try await app.graph(), directory = try await app.authority()
            var related: [CoreJSON] = []
            for row in rows where row.id != p[1] {
                let metadata = try row.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
                if metadata["parent_task_id"]?.text == p[1] || metadata["predecessor_task_ids"]?.values?.contains(.string(p[1])) == true {
                    related.append(try await project(row, graph: graph, authority: directory))
                }
            }
            return .object(["workspace_id": .string(app.boundary.workspaceId), "task": try await project(root, graph: graph, authority: directory), "tasks": .array(related), "unavailable": .bool(false), "has_more": .bool(false), "next_cursor": .null])
        }
        if method == "POST", p == ["canvases"] {
            guard let title = input["title"]?.text, let mode = input["visibility"]?["mode"]?.text, ["workspace", "selected"].contains(mode) else { throw FreshCoreError("invalid_canvas_request") }
            let id = input["id"]?.text ?? UUID().uuidString.lowercased(), mutation = input["client_request_id"]?.text ?? UUID().uuidString.lowercased()
            var readers: [(type: String, id: String)] = []
            for (key, type) in [("actor_ids", "actor"), ("group_ids", "group")] {
                for reader in input["visibility"]?[key]?.values ?? [] { guard let id = reader.text else { throw FreshCoreError("invalid_canvas_reader") }; readers.append((type, id)) }
            }
            let receipt = try await CoreCanvasService(app: app, store: store).create(id: id, title: title, workspaceVisible: mode == "workspace", selectedReaders: readers, mutationId: mutation)
            return .object(["canvas": try await result(receipt, table: "canvases", id: id)])
        }
        if method == "PATCH", p.count == 2, p[0] == "canvases", let title = input["title"]?.text, let expected = input["expected_row_version"]?.number {
            let receipt = try await CoreCanvasService(app: app, store: store).rename(canvasId: p[1], title: title, expectedVersion: String(expected), mutationId: UUID().uuidString.lowercased())
            return .object(["canvas": try await result(receipt, table: "canvases", id: p[1])])
        }
        if method == "GET", p == ["members"] {
            let members = try await app.authority()["members"]?.values ?? []
            return .object(["members": .array(members.map { .object(["actor": .object(["actor_id": $0["actor_id"] ?? .null, "npub": $0["npub"] ?? .null, "kind": $0["kind"] ?? .null]), "role": $0["role"] ?? .null]) }), "next_cursor": .null])
        }
        if method == "GET", p == ["me"] {
            let authority = try await app.authority()
            guard let me = authority["members"]?.values?.first(where: { $0["npub"]?.text == app.boundary.signerNpub }) else { throw FreshCoreError("unavailable", status: 404) }
            return .object(["actor": .object(["actor_id": me["actor_id"]!, "npub": .string(app.boundary.signerNpub)]), "membership": .object(["role": me["role"] ?? .string("member")]), "permissions": .array(me["role"]?.text == "owner" ? ["scope.create", "channel.create", "scope.manage", "channel.manage", "workspace.manage"].map(CoreJSON.string) : ["scope.create", "channel.create"].map(CoreJSON.string))])
        }
        if method == "GET" {
            if p.count == 3, ["docs", "files"].contains(p[0]), p[2] == (p[0] == "docs" ? "body" : "object") {
                let row = try await app.read(table: p[0], key: p[1])
                guard row.row["content_state"]?.text == "ready", let object = row.row["storage_object_id"]?.text, let hash = row.row["sha256_hex"]?.text,
                      let size = row.row["size_bytes"]?.text.flatMap(Int.init) else { throw FreshCoreError("document_content_unavailable") }
                let bytes = try await app.object(table: p[0], key: p[1], objectId: object, sha256: hash, size: size)
                let body: CoreJSON = .object(["encoding": .string("base64"), "base64_data": .string(bytes.base64EncodedString()), "object_id": .string(object), "sha256_hex": .string(hash), "content_type": row.row["content_type"] ?? .null, "file_name": row.row["display_name"] ?? .string("document")])
                return .object([p[0] == "docs" ? "doc" : "file": try await project(row), p[0] == "docs" ? "body" : "object": body])
            }
            if p.count == 2, ["scopes", "channels", "threads", "messages", "tasks", "docs", "files"].contains(p[0]) {
                let row = try await app.read(table: p[0], key: p[1]); return .object([String(p[0].dropLast()): try await project(row)])
            }
            guard q.keys.allSatisfy({ ["limit", "cursor", "thread_id", "include_archived"].contains($0) }) else { throw FreshCoreError("fresh_query_unsupported") }
            let limit = min(200, max(1, Int(q["limit"] ?? "200") ?? 200))
            if p == ["scopes"] { return try await query(table: "scopes", limit: limit, after: q["cursor"]) }
            if p.count == 3, p[0] == "scopes", p[2] == "channels" { return try await query(table: "channels", column: "scope_id", value: CoreValidation.uuid(p[1]), limit: limit, after: q["cursor"]) }
            if p.count == 3, p[0] == "channels", ["messages", "threads", "tasks", "docs", "files"].contains(p[2]) {
                let response = try await query(table: p[2], column: q["thread_id"] == nil ? "channel_id" : "thread_id", value: q["thread_id"] ?? p[1], limit: limit, after: q["cursor"])
                guard response[p[2]]?.values?.allSatisfy({ $0["channel_id"]?.text == p[1] }) == true else { throw FreshCoreError("native_channel_binding_mismatch") }
                return response
            }
            if p.count == 3, ["tasks", "docs"].contains(p[0]), p[2] == "comments" { return try await query(table: p[0] == "tasks" ? "task_comments" : "doc_comments", column: p[0] == "tasks" ? "task_id" : "doc_id", value: p[1], limit: limit, after: q["cursor"]) }
        }
        if method == "POST", p.count == 3, p[0] == "channels", p[2] == "messages" {
            guard input["metadata"] == nil || input["metadata"]?.fields?.keys.allSatisfy({ ["attachments", "ambulando_artefact_context"].contains($0) }) == true else { throw FreshCoreError("fresh_message_routing_unsupported") }
            guard let requestId = input["client_request_id"]?.text, let body = input["body"]?.text,
                  let original = input["message_signature"]?["nostr_event"] else { throw FreshCoreError("durable_message_required") }
            let event = try JSONDecoder().decode(NostrEvent.self, from: original.canonicalData())
            guard event.kind == 33358, SignatureVerifier.verify(event), event.content == body, NostrKeys.npub(publicKeyHex: event.pubkey) == app.boundary.signerNpub,
                  event.tags.filter({ $0.first == "workspace_id" }) == [["workspace_id", app.boundary.workspaceId]],
                  event.tags.filter({ $0.first == "channel_id" }) == [["channel_id", p[1]]] else { throw FreshCoreError("durable_message_binding_mismatch") }
            guard input["message_signature"]?["signer_npub"]?.text == app.boundary.signerNpub,
                  input["message_signature"]?["body_sha256"]?.text == SHA256Hex.of(body), input["message_signature"]?["version"]?.number == 1,
                  event.tags.filter({ $0.first == "protocol" }) == [["protocol", MessageInstructionSignature.protocolName]],
                  event.tags.filter({ $0.first == "body_sha256" }) == [["body_sha256", SHA256Hex.of(body)]],
                  !event.tags.contains(where: { ["message_id", "revision"].contains($0.first ?? "") }) else { throw FreshCoreError("durable_message_binding_mismatch") }
            let mentions = try CoreMessageMentions.validate(body: body, encoded: input["mentions"] ?? .array([]))
            let id = stable("message", requestId), thread = input["thread_id"]?.text ?? stable("thread", requestId)
            guard input["thread_id"]?.text.map({ event.tags.filter { $0.first == "thread_id" } == [["thread_id", $0]] }) ?? !event.tags.contains(where: { $0.first == "thread_id" }) else { throw FreshCoreError("durable_thread_binding_mismatch") }
            let receipt = try await operations.sendMessage(id: id, threadId: thread, channelId: p[1], body: body, mutationId: stable("send", requestId), root: input["thread_id"]?.text == nil, createdAt: event.created_at, mentions: mentions, metadata: input["metadata"] ?? .object([:]))
            return .object(["message": try await result(receipt, table: "messages", id: id), "thread": input["thread_id"]?.text == nil ? try await result(receipt, table: "threads", id: thread) : .null, "replayed": receipt["replayed"] ?? .bool(false)])
        }
        if method == "POST", p.count == 3, p[0] == "scopes", p[2] == "channels", input["kind"]?.text == "dm" {
            guard let participants = input["participant_npubs"]?.values?.compactMap(\.text), participants.count == input["participant_npubs"]?.values?.count else { throw FreshCoreError("invalid_dm_participants") }
            let row = try await CoreMessagingService(app: app, store: store).directMessage(displayScopeId: p[1], participants: participants, name: input["name"]?.text ?? "Direct message", description: input["description"]?.text)
            return .object(["channel": try await project(row)])
        }
        if method == "POST", p == ["scopes"] || (p.count == 3 && p[0] == "scopes" && p[2] == "channels") {
            let isScope = p == ["scopes"], table = isScope ? "scopes" : "channels"
            guard let name = input["name"]?.text, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  input["kind"]?.text == (isScope ? "project" : "channel") || input["kind"] == nil else { throw FreshCoreError("invalid_container") }
            var grants: [CoreJSON] = []
            for grant in input["grants"]?.values ?? [] {
                guard let type = grant["principal_type"]?.text, ["actor", "group"].contains(type), let id = grant["principal_id"]?.text,
                      let level = grant["access_level"]?.text, ["read", "contribute", "manage"].contains(level) else { throw FreshCoreError("invalid_container_grants") }
                grants.append(.object(["principal_type": .string(type), "principal_id": .string(try CoreValidation.uuid(id)), "read": .bool(true), "write": .bool(level != "read"), "manage": .bool(level == "manage")]))
            }
            let id = UUID().uuidString.lowercased()
            var data: [String: CoreJSON] = ["name": .string(name), "kind": .string(isScope ? "project" : "channel")]
            if let description = input["description"] { data["description"] = description }
            if let metadata = input["metadata"] { data["metadata_json"] = .string(String(decoding: try metadata.canonicalData(), as: UTF8.self)) }
            let receipt = try await operations.createContainer(table: table, id: id, data: data, mutationId: id, parent: isScope ? nil : p[1], grants: grants)
            return .object([isScope ? "scope" : "channel": try await result(receipt, table: table, id: id)])
        }
        if method == "PATCH", p.count == 2, ["scopes", "channels"].contains(p[0]) {
            let current = try await app.read(table: p[0], key: p[1]), graph = try await app.graph()
            guard graph["resources"]?.values?.first(where: { $0["id"]?.text == p[1] })?["effective_permissions"]?["manage"]?.flag == true else { throw FreshCoreError("container_manage_required", status: 403) }
            guard let fields = input.fields, fields.keys.allSatisfy({ ["name", "description", "metadata"].contains($0) }) else { throw FreshCoreError("fresh_container_patch_unsupported") }
            var data = fields.filter { $0.key != "metadata" }
            if let metadata = fields["metadata"] { data["metadata_json"] = .string(String(decoding: try metadata.canonicalData(), as: UTF8.self)) }
            let receipt = try await operations.patch(table: p[0], id: p[1], data: data, expectedVersion: current.row["row_version"]!.text!, mutationId: UUID().uuidString.lowercased())
            return .object([String(p[0].dropLast()): try await result(receipt, table: p[0], id: p[1])])
        }
        if method == "POST", p.count == 3, p[0] == "channels", p[2] == "tasks" {
            guard let requestId = input["client_request_id"]?.text, input["mentions"]?.values?.isEmpty ?? true else { throw FreshCoreError("fresh_task_routing_unsupported") }
            let id = stable("task", requestId), mutation = stable("task-create", requestId)
            var fields = try await taskFields(input)
            fields["activity_version"] = .string("1")
            let row = try operations.insert("tasks", id: id, data: fields, container: CoreValidation.uuid(p[1]))
            let receipt = try await operations.mutations.transact(intentId: mutation, input: row) { [row] }
            return .object(["task": try await result(receipt, table: "tasks", id: id)])
        }
        if (method == "PATCH" && p.count == 2 || method == "POST" && p.count == 3 && p[2] == "state" || method == "DELETE" && p.count == 2), p[0] == "tasks" {
            guard let context = CoreNativeWriteContext.intent, context.matches(app.boundary) else { throw FreshCoreError("fresh_durable_write_context_required") }
            let mutation = stable("task-change", context.id)
            try await operations.mutations.claimIntent(intentId: mutation, logicalInput: .object(["path": .string(path), "method": .string(method), "input": input]))
            if let receipt = try await operations.mutations.replay(intentId: mutation) { return .object(["task": try await result(receipt, table: "tasks", id: p[1])]) }
            let current = try await app.read(table: "tasks", key: p[1])
            let version = input["row_version"]?.text ?? input["row_version"]?.number.map(String.init) ?? current.row["row_version"]!.text!
            let receipt: CoreJSON
            if method == "DELETE" {
                let row: CoreJSON = .object(["kind": .string("row_delete"), "table": .string("tasks"), "key": .string(p[1]), "expected_row_version": .string(version)])
                receipt = try await operations.mutations.transact(intentId: mutation, input: row) { [row] }
            } else { receipt = try await operations.patch(table: "tasks", id: p[1], data: try await taskFields(input), expectedVersion: version, mutationId: mutation) }
            return .object(["task": try await result(receipt, table: "tasks", id: p[1])])
        }
        if method == "POST", p.count == 3, ["tasks", "docs"].contains(p[0]), p[2] == "comments" {
            guard let id = input["metadata"]?["client_record_id"]?.text, let body = input["body"]?.text else { throw FreshCoreError("durable_comment_required") }
            let table = p[0] == "tasks" ? "task_comments" : "doc_comments"
            let declared = input["mentions"] ?? input["metadata"]?["mentions"] ?? .array([])
            if let encoded = input["metadata"]?["mentions"], encoded != declared { throw FreshCoreError("comment_mention_binding_mismatch") }
            let mentions = try CoreMessageMentions.validate(body: body, encoded: declared)
            let logical: CoreJSON = .object(["table": .string(table), "parent": .string(p[1]), "input": input])
            let receipt = try await operations.mutations.transact(intentId: stable("comment", id), input: logical) {
                let parent = try await app.read(table: p[0], key: p[1])
                guard !parent.deleted, let channel = parent.row["container_id"]?.text else { throw FreshCoreError("comment_parent_resource_missing") }
                let metadata = try await CoreAuthoredComment.metadata(app: app, table: table, id: id, parent: p[1], channel: channel, version: "1", body: body, original: input["metadata"] ?? .object([:]), mentions: mentions)
                var fields: [String: CoreJSON] = [p[0] == "tasks" ? "task_id" : "doc_id": .string(p[1]), "body": .string(body), "client_record_id": .string(id), "status": .string("open"), "metadata_json": .string(String(decoding: try metadata.canonicalData(), as: UTF8.self))]
                if let reply = input["parent_comment_id"] {
                    guard let key = reply.text else { throw FreshCoreError("invalid_comment_parent") }
                    let row = try await app.read(table: table, key: key)
                    guard row.row[p[0] == "tasks" ? "task_id" : "doc_id"]?.text == p[1] else { throw FreshCoreError("comment_parent_binding_mismatch") }
                    fields["parent_comment_id"] = reply
                }
                return [try operations.insert(table, id: id, data: fields, container: channel)]
            }
            return .object(["comment": try await result(receipt, table: table, id: id)])
        }
        throw FreshCoreError("fresh_operation_unsupported")
    }
    private func taskFields(_ input: CoreJSON) async throws -> [String: CoreJSON] {
        guard let fields = input.fields, let columns = try app.schema.table("tasks")["columns"]?.fields,
              fields.keys.allSatisfy({ columns[$0] != nil || ["assigned_to_npub", "row_version", "metadata", "mentions"].contains($0) }) else { throw FreshCoreError("fresh_task_fields_unsupported") }
        var values = fields.filter { columns[$0.key] != nil && $0.key != "id" }
        if let metadata = fields["metadata"] { values["metadata_json"] = .string(String(decoding: try metadata.canonicalData(), as: UTF8.self)) }
        if fields["assigned_to_npub"] != nil {
            if let npub = fields["assigned_to_npub"]?.text {
                let members = try await app.authority()["members"]?.values ?? []
                guard let actor = members.first(where: { $0["npub"]?.text == npub })?["actor_id"] else { throw FreshCoreError("assignee_not_current_member", status: 422) }
                values["assigned_to_actor_id"] = actor
            } else { values["assigned_to_actor_id"] = .null }
        }
        return values
    }
    private func stable(_ kind: String, _ key: String) -> String {
        let hash = SHA256Hex.of(Data((app.boundary.id + "|" + kind + "|" + key).utf8))
        let chars = Array(hash.prefix(32)); let hex = String(chars)
        return String(hex.prefix(8)) + "-" + String(hex.dropFirst(8).prefix(4)) + "-4" + String(hex.dropFirst(13).prefix(3)) + "-a" + String(hex.dropFirst(17).prefix(3)) + "-" + String(hex.dropFirst(20))
    }
}
