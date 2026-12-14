import Foundation

/// Capture the revision when the menu opens. Never substitute a newer editing base.
public enum ArtefactRename: Sendable, Identifiable {
    case document(DocRecord)
    case file(FileRecord)

    public var id: String { switch self { case .document(let d): d.id; case .file(let f): f.id } }
    public var title: String { switch self { case .document(let d): d.title; case .file(let f): f.displayName } }
    var table: String { switch self { case .document: "docs"; case .file: "files" } }
    var field: String { switch self { case .document: "title"; case .file: "display_name" } }
    var version: Int { switch self { case .document(let d): d.rowVersion; case .file(let f): f.rowVersion } }
    var workspaceId: String { switch self { case .document(let d): d.workspaceId; case .file(let f): f.workspaceId } }

    public func editable(core: Bool) -> Bool {
        let raw: Data
        switch self {
        case .document(let d): guard !d.archived else { return false }; raw = d.raw
        case .file(let f): guard !f.archived else { return false }; raw = f.raw
        }
        guard version > 0, let row = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
        // Older PG list responses omit access hints. The signed PATCH still enforces access.
        return (row["can_edit"] as? Bool) ?? (row["can_write"] as? Bool) ?? !core
    }

    public func changedTitle(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == title ? nil : value
    }
}

extension WorkspaceSync {
    public func renameArtefact(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                               target: ArtefactRename, title: String) async throws {
        try await identity.requireReader(npub: connection.signerNpub)
        let api = try api(origin: TowerOrigin(connection.origin))
        guard target.workspaceId == workspace.id, target.editable(core: api.client.coreServices != nil),
              let name = target.changedTitle(title) else { throw TowerError.descriptor("Check the title and edit access.") }
        let bytes: Data
        if let services = api.client.coreServices {
            try services.require(workspace: workspace.id, app: workspace.appNpub)
            let app = services.app
            let session = target.table == "docs" ? try await app.acquireEditSession(table: target.table, key: target.id,
                editorSessionId: UUID().uuidString.lowercased(), mutationId: UUID().uuidString.lowercased()) : nil
            func release() async {
                if let session {
                    try? await app.releaseEditSession(table: target.table, key: target.id, session: session, mutationId: UUID().uuidString.lowercased())
                }
            }
            do {
                _ = try await CoreNativeOperations(app: app, store: services.store).patch(table: target.table, id: target.id,
                    data: [target.field: .string(name)], expectedVersion: String(target.version),
                    mutationId: UUID().uuidString.lowercased(), session: session)
            } catch { await release(); throw error }
            await release()
            let row = try await app.read(table: target.table, key: target.id)
            let graph = try await app.graph(), authority = try await app.authority()
            bytes = try CoreNativeProjection.row(row, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority)
            try await app.requireBoundary()
        } else {
            bytes = try await api.renameMetadata(workspace, target: target, name: name)
        }
        try Task.checkCancellation()
        let saved: ArtefactRename
        switch target {
        case .document: saved = .document(try DocRecord(raw: bytes))
        case .file: saved = .file(try FileRecord(raw: bytes))
        }
        guard saved.workspaceId == workspace.id, saved.id == target.id, saved.version > target.version else {
            throw TowerError.malformed("rename confirmation")
        }
        switch saved {
        case .document(let doc): _ = try await store.writer.upsertDocs(workspaceId: workspace.id, [doc])
        case .file(let file): _ = try await store.writer.upsertFiles(workspaceId: workspace.id, [file])
        }
        guard saved.title == name else { throw FreshCoreError("stale_row_version", status: 409) }
    }
}

extension TowerAPI {
    func renameMetadata(_ workspace: WorkspaceRecord, target: ArtefactRename, name: String) async throws -> Data {
        let path = try Self.base(workspace.id) + "/" + target.table + "/" + Self.uuid(target.id)
        let lease = target.table == "docs" ? try await acquireLease(workspaceId: workspace.id, appNpub: workspace.appNpub,
            entityType: "document", entityId: target.id, editorSessionId: UUID().uuidString.lowercased()) : nil
        func release() async {
            if let lease { try? await releaseLease(workspaceId: workspace.id, appNpub: workspace.appNpub, lease: lease) }
        }
        var response: Data
        do {
            var fields: [String: Any] = [target.field: name, "row_version": target.version]
            fields["lease_token"] = lease?.token
            response = try await client.request(method: "PATCH", path: path, appNpub: workspace.appNpub, jsonBody: rawJSON(fields))
        } catch { await release(); throw error }
        await release()
        // The File PATCH receipt omits storage metadata, MIME type and effective access.
        if case .file = target {
            response = try await client.request(path: path, appNpub: workspace.appNpub)
        }
        let key = target.table == "docs" ? "doc" : "file"
        guard let row = try object(response, key)[key] as? [String: Any] else { throw TowerError.malformed(key) }
        return try rawJSON(row)
    }
}
