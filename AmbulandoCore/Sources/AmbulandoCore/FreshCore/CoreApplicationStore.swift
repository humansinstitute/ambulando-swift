import Foundation

extension StoreWriter {
    func prepareCoreRows() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS native_core_rows(
          boundary TEXT NOT NULL, logical_table TEXT NOT NULL, row_key TEXT NOT NULL, owner TEXT NOT NULL,
          row_version INTEGER NOT NULL, raw BLOB NOT NULL, PRIMARY KEY(boundary,logical_table,row_key,owner));
        CREATE TABLE IF NOT EXISTS native_core_snapshot(
          boundary TEXT NOT NULL, logical_table TEXT NOT NULL, row_key TEXT NOT NULL, owner TEXT NOT NULL,
          row_version INTEGER NOT NULL, raw BLOB NOT NULL, PRIMARY KEY(boundary,logical_table,row_key,owner));
        """)
    }
    func startCoreSnapshot(boundary: WorkspaceBoundary) throws {
        try prepareCoreRows()
        try db.prepare("DELETE FROM native_core_snapshot WHERE boundary=?").run([.text(boundary.id)])
    }
    /// All families and actor-qualified keys survive sync, including rows with no native UI projection.
    func retainCorePage(boundary: WorkspaceBoundary, rows: [CoreApplicationRow], snapshot: Bool) throws {
        let table = snapshot ? "native_core_snapshot" : "native_core_rows"
        try db.transaction {
            let insert = try db.prepare("INSERT INTO \(table)(boundary,logical_table,row_key,owner,row_version,raw) VALUES(?,?,?,?,?,?) ON CONFLICT(boundary,logical_table,row_key,owner) DO UPDATE SET row_version=excluded.row_version,raw=excluded.raw WHERE excluded.row_version>=\(table).row_version")
            for row in rows {
                guard row.row["workspace_id"]?.text == boundary.workspaceId, let version = row.row["row_version"]?.text.flatMap(Int64.init) else { throw FreshCoreError("stored_row_boundary_mismatch") }
                try insert.run([.text(boundary.id), .text(row.table), .text(row.id), .text(row.owner), .int(version), .blob(JSONEncoder().encode(row))])
            }
        }
    }
    func finishCoreSnapshot(boundary: WorkspaceBoundary) throws {
        try db.transaction {
            try db.prepare("DELETE FROM native_core_rows WHERE boundary=?").run([.text(boundary.id)])
            try db.prepare("INSERT INTO native_core_rows SELECT * FROM native_core_snapshot WHERE boundary=?").run([.text(boundary.id)])
            try db.prepare("DELETE FROM native_core_snapshot WHERE boundary=?").run([.text(boundary.id)])
        }
    }
    func pruneCoreCommentCaches(boundary: WorkspaceBoundary, authorized: [CoreApplicationRow]) throws {
        for (prefix, table) in [("ambulando.core.file-comment.v1:", "file_comments"), ("ambulando.core.doc-comment.v1:", "doc_comments")] {
            let stem = prefix + boundary.id + ":", keep = Set(authorized.filter { $0.table == table && !$0.deleted }.map(\.id))
            let query = try db.prepare("SELECT key FROM app_state WHERE key LIKE ?")
            try query.bind([.text(stem + "%")])
            var remove: [String] = []
            while try query.step() { if let key = query.text(0), !keep.contains(String(key.dropFirst(stem.count))) { remove.append(key) } }
            for key in remove { try db.prepare("DELETE FROM app_state WHERE key=?").run([.text(key)]) }
        }
    }
    func saveCoreCursor(boundary: WorkspaceBoundary, cursor: String?) throws {
        let key = "ambulando.core.cursor.v1:" + boundary.id
        if let cursor { try db.prepare("INSERT INTO app_state(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value").run([.text(key),.text(cursor)]) }
        else { try db.prepare("DELETE FROM app_state WHERE key=?").run([.text(key)]) }
    }
}
extension StoreReader {
    public func coreRows(boundary: WorkspaceBoundary, table: String? = nil, snapshot: Bool = false) throws -> [CoreApplicationRow] {
        let source = snapshot ? "native_core_snapshot" : "native_core_rows"
        let query = try db.prepare("SELECT raw FROM \(source) WHERE boundary=?" + (table == nil ? "" : " AND logical_table=?") + " ORDER BY logical_table,row_key,owner")
        try query.bind([.text(boundary.id)] + (table.map { [.text($0)] } ?? []))
        var rows: [CoreApplicationRow] = []
        while try query.step() { rows.append(try JSONDecoder().decode(CoreApplicationRow.self, from: query.blob(0))) }
        return rows
    }
    public func coreCursor(boundary: WorkspaceBoundary) throws -> String? { try state("ambulando.core.cursor.v1:" + boundary.id) }
}

/// App meaning is projected from server authority, never from stale private preferences or duplicate scope/channel fields.
public enum CoreNativeProjection {
    public static func row(_ entry: CoreApplicationRow, boundary: WorkspaceBoundary, schema: CoreApplicationSchema,
                           graph: CoreJSON, authority: CoreJSON, participants: [CoreApplicationRow]? = nil) throws -> Data {
        guard var fields = entry.row.fields else { throw FreshCoreError("invalid_projection_row") }
        let declaration = try schema.table(entry.table)
        let members = authority["members"]?.values ?? []
        let actor = members.first { $0["npub"]?.text == boundary.signerNpub }?["actor_id"]?.text
        try schema.validate(row: entry.row, table: entry.table, workspace: boundary.workspaceId, actor: actor)
        if declaration["policy"]?["mode"]?.text == "container" {
            guard let container = fields["container_id"]?.text,
                  let resource = graph["resources"]?.values?.first(where: { $0["id"]?.text == container }),
                  resource["effective_permissions"]?["read"]?.flag == true else { throw FreshCoreError("projection_resource_unavailable") }
            func parent(_ id: String) throws -> String? {
                guard let link = ((graph["resources"]?.values ?? []) + (graph["ancestor_links"]?.values ?? [])).first(where: { $0["id"]?.text == id }) else { throw FreshCoreError("projection_parent_missing") }
                return link["parent_resource_id"]?.text
            }
            if declaration["resource_key"]?.flag == true, entry.id != container { throw FreshCoreError("projection_resource_key_mismatch") }
            switch entry.table {
            case "scopes": fields["parent_scope_id"] = try parent(container).map(CoreJSON.string) ?? .null
            case "context_components", "context_references": fields["scope_id"] = .string(container)
            case "channels":
                let display = fields["kind"]?.text == "dm" ? try CoreCanonicalIds.directMessageScope(workspace: boundary.workspaceId, app: boundary.appNpub, viewer: boundary.signerNpub) : nil
                guard let scope = try parent(container) ?? display else { throw FreshCoreError("projection_channel_scope_missing") }
                fields["scope_id"] = .string(try CoreValidation.uuid(scope))
            case "threads", "messages", "tasks", "task_comments", "docs", "files", "file_folders", "doc_comments":
                fields["channel_id"] = .string(container); fields["scope_id"] = try parent(container).map(CoreJSON.string) ?? .null
            default: break
            }
            // Native permission flags come only from the effective server computation.
            fields["can_edit"] = resource["effective_permissions"]?["write"] ?? .bool(false)
            fields["can_manage"] = resource["effective_permissions"]?["manage"] ?? .bool(false)
        }
        if entry.table == "channels", fields["kind"]?.text == "dm", let participants {
            let people = participants.filter { $0.row["container_id"]?.text == entry.id && !$0.deleted && $0.row["left_at"]?.text == nil }.compactMap { $0.row["participant_npub"]?.text }.sorted()
            guard try CoreCanonicalIds.directMessage(workspace: boundary.workspaceId, app: boundary.appNpub, participants: people) == entry.id,
                  fields["dm_pair_key"]?.text == SHA256Hex.of(Data(people.joined(separator: "|").utf8)) else { throw FreshCoreError("canonical_dm_membership_mismatch") }
            fields["participant_npubs"] = .array(people.map(CoreJSON.string))
        }
        if entry.table == "reactions" {
            fields["emoji"] = fields["reaction"]
            fields["reactor_npub"] = members.first { $0["actor_id"] == fields["created_by_actor_id"] }?["npub"] ?? .null
        }
        if entry.table == "files" {
            fields["current_version"] = .object(["id": fields["current_version_id"] ?? .null, "content_type": fields["content_type"] ?? .null,
                "size_bytes": fields["size_bytes"] ?? .null, "sha256_hex": fields["sha256_hex"] ?? .null])
        }
        fields["record_state"] = .string(entry.deleted ? "deleted" : fields["archived_at"]?.text != nil ? "archived" : "active")
        if let revision = fields["row_version"]?.text.flatMap(Int64.init) { fields["row_version"] = .integer(revision) }
        for (source, target) in [("created_by_actor_id", "created_by_actor_npub"), ("created_by_actor_id", "sender_npub"), ("assigned_to_actor_id", "assigned_to_npub")] {
            fields[target] = members.first { $0["actor_id"] == fields[source] }?["npub"] ?? .null
        }
        if let metadata = fields["metadata_json"]?.text, let decoded = try? CoreJSON.parse(Data(metadata.utf8), limit: 32_768), decoded.fields != nil { fields["metadata"] = decoded }
        return try CoreJSON.object(fields).canonicalData()
    }
}

extension StoreWriter {
    /// A complete authorized replacement snapshot removes stale native projections, retaining drafts and queues.
    func pruneCoreSnapshot(boundary: WorkspaceBoundary) async throws {
        var tombstones = Set<EventPlan.Tombstone>()
        for (native, logical) in [("messages", "messages"), ("threads", "threads"), ("tasks", "tasks"), ("docs", "docs"), ("files", "files"), ("comments", "task_comments"), ("comments", "doc_comments")] {
            let parent = native == "comments" ? " AND n.parent='\(logical == "task_comments" ? "task" : "doc")'" : ""
            let query = try db.prepare("SELECT n.id FROM \(native) n WHERE n.workspace_id=?\(parent) AND NOT EXISTS(SELECT 1 FROM native_core_snapshot s WHERE s.boundary=? AND s.logical_table=? AND s.row_key=n.id)")
            try query.bind([.text(boundary.workspaceId),.text(boundary.id),.text(logical)])
            while try query.step() {
                guard let id = query.text(0) else { throw FreshCoreError("invalid_projection_key") }
                switch native {
                case "messages": tombstones.insert(.message(id))
                case "threads": tombstones.insert(.thread(id))
                case "tasks": tombstones.insert(.task(id))
                case "docs": tombstones.insert(.doc(id))
                case "files": tombstones.insert(.file(id))
                case "comments": tombstones.insert(.comment(id))
                default: break
                }
            }
        }
        try await applyTombstones(workspaceId: boundary.workspaceId, tombstones)
    }
}
