import Foundation

/// Body and resolution revisions are independent. Neither response may roll back the other component.
enum CoreFileCommentMerge {
    static func merge(_ old: CoreJSON?, _ new: CoreJSON) throws -> CoreJSON {
        guard let revision = new["row_version"]?.number, let status = new["status_row_version"]?.number, var result = new.fields else { throw FreshCoreError("invalid_file_comment_projection") }
        if let old {
            guard old["id"] == new["id"], old["workspace_id"] == new["workspace_id"], old["file_id"] == new["file_id"], old["doc_id"] == new["doc_id"] else { throw FreshCoreError("file_comment_boundary_mismatch") }
            if (old["row_version"]?.number ?? 0) > revision { result = old.fields! }
            let statusSource = (old["status_row_version"]?.number ?? 0) > status ? old : new
            result["comment_status"] = statusSource["comment_status"]
            result["status_row_version"] = statusSource["status_row_version"]
            // Permission decisions always come from the latest current-authority read, never the retained body.
            for key in ["can_edit", "can_resolve", "can_delete"] { result[key] = new[key] }
        }
        return .object(result)
    }
}

struct CoreFileComments: Sendable {
    let services: CoreNativeServices
    var app: CoreApplicationClient { services.app }
    var operations: CoreNativeOperations { .init(app: app, store: services.store) }
    func read(file: String, comment: String) async throws -> FileCommentRecord {
        let head = try await app.read(table: "files", key: file), row = try await app.read(table: "file_comments", key: comment)
        guard !head.deleted, row.row["file_id"]?.text == file, row.row["container_id"] == head.row["container_id"], !row.deleted,
              let version = row.row["file_version_id"]?.text else { throw FreshCoreError("unavailable", status: 404) }
        let versionRow = try await app.read(table: "file_versions", key: version)
        guard versionRow.row["file_id"]?.text == file else { throw FreshCoreError("file_comment_version_mismatch") }
        let graph = try await app.graph(), directory = try await app.authority(), actor = try app.actor(directory)
        let resource = graph["resources"]?.values?.first { $0["id"] == head.row["container_id"] }
        let resolutions = try await app.queryRows(table: "file_comment_resolutions", column: "comment_id", equals: .string(comment))
        guard resolutions.count <= 1 else { throw FreshCoreError("ambiguous_file_comment_status") }
        var value = try CoreJSON.parse(CoreNativeProjection.row(row, boundary: app.boundary, schema: app.schema, graph: graph, authority: directory)).fields!
        let metadata = try row.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
        value["file_version_number"] = versionRow.row["saved_row_version"]
        value["anchor"] = metadata["anchor"] ?? .null
        value["comment_status"] = resolutions.first?.row["status"] ?? row.row["status"] ?? .string("open")
        value["status_row_version"] = .integer(resolutions.first?.row["row_version"]?.text.flatMap(Int64.init) ?? 0)
        let write = resource?["effective_permissions"]?["write"]?.flag == true, manage = resource?["effective_permissions"]?["manage"]?.flag == true
        value["can_edit"] = .bool(write && (row.row["created_by_actor_id"]?.text == actor || manage))
        value["can_delete"] = value["can_edit"]; value["can_resolve"] = .bool(write)
        let key = "ambulando.core.file-comment.v1:" + app.boundary.id + ":" + comment
        for _ in 0..<8 {
            try await app.requireBoundary()
            let previous = try await services.store.reader.state(key)
            let old = try previous.map { try CoreJSON.parse(Data($0.utf8)) }
            let merged = try CoreFileCommentMerge.merge(old, .object(value)), bytes = try merged.canonicalData()
            if try await services.store.writer.compareAndSetCoreState(key, expected: previous, replacement: String(decoding: bytes, as: UTF8.self)) {
                try await app.requireBoundary()
                guard let parsed = FileCommentRecord.parse(try JSONSerialization.jsonObject(with: bytes) as! [String: Any]) else { throw FreshCoreError("invalid_file_comment_projection") }
                return parsed
            }
        }
        throw FreshCoreError("file_comment_projection_busy")
    }
    func list(file: String, version: String?, status: String?) async throws -> FileCommentList {
        let head = try await app.read(table: "files", key: file), graph = try await app.graph()
        guard !head.deleted else { throw FreshCoreError("unavailable", status: 404) }
        let resource = graph["resources"]?.values?.first { $0["id"] == head.row["container_id"] }
        let rows = try await app.queryRows(table: "file_comments", column: "file_id", equals: .string(file))
        var comments: [FileCommentRecord] = []
        for row in rows where !row.deleted && (version == nil || row.row["file_version_id"]?.text == version) {
            let projected = try await read(file: file, comment: row.id)
            if status == nil || projected.commentStatus == status { comments.append(projected) }
        }
        let write = resource?["effective_permissions"]?["write"]?.flag == true, manage = resource?["effective_permissions"]?["manage"]?.flag == true
        return .init(fileId: file, currentVersionId: head.row["current_version_id"]?.text, permissions: .init(canRead: true, canComment: write, canResolveAny: write, canEditSource: write, canModerate: manage), comments: comments, nextCursor: nil, hasMore: false)
    }
    func create(file: String, body: String, version: String?, parent: String?, anchor: HTMLCommentAnchor?, mutation: String) async throws -> FileCommentRecord {
        let id = CoreApplicationMutations.transactionId("file-comment:" + mutation, boundary: app.boundary)
        let logical: CoreJSON = .object(["file": .string(file), "body": .string(body), "version": version.map(CoreJSON.string) ?? .null, "parent": parent.map(CoreJSON.string) ?? .null, "anchor": try anchor.map { try CoreJSON.parse(rawJSON($0.toJSONObject())) } ?? .null])
        _ = try await operations.mutations.transact(intentId: mutation, input: logical) {
            let head = try await app.read(table: "files", key: file)
            guard !head.deleted else { throw FreshCoreError("unavailable", status: 404) }
            guard let target = version ?? head.row["current_version_id"]?.text, let container = head.row["container_id"]?.text else { throw FreshCoreError("file_version_unavailable") }
            let saved = try await app.read(table: "file_versions", key: target)
            guard saved.row["file_id"]?.text == file else { throw FreshCoreError("file_comment_version_mismatch") }
            if let parent { let row = try await app.read(table: "file_comments", key: parent); guard !head.deleted, row.row["file_id"]?.text == file else { throw FreshCoreError("comment_parent_mismatch") } }
            let metadata = try await CoreAuthoredComment.metadata(app: app, table: "file_comments", id: id, parent: file, channel: container, version: "1", body: body, original: .object(["anchor": logical["anchor"]!]), mentions: CoreAuthoredComment.mentions(body))
            return [try operations.insert("file_comments", id: id, data: ["file_id": .string(file), "file_version_id": .string(target), "body": .string(body), "status": .string("open"), "parent_comment_id": parent.map(CoreJSON.string) ?? .null, "client_record_id": .string(id), "metadata_json": .string(String(decoding: try metadata.canonicalData(), as: UTF8.self))], container: container)]
        }
        return try await read(file: file, comment: id)
    }
    func update(file: String, comment: String, bodyVersion: Int, statusVersion: Int?, status: String?, body: String?) async throws -> FileCommentRecord {
        let logical: CoreJSON = .object(["file": .string(file), "comment": .string(comment), "body_version": .integer(Int64(bodyVersion)), "status_version": statusVersion.map { .integer(Int64($0)) } ?? .null, "status": status.map(CoreJSON.string) ?? .null, "body": body.map(CoreJSON.string) ?? .null])
        let mutation = "file-comment-edit:" + SHA256Hex.of(try logical.canonicalData())
        _ = try await operations.mutations.transact(intentId: mutation, input: logical) {
            guard !(try await app.read(table: "files", key: file)).deleted else { throw FreshCoreError("unavailable", status: 404) }
            let current = try await app.read(table: "file_comments", key: comment)
            guard current.row["file_id"]?.text == file, !current.deleted, let container = current.row["container_id"]?.text else { throw FreshCoreError("unavailable", status: 404) }
            var ops: [CoreJSON] = []
            if let body {
                guard bodyVersion > 0, bodyVersion < Int.max else { throw FreshCoreError("invalid_comment_version") }
                let previous = try current.row["metadata_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) } ?? .object([:])
                let metadata = try await CoreAuthoredComment.metadata(app: app, table: "file_comments", id: comment, parent: file, channel: container, version: String(bodyVersion + 1), body: body, original: previous, mentions: CoreAuthoredComment.mentions(body))
                ops.append(.object(["kind": .string("row_update"), "table": .string("file_comments"), "key": .string(comment), "expected_row_version": .string(String(bodyVersion)), "data": .object(["body": .string(body), "metadata_json": .string(String(decoding: try metadata.canonicalData(), as: UTF8.self))])]))
            }
            if let status {
                guard ["open", "resolved"].contains(status), let expected = statusVersion, expected >= 0 else { throw FreshCoreError("file_comment_status_version_required") }
                let rows = try await app.queryRows(table: "file_comment_resolutions", column: "comment_id", equals: .string(comment))
                guard rows.count <= 1, (rows.first?.row["row_version"]?.text ?? "0") == String(expected) else { throw FreshCoreError("file_comment_status_conflict", status: 409) }
                if let row = rows.first { ops.append(.object(["kind": .string("row_update"), "table": .string("file_comment_resolutions"), "key": .string(row.id), "expected_row_version": .string(String(expected)), "data": .object(["status": .string(status)])])) }
                else { ops.append(try operations.insert("file_comment_resolutions", id: CoreApplicationMutations.transactionId("comment-status:" + comment, boundary: app.boundary), data: ["comment_id": .string(comment), "status": .string(status)], container: container)) }
            }
            return ops
        }
        return try await read(file: file, comment: comment)
    }
}
