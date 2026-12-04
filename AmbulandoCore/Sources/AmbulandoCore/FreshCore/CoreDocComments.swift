import Foundation

struct CoreDocComments: Sendable {
    let services: CoreNativeServices
    func project(_ entry: CoreApplicationRow, resolutions: [CoreApplicationRow], graph: CoreJSON, authority: CoreJSON) async throws -> CoreJSON {
        let app = services.app
        let matches = resolutions.filter { !$0.deleted && $0.row["comment_id"]?.text == entry.id }
        guard matches.count <= 1, matches.first.map({ $0.row["container_id"] == entry.row["container_id"] }) ?? true else { throw FreshCoreError("doc_comment_status_binding_mismatch") }
        var fields = try CoreJSON.parse(CoreNativeProjection.row(entry, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority)).fields!
        fields["comment_status"] = matches.first?.row["status"] ?? entry.row["status"] ?? .string("open")
        fields["status_row_version"] = .integer(matches.first?.row["row_version"]?.text.flatMap(Int64.init) ?? 0)
        let key = "ambulando.core.doc-comment.v1:" + app.boundary.id + ":" + entry.id
        for _ in 0..<8 {
            try await app.requireBoundary()
            let previous = try await services.store.reader.state(key)
            let old = try previous.map { try CoreJSON.parse(Data($0.utf8)) }
            var merged = try CoreFileCommentMerge.merge(old, .object(fields)).fields!
            var metadata = merged["metadata"]?.fields ?? [:]
            metadata["comment_status"] = merged["comment_status"]
            if let client = entry.row["client_record_id"] { metadata["client_record_id"] = client }
            merged["metadata"] = .object(metadata)
            let result = CoreJSON.object(merged), encoded = String(decoding: try result.canonicalData(), as: UTF8.self)
            if try await services.store.writer.compareAndSetCoreState(key, expected: previous, replacement: encoded) { try await app.requireBoundary(); return result }
        }
        throw FreshCoreError("doc_comment_projection_busy")
    }
    func read(doc: String, comment: String) async throws -> CoreJSON {
        let app = services.app, parent = try await app.read(table: "docs", key: doc), row = try await app.read(table: "doc_comments", key: comment)
        guard !parent.deleted, row.row["doc_id"]?.text == doc, row.row["container_id"] == parent.row["container_id"], !row.deleted else { throw FreshCoreError("unavailable", status: 404) }
        let resolutions = try await app.queryRows(table: "doc_comment_resolutions", column: "comment_id", equals: .string(comment))
        return try await project(row, resolutions: resolutions, graph: app.graph(), authority: app.authority())
    }
    func resolve(doc: String, comment: String, status: String, expected: Int, mutation: String) async throws -> CoreJSON {
        let app = services.app, operations = CoreNativeOperations(app: services.app, store: services.store)
        guard ["open", "resolved"].contains(status), expected >= 0 else { throw FreshCoreError("invalid_doc_comment_status") }
        let logical: CoreJSON = .object(["doc": .string(doc), "comment": .string(comment), "status": .string(status), "expected": .integer(Int64(expected))])
        _ = try await operations.mutations.transact(intentId: mutation, input: logical) {
            let parent = try await app.read(table: "docs", key: doc), row = try await app.read(table: "doc_comments", key: comment)
            guard !parent.deleted, row.row["doc_id"]?.text == doc, row.row["container_id"] == parent.row["container_id"], !row.deleted, let container = row.row["container_id"]?.text else { throw FreshCoreError("unavailable", status: 404) }
            let rows = try await app.queryRows(table: "doc_comment_resolutions", column: "comment_id", equals: .string(comment))
            guard rows.count <= 1, (rows.first?.row["row_version"]?.text ?? "0") == String(expected) else { throw FreshCoreError("doc_comment_status_conflict", status: 409) }
            if let current = rows.first { return [.object(["kind": .string("row_update"), "table": .string("doc_comment_resolutions"), "key": .string(current.id), "expected_row_version": .string(String(expected)), "data": .object(["status": .string(status)])])] }
            return [try operations.insert("doc_comment_resolutions", id: CoreApplicationMutations.transactionId("doc-comment-status:" + comment, boundary: app.boundary), data: ["comment_id": .string(comment), "status": .string(status)], container: container)]
        }
        return try await read(doc: doc, comment: comment)
    }
}
