import Foundation

/// Editable native canvas records use a private resource; visibility grants read only, independently of layout authority.
public struct CoreCanvasService: Sendable {
    let app: CoreApplicationClient
    let operations: CoreNativeOperations
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; operations = CoreNativeOperations(app: app, store: store) }
    private func manager(_ canvasId: String) async throws -> CoreApplicationRow {
        let row = try await app.read(table: "canvases", key: canvasId), graph = try await app.graph()
        guard let container = row.row["container_id"]?.text,
              graph["resources"]?.values?.first(where: { $0["id"]?.text == container })?["effective_permissions"]?["manage"]?.flag == true else { throw FreshCoreError("canvas_manage_required", status: 403) }
        return row
    }
    public func create(id: String, title: String, workspaceVisible: Bool, selectedReaders: [(type: String, id: String)] = [], mutationId: String) async throws -> CoreJSON {
        _ = try CoreValidation.uuid(id)
        var grants: [CoreJSON] = []
        if workspaceVisible { grants.append(.object(["principal_type": .string("workspace"), "principal_id": .string(app.boundary.workspaceId), "read": .bool(true), "write": .bool(false), "manage": .bool(false)])) }
        for reader in selectedReaders {
            guard ["actor", "group"].contains(reader.type) else { throw FreshCoreError("invalid_canvas_reader") }
            grants.append(try .object(["principal_type": .string(reader.type), "principal_id": .string(CoreValidation.uuid(reader.id)), "read": .bool(true), "write": .bool(false), "manage": .bool(false)]))
        }
        let resource: CoreJSON = .object(["kind": .string("resource_create"), "resource_id": .string(id), "parent_resource_id": .null, "inherit_permissions": .array([])])
        let row = try operations.insert("canvases", id: id, data: ["title": .string(title), "position": .integer(0), "visibility_mode": .string(workspaceVisible ? "workspace" : "selected"), "viewport": .object(["x": .integer(0), "y": .integer(0), "scale": .integer(1)])], container: id)
        let audience: CoreJSON = .object(["kind": .string("resource_grants"), "resource_id": .string(id), "expected_revision": .string("1"), "grants": .array(grants)])
        let ops = [resource, row] + (grants.isEmpty ? [] : [audience])
        return try await operations.mutations.transact(intentId: mutationId, input: .array(ops)) { ops }
    }
    public func rename(canvasId: String, title: String, expectedVersion: String, mutationId: String) async throws -> CoreJSON {
        _ = try await manager(canvasId)
        return try await operations.patch(table: "canvases", id: canvasId, data: ["title": .string(title)], expectedVersion: expectedVersion, mutationId: mutationId)
    }
    public func removeElement(canvasId: String, elementId: String, expectedVersion: String, mutationId: String) async throws -> CoreJSON {
        _ = try await manager(canvasId)
        let element = try await app.read(table: "canvas_elements", key: elementId)
        guard element.row["canvas_id"]?.text == canvasId else { throw FreshCoreError("canvas_element_binding_mismatch") }
        let row: CoreJSON = .object(["kind": .string("row_delete"), "table": .string("canvas_elements"), "key": .string(elementId), "expected_row_version": .string(expectedVersion)])
        return try await operations.mutations.transact(intentId: mutationId, input: row) { [row] }
    }
    public func addElement(canvasId: String, id: String, kind: String, sourceType: String, sourceId: String?, layout: CoreJSON, data: CoreJSON, mutationId: String) async throws -> CoreJSON {
        let canvas = try await manager(canvasId)
        if let sourceId { _ = try await source(sourceType, id: sourceId) }
        guard sourceId != canvasId, let container = canvas.row["container_id"]?.text, let geometry = layout.fields else { throw FreshCoreError("invalid_canvas_element") }
        let allowed: Set<String> = ["x", "y", "width", "height", "rotation", "scale"]
        let row = try operations.insert("canvas_elements", id: id, data: ["canvas_id": .string(canvasId), "kind": .string(kind), "source_type": .string(sourceType), "source_record_id": sourceId.map(CoreJSON.string) ?? .null,
            "geometry": .object(geometry.filter { allowed.contains($0.key) }), "sort_order": layout["z"] ?? .integer(0),
            "metadata_json": .string(String(decoding: CoreJSON.object(["layout": layout, "native_data": data]).canonicalData(), as: UTF8.self))], container: container)
        return try await operations.mutations.transact(intentId: mutationId, input: row) { [row] }
    }
    public func updateLayout(canvasId: String, elementId: String, expectedVersion: String, layout: CoreJSON, mutationId: String, data: CoreJSON? = nil) async throws -> CoreJSON {
        _ = try await manager(canvasId)
        let row = try await app.read(table: "canvas_elements", key: elementId)
        guard row.row["canvas_id"]?.text == canvasId, let fields = layout.fields else { throw FreshCoreError("canvas_element_binding_mismatch") }
        var metadata = try row.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) }.flatMap(\.fields) ?? [:]
        metadata["layout"] = layout
        if let data { guard data.fields != nil else { throw FreshCoreError("invalid_canvas_element") }; metadata["native_data"] = data }
        return try await operations.patch(table: "canvas_elements", id: elementId, data: ["geometry": .object(fields.filter { ["x", "y", "width", "height", "rotation", "scale"].contains($0.key) }), "sort_order": layout["z"] ?? .integer(0),
            "metadata_json": .string(String(decoding: CoreJSON.object(metadata).canonicalData(), as: UTF8.self))], expectedVersion: expectedVersion, mutationId: mutationId)
    }
    private func source(_ type: String, id: String) async throws -> CoreApplicationRow {
        let table: String
        switch type {
        case "document": table = "docs"
        case "html", "excalidraw": table = "files"
        case "task_list", "task_tree": table = "channels"
        case "chat_thread": table = "threads"
        case "canvas": table = "canvases"
        default: throw FreshCoreError("unsupported_canvas_source")
        }
        return try await app.read(table: table, key: id)
    }
    public func snapshot(canvasId: String) async throws -> CanvasSnapshotRecord {
        let canvas = try await app.read(table: "canvases", key: canvasId)
        let rows = try await app.queryRows(table: "canvas_elements", column: "canvas_id", equals: .string(canvasId))
        guard rows.count <= CanvasScene.maxElements else { throw FreshCoreError("canvas_element_limit") }
        var elements: [CoreJSON] = [], naplets: [CoreJSON] = []
        for row in rows {
            let metadata = try row.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
            let layout = metadata["layout"] ?? row.row["geometry"] ?? .object([:])
            let type = row.row["source_type"]?.text ?? "inline"
            if type == "inline" {
                elements.append(.object(["id": .string(row.id), "kind": row.row["kind"] ?? .string("rectangle"), "layout": layout,
                    "data": metadata["native_data"] ?? .object([:]), "row_version": row.row["row_version"]!]))
                continue
            }
            var frame: [String: CoreJSON] = ["id": .string(row.id), "layout": layout, "row_version": row.row["row_version"]!, "access": .string("denied")]
            if let sourceId = row.row["source_record_id"]?.text {
                do {
                    let target = try await source(type, id: sourceId)
                    frame["access"] = .string("ready"); frame["source"] = .object(["type": .string(type), "id": .string(sourceId), "version_id": row.row["source_version_id"] ?? target.row["current_version_id"] ?? .null])
                    frame["title"] = target.row["title"] ?? target.row["display_name"] ?? target.row["name"] ?? .string("Untitled")
                    if type == "excalidraw" {
                        let graph = try await app.graph(), container = target.row["container_id"]?.text
                        let resource = graph["resources"]?.values?.first { $0["id"]?.text == container }
                        frame["content"] = .object(["file_id": .string(sourceId), "current_version_id": target.row["current_version_id"] ?? .null,
                            "current_version_number": target.row["row_version"] ?? .null, "sha256": target.row["sha256_hex"] ?? .null,
                            "size_bytes": target.row["size_bytes"] ?? .null, "updated_at": target.row["updated_at"] ?? .null, "can_write": resource?["effective_permissions"]?["write"] ?? .bool(false)])
                    }
                    if type == "task_tree" {
                        let graph = try await app.graph(), container = target.row["container_id"]?.text
                        let resource = graph["resources"]?.values?.first { $0["id"]?.text == container }
                        frame["content"] = .object(["channel_id": .string(sourceId), "scope_id": resource?["parent_resource_id"] ?? .null, "can_create": resource?["effective_permissions"]?["write"] ?? .bool(false)])
                    }
                    // Bodies and task/message histories remain targeted native reads when the source is opened.
                } catch let error as FreshCoreError where error.status == 404 { /* An unavailable source contributes only its frame. */ }
            }
            naplets.append(.object(frame))
        }
        try await app.requireBoundary()
        return .init(workspaceId: app.boundary.workspaceId, canvasId: canvasId, canvasRowVersion: Int(canvas.row["row_version"]!.text!)!,
            bytes: try CoreJSON.object(["naplets": .array(naplets), "elements": .array(elements)]).canonicalData(), fetchedAt: ISO8601DateFormatter().string(from: Date()))
    }
}
