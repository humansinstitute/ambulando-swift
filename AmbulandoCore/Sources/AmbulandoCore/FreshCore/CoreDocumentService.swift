import Foundation

/// Native document saver using exact actor-private staging and atomic publication, with no shared pre-upload.
public actor CoreDocumentService {
    let app: CoreApplicationClient
    let store: LocalStore
    let operations: CoreNativeOperations
    var sessions: [String: CoreEditSession] = [:]
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; self.store = store; operations = CoreNativeOperations(app: app, store: store) }
    private func stable(_ fields: [String]) -> String {
        let h = WorkspaceBoundary.digest([app.boundary.id] + fields), c = Array(h.prefix(32))
        return String(c[0..<8]) + "-" + String(c[8..<12]) + "-4" + String(c[13..<16]) + "-a" + String(c[17..<20]) + "-" + String(c[20..<32])
    }
    public func create(id: String, channelId: String, title: String, bytes: Data, contentType: String, metadata: CoreJSON = .object([:]), mutationId: String) async throws -> DocRecord {
        _ = try CoreValidation.uuid(id); _ = try CoreValidation.uuid(channelId)
        let logical: CoreJSON = .object(["id": .string(id), "channel": .string(channelId), "title": .string(title), "hash": .string(SHA256Hex.of(bytes)), "type": .string(contentType), "metadata": metadata])
        try await operations.mutations.claimIntent(intentId: mutationId, logicalInput: logical)
        let publish = stable(["create-publish", mutationId])
        if try await operations.mutations.replay(intentId: publish) != nil { return try await body(docId: id).0 }
        let hash = SHA256Hex.of(bytes), upload = stable(["create-upload", mutationId]), objectMutation = stable(["create-object", mutationId])
        let head = try operations.insert("docs", id: id, data: ["title": .string(title), "content_type": .string(contentType), "sha256_hex": .string(hash), "size_bytes": .string(String(bytes.count)), "content_state": .string("uploading"), "activity_version": .string("1"), "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self))], container: channelId)
        let privateRow = try operations.insert("private_document_uploads", id: upload, data: ["doc_id": .string(id), "client_mutation_id": .string(objectMutation), "content_type": .string(contentType), "sha256_hex": .string(hash), "size_bytes": .string(String(bytes.count)), "file_name": .string("body.document"), "content_state": .string("uploading")])
        _ = try await operations.mutations.transact(intentId: stable(["create-allocate", mutationId]), input: logical) { [head, privateRow] }
        let staged = try await app.stagePrivateObject(table: "private_document_uploads", key: upload, mutationId: objectMutation, bytes: bytes, fileName: "body.document", contentType: contentType)
        guard let object = staged["object_id"]?.text else { throw FreshCoreError("private_object_unconfirmed") }
        let editor = stable(["create-editor", mutationId])
        _ = try await acquire(docId: id, editor: editor)
        guard let session = try await session(doc: id, editor: editor) else { throw LeaseError.invalid("edit_session_invalid") }
        _ = try await operations.publishDocument(id: id, channelId: channelId, privateUploadId: upload, objectId: object, versionId: stable(["create-version", mutationId]), expectedVersion: "1", title: title, bytes: bytes, mutationId: publish, session: session, contentType: contentType)
        try await release(docId: id, editor: editor)
        return try await body(docId: id).0
    }
    public func inspect(docId: String) async throws -> DocumentEditInspection {
        let value = try await app.send("GET", app.rowSuffix("docs", docId) + "/edit-sessions")
        guard let holders = value["sessions"]?.values, holders.count <= 32 else { throw FreshCoreError("malformed_edit_inspection") }
        return .init(supported: true, leaseId: holders.count == 1 ? holders.first?["id"]?.text : nil,
                     holderNpub: holders.count == 1 ? holders.first?["holder_actor_npub"]?.text : nil,
                     concurrentSupported: value["modes"]?.values?.contains(.string("concurrent")) == true)
    }
    private func key(_ doc: String, _ editor: String) -> String { "ambulando.core.edit-session.v1:" + app.boundary.id + ":" + doc + ":" + editor }
    private func session(doc: String, editor: String) async throws -> CoreEditSession? {
        let key = key(doc, editor)
        if let session = sessions[key] { return session }
        guard let encoded = try await store.reader.state(key) else { return nil }
        let session = try JSONDecoder().decode(CoreEditSession.self, from: Data(encoded.utf8))
        guard session.editorSessionId == editor, session.holderNpub == app.boundary.signerNpub else { throw FreshCoreError("stored_edit_session_mismatch") }
        sessions[key] = session; return session
    }
    public func acquire(docId: String, editor: String, concurrent: Bool = false, takeover: String? = nil) async throws -> EditLease {
        let acquired: CoreEditSession
        do {
            acquired = try await app.acquireEditSession(table: "docs", key: docId, editorSessionId: editor,
                mutationId: stable(["acquire", docId, editor, takeover ?? ""]), mode: concurrent ? "concurrent" : "exclusive", takeoverLeaseId: takeover)
        } catch let error as FreshCoreError where error.status == 409 {
            if error.code == "edit_session_held" { throw LeaseError.held(by: nil, until: nil) }
            throw LeaseError.invalid(error.code)
        }
        try await app.requireBoundary()
        try await store.writer.setState(key(docId, editor), String(decoding: JSONEncoder().encode(acquired), as: UTF8.self))
        sessions[key(docId, editor)] = acquired
        return .init(id: acquired.id, token: acquired.token, expiresAt: acquired.expiresAt, documentEditProtocol: concurrent ? TowerAPI.concurrentDocumentEditProtocol : TowerAPI.documentEditProtocol, editorSessionId: editor)
    }
    public func renew(docId: String, editor: String) async throws {
        guard let session = try await session(doc: docId, editor: editor) else { throw LeaseError.invalid("edit_session_invalid") }
        let pendingKey = key(docId, editor) + ":renew"
        let mutation: String
        if let pending = try await store.reader.state(pendingKey) { mutation = pending }
        else {
            let next = UUID().uuidString.lowercased()
            if try await store.writer.compareAndSetCoreState(pendingKey, expected: nil, replacement: next) { mutation = next }
            else { guard let existing = try await store.reader.state(pendingKey) else { throw FreshCoreError("edit_renew_state_conflict") }; mutation = existing }
        }
        let renewed = try await app.renewEditSession(table: "docs", key: docId, session: session, mutationId: mutation)
        try await app.requireBoundary()
        try await store.writer.setState(key(docId, editor), String(decoding: JSONEncoder().encode(renewed), as: UTF8.self))
        sessions[key(docId, editor)] = renewed
        _ = try await store.writer.compareAndSetCoreState(pendingKey, expected: mutation, replacement: nil)
    }
    public func release(docId: String, editor: String) async throws {
        guard let session = try await session(doc: docId, editor: editor) else { return }
        try await app.releaseEditSession(table: "docs", key: docId, session: session, mutationId: stable(["release", session.id]))
        try await store.writer.setState(key(docId, editor), nil); sessions[key(docId, editor)] = nil
    }
    public func body(docId: String) async throws -> (DocRecord, DocBodyRecord) {
        let row = try await app.read(table: "docs", key: docId)
        guard row.row["content_state"]?.text == "ready", let object = row.row["storage_object_id"]?.text, let hash = row.row["sha256_hex"]?.text,
              let size = row.row["size_bytes"]?.text.flatMap(Int.init), let type = row.row["content_type"]?.text else { throw FreshCoreError("document_content_unavailable") }
        let bytes = try await app.object(table: "docs", key: docId, objectId: object, sha256: hash, size: size)
        let graph = try await app.graph(), authority = try await app.authority()
        let doc = try DocRecord(raw: CoreNativeProjection.row(row, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority))
        return (doc, .init(workspaceId: app.boundary.workspaceId, docId: docId, storageObjectId: object, sha256: hash, contentType: type,
                           docRowVersion: doc.rowVersion, bytes: bytes, fetchedAt: ISO8601DateFormatter().string(from: Date())))
    }
    public func save(_ draft: DocDraft, submitted: DocDraft, editor: String, asRecovery: Bool, allowSession: Bool = true) async throws -> DocSaveResult {
        guard draft.workspaceId == app.boundary.workspaceId else { throw FreshCoreError("document_boundary_mismatch") }
        let hash = SHA256Hex.of(draft.body)
        let identity = [draft.docId, draft.title, hash, draft.contentType, String(draft.baseRowVersion), draft.baseSha256, draft.baseStorageObjectId]
        let mutation = stable(["save"] + identity), upload = stable(["upload"] + identity), uploadMutation = stable(["upload-object"] + identity)
        // Retry the original CAS/lease/publication before reading a newer head or acquiring a replacement lease.
        var rejected = false
        if !asRecovery {
            do {
                if let receipt = try await operations.mutations.replay(intentId: mutation), receipt["status"]?.text == "committed" { return try await finish(draft, submitted: submitted) }
            } catch let error as FreshCoreError where error.status == 409 { rejected = true }
        }
        let uploadRow = try operations.insert("private_document_uploads", id: upload, data: ["doc_id": .string(draft.docId), "client_mutation_id": .string(uploadMutation), "content_type": .string(draft.contentType), "sha256_hex": .string(hash), "size_bytes": .string(String(draft.body.count)), "file_name": .string("body.document"), "content_state": .string("uploading")])
        _ = try await operations.mutations.transact(intentId: stable(["allocate", upload]), input: uploadRow) { [uploadRow] }
        let prepared = try await app.stagePrivateObject(table: "private_document_uploads", key: upload, mutationId: uploadMutation, bytes: draft.body, fileName: "body.document", contentType: draft.contentType)
        guard let object = prepared["object_id"]?.text else { throw FreshCoreError("private_object_unconfirmed") }
        let currentUpload = try await app.read(table: "private_document_uploads", key: upload)
        if currentUpload.row["content_state"]?.text != "ready" {
            _ = try await operations.patch(table: "private_document_uploads", id: upload, data: ["storage_object_id": .string(object), "content_state": .string("ready")], expectedVersion: currentUpload.row["row_version"]!.text!, mutationId: stable(["uploaded", upload]))
        }
        let current = try await app.read(table: "docs", key: draft.docId)
        guard let channel = current.row["container_id"]?.text else { throw FreshCoreError("document_resource_missing") }
        if asRecovery || !allowSession || rejected || current.row["row_version"]?.text != String(draft.baseRowVersion) || current.row["sha256_hex"]?.text != draft.baseSha256 {
            return try await recovery(draft, submitted: submitted, upload: upload, object: object, editor: editor)
        }
        _ = try await acquire(docId: draft.docId, editor: editor)
        guard let session = try await session(doc: draft.docId, editor: editor) else { throw LeaseError.invalid("edit_session_invalid") }
        do {
            _ = try await operations.publishDocument(id: draft.docId, channelId: channel, privateUploadId: upload, objectId: object,
                versionId: stable(["version"] + identity), expectedVersion: String(draft.baseRowVersion), title: draft.title,
                bytes: draft.body, mutationId: mutation, session: session, contentType: draft.contentType)
        } catch let error as FreshCoreError where error.status == 409 {
            return try await recovery(draft, submitted: submitted, upload: upload, object: object, editor: editor)
        }
        return try await finish(draft, submitted: submitted)
    }
    private func recovery(_ draft: DocDraft, submitted: DocDraft, upload: String, object: String, editor: String) async throws -> DocSaveResult {
        let id = stable(["recovery", upload])
        let row = try operations.insert("doc_recovery_versions", id: id, data: ["doc_id": .string(draft.docId), "private_upload_id": .string(upload), "base_row_version": .string(String(draft.baseRowVersion)), "storage_object_id": .string(object), "content_type": .string(draft.contentType), "sha256_hex": .string(SHA256Hex.of(draft.body)), "size_bytes": .string(String(draft.body.count)), "edit_session_id": .string(CoreValidation.uuid(editor))])
        _ = try await operations.mutations.transact(intentId: stable(["save-recovery", id]), input: row) { [row] }
        let message = "Your version is kept privately for review. The shared document was not changed."
        _ = try await store.writer.replaceDocDraft(ifUnchanged: submitted, with: draft.with(state: .recovery, error: message, recoveryId: id))
        return .recovery(id: id, message: message)
    }
    private func finish(_ draft: DocDraft, submitted: DocDraft) async throws -> DocSaveResult {
        let (doc, body) = try await body(docId: draft.docId)
        guard body.sha256 == SHA256Hex.of(draft.body), doc.title == draft.title else {
            let message = "Your save was confirmed, and a newer shared version is available for review."
            _ = try await store.writer.replaceDocDraft(ifUnchanged: submitted, with: draft.with(state: .conflict, error: message))
            return .recovery(id: nil, message: message)
        }
        try await store.writer.saveDocBody(body, doc: doc, searchText: DocumentBody(bytes: body.bytes, contentType: body.contentType).markdown)
        try await store.writer.finishDocDraftSave(submitted, saved: body)
        return .saved(doc, body)
    }
}
