import Foundation

/// App-owned context links preserve canonical targets; a reference is never a source permission grant.
public struct CoreContextService: Sendable {
    let app: CoreApplicationClient
    public init(app: CoreApplicationClient) { self.app = app }
    public func components(scopeId: String) async throws -> [ContextComponentRecord] {
        _ = try await app.read(table: "scopes", key: scopeId)
        let rows = try await app.queryRows(table: "context_components", column: "container_id", equals: .string(scopeId))
        let graph = try await app.graph(), authority = try await app.authority()
        return try rows.map { row in
            try ContextComponentRecord(raw: CoreNativeProjection.row(row, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority))
        }
    }
    public func references(scopeId: String, componentId: String) async throws -> [ContextReferenceRecord] {
        let component = try await app.read(table: "context_components", key: componentId)
        guard component.row["container_id"]?.text == scopeId else { throw FreshCoreError("context_scope_mismatch") }
        let rows = try await app.queryRows(table: "context_references", column: "component_id", equals: .string(componentId))
        var result: [ContextReferenceRecord] = []
        for row in rows {
            guard row.row["container_id"]?.text == scopeId, var fields = row.row.fields else { throw FreshCoreError("context_reference_boundary_mismatch") }
            fields["scope_id"] = .string(scopeId)
            fields["resolution"] = .object(["status": .string("unavailable")])
            if row.row["target_type"]?.text == "artifact" {
                fields["target"] = .object(["origin": row.row["artifact_origin"] ?? .null, "project": row.row["artifact_project"] ?? .null, "artifact": row.row["artifact_name"] ?? .null, "page": row.row["artifact_page"] ?? .null, "version_policy": row.row["version_policy"] ?? .null])
                fields["resolution"] = .object(["status": .string("external")])
            } else if let type = row.row["target_type"]?.text, let id = row.row["target_record_id"]?.text {
                let table: String
                switch type { case "task": table = "tasks"; case "doc": table = "docs"; case "file": table = "files"; default: throw FreshCoreError("unsupported_context_target") }
                fields["target"] = .object(["record_id": .string(id)])
                do {
                    let target = try await app.read(table: table, key: id)
                    fields["resolution"] = .object(["status": .string("available"), "title": target.row["title"] ?? target.row["display_name"] ?? .string("Untitled")])
                } catch let error as FreshCoreError where error.status == 404 { /* Preserve only an unavailable reference, never its source label/body. */ }
            }
            result.append(try ContextReferenceRecord(raw: CoreJSON.object(fields).canonicalData()))
        }
        try await app.requireBoundary(); return result
    }
}
