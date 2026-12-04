import Foundation

extension CoreApplicationClient {
    func verifiedCommentEvent(_ current: CoreApplicationRow, eventId: String, authority: CoreJSON) async throws -> NostrEvent {
        let table = current.table
        guard ["task_comments", "doc_comments", "file_comments"].contains(table), !current.deleted else { throw FreshCoreError("comment_source_unavailable", status: 404) }
        let parentColumn = table == "task_comments" ? "task_id" : table == "doc_comments" ? "doc_id" : "file_id"
        let parentTable = table == "task_comments" ? "tasks" : table == "doc_comments" ? "docs" : "files"
        guard let parentId = current.row[parentColumn]?.text else { throw FreshCoreError("comment_source_unavailable", status: 404) }
        let parent = try await read(table: parentTable, key: parentId)
        guard !parent.deleted, parent.row["container_id"] == current.row["container_id"] else { throw FreshCoreError("comment_source_unavailable", status: 404) }
        func verify(_ row: CoreJSON) -> NostrEvent? {
            guard row["id"] == current.row["id"], row["workspace_id"] == current.row["workspace_id"], row["container_id"] == current.row["container_id"], row[parentColumn] == current.row[parentColumn], row["created_by_actor_id"] == current.row["created_by_actor_id"] else { return nil }
            return try? CoreAuthoredComment.verify(row: row, table: table, boundary: boundary, authority: authority, eventId: eventId)
        }
        if let proof = verify(current.row) { return proof }
        var after = "0"
        for _ in 0..<100 {
            let page = try await backend.send(path: base + rowSuffix(table, current.id) + "/history", query: [URLQueryItem(name: "after_version", value: after), URLQueryItem(name: "limit", value: "10")], profile: schema.version)
            guard let revisions = page["revisions"]?.values, revisions.count <= 10, let more = page["has_more"]?.flag else { throw FreshCoreError("malformed_comment_history") }
            for revision in revisions { if let row = revision["row"], let proof = verify(row) { return proof } }
            if !more { throw FreshCoreError("comment_source_unavailable", status: 404) }
            guard let next = page["next_after_version"]?.text, let value = Int64(next), value > (Int64(after) ?? 0) else { throw FreshCoreError("malformed_comment_history") }; after = next
        }
        throw FreshCoreError("comment_history_limit")
    }
}
