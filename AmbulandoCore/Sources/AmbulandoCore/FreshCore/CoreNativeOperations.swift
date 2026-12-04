import Foundation

/// Ambulando domain operations compiled into the app-owned schema and generic coordinator.
public struct CoreNativeOperations: Sendable {
    public let app: CoreApplicationClient
    public let mutations: CoreApplicationMutations
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; mutations = CoreApplicationMutations(app: app, store: store) }
    func insert(_ table: String, id: String, data: [String: CoreJSON], container: String? = nil) throws -> CoreJSON {
        _ = try app.schema.table(table)
        guard CoreValidation.token(id) else { throw FreshCoreError("invalid_app_key") }
        var fields: [String: CoreJSON] = ["kind": .string("row_insert"), "table": .string(table), "key": .string(id), "expected_row_version": .string("0"), "data": .object(data)]
        if let container { fields["container_id"] = .string(try CoreValidation.uuid(container)) }
        return .object(fields)
    }
    public func createScope(id: String, name: String, mutationId: String, parent: String? = nil, grants: [CoreJSON] = []) async throws -> CoreJSON {
        try await createContainer(table: "scopes", id: id, data: ["name": .string(name), "kind": .string("project")], mutationId: mutationId, parent: parent, grants: grants)
    }
    public func createChannel(id: String, name: String, scopeId: String, mutationId: String, grants: [CoreJSON] = []) async throws -> CoreJSON {
        try await createContainer(table: "channels", id: id, data: ["name": .string(name), "kind": .string("channel")], mutationId: mutationId, parent: scopeId, grants: grants)
    }
    func createContainer(table: String, id: String, data: [String: CoreJSON], mutationId: String, parent: String?, grants: [CoreJSON]) async throws -> CoreJSON {
        _ = try CoreValidation.uuid(id)
        if let parent { _ = try CoreValidation.uuid(parent) }
        // No implicit workspace audience. Explicit grants are signed as part of this exact transaction.
        let resource: CoreJSON = .object(["kind": .string("resource_create"), "resource_id": .string(id),
            "parent_resource_id": parent.map(CoreJSON.string) ?? .null, "inherit_permissions": .array([])])
        let row = try insert(table, id: id, data: data, container: id)
        let grant: CoreJSON = .object(["kind": .string("resource_grants"), "resource_id": .string(id), "expected_revision": .string("1"), "grants": .array(grants)])
        let ops = [resource, row] + (grants.isEmpty ? [] : [grant])
        return try await mutations.transact(intentId: mutationId, input: .array(ops)) { ops }
    }
    public func createTask(id: String, channelId: String, title: String, mutationId: String, description: String? = nil) async throws -> CoreJSON {
        let row = try insert("tasks", id: CoreValidation.uuid(id), data: ["title": .string(title), "description": description.map(CoreJSON.string) ?? .null, "state": .string("new"), "priority": .string("normal"), "activity_version": .string("1")], container: channelId)
        return try await mutations.transact(intentId: mutationId, input: row) { [row] }
    }
    public func patch(table: String, id: String, data: [String: CoreJSON], expectedVersion: String, mutationId: String, session: CoreEditSession? = nil) async throws -> CoreJSON {
        _ = try app.schema.table(table)
        guard CoreValidation.token(id), Int64(expectedVersion).map({ $0 > 0 && String($0) == expectedVersion }) == true else { throw FreshCoreError("invalid_app_cas") }
        let logical: CoreJSON = .object(["table": .string(table), "id": .string(id), "expected": .string(expectedVersion), "data": .object(data), "session": session?.proof ?? .null])
        return try await mutations.transact(intentId: mutationId, input: logical) {
            var fields = data
            if try app.schema.table(table)["columns"]?["activity_version"] != nil {
                let current = try await app.read(table: table, key: id)
                guard let activity = current.row["activity_version"]?.text.flatMap(Int64.init), activity < Int64.max else { throw FreshCoreError("invalid_activity_counter") }
                fields["activity_version"] = .string(String(activity + 1))
            }
            let row: CoreJSON = .object(["kind": .string("row_update"), "table": .string(table), "key": .string(id), "expected_row_version": .string(expectedVersion), "data": .object(fields)])
            return try session.map { [try sessionAssertion($0, table: table, id: id), row] } ?? [row]
        }
    }
    public func taskComment(id: String, taskId: String, channelId: String, body: String, mutationId: String) async throws -> CoreJSON {
        let mentions = try CoreAuthoredComment.mentions(body)
        let input: CoreJSON = .object(["id": .string(id), "task_id": .string(taskId), "channel_id": .string(channelId), "body": .string(body)])
        return try await mutations.transact(intentId: mutationId, input: input) {
            let metadata = try await CoreAuthoredComment.metadata(app: app, table: "task_comments", id: id, parent: taskId, channel: channelId, version: "1", body: body, original: .object([:]), mentions: mentions)
            return [try insert("task_comments", id: id, data: ["task_id": .string(CoreValidation.uuid(taskId)), "body": .string(body), "client_record_id": .string(id), "status": .string("open"), "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self))], container: channelId)]
        }
    }

    public func sendMessage(id: String, threadId: String, channelId: String, body: String, mutationId: String, root: Bool, createdAt: Int, mentions: [CoreJSON] = [], metadata: CoreJSON = .object([:])) async throws -> CoreJSON {
        _ = try CoreValidation.uuid(id); _ = try CoreValidation.uuid(threadId); _ = try CoreValidation.uuid(channelId)
        _ = try CoreMessageMentions.validate(body: body, encoded: .array(mentions))
        guard !body.isEmpty, createdAt >= 0 else { throw FreshCoreError("invalid_message") }
        let input: CoreJSON = .object(["id": .string(id), "thread_id": .string(threadId), "channel_id": .string(channelId), "body": .string(body), "root": .bool(root), "mentions": .array(mentions), "metadata": metadata])
        return try await mutations.transact(intentId: mutationId, input: input) {
            try await app.requireBoundary()
            let tags = [["protocol", "flightdeck_pg_message_instruction"], ["workspace_id", app.boundary.workspaceId], ["app_npub", app.boundary.appNpub], ["record_id", id], ["channel_id", channelId], ["thread_id", threadId], ["body_sha256", SHA256Hex.of(body)]]
            let event = try await app.backend.signer.sign(NostrEventTemplate(kind: 33358, tags: tags, content: body, createdAt: createdAt))
            try await app.requireBoundary()
            guard NostrKeys.npub(publicKeyHex: event.pubkey) == app.boundary.signerNpub else { throw FreshCoreError("identity_changed") }
            let proof = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
            var operations: [CoreJSON] = []
            let rootId: String?
            if root {
                rootId = id
                operations.append(try insert("threads", id: threadId, data: ["source_message_id": .string(id), "activity_version": .string("1")], container: channelId))
            } else {
                let thread = try await app.read(table: "threads", key: threadId)
                guard thread.row["container_id"]?.text == channelId, let version = thread.row["row_version"]?.text,
                      let activity = thread.row["activity_version"]?.text.flatMap(Int64.init), activity < Int64.max else { throw FreshCoreError("message_thread_channel_mismatch") }
                rootId = thread.row["source_message_id"]?.text
                operations.append(.object(["kind": .string("row_update"), "table": .string("threads"), "key": .string(threadId), "expected_row_version": .string(version),
                    "data": .object(["activity_version": .string(String(activity + 1))])]))
            }
            var savedMetadata = metadata.fields ?? [:]; savedMetadata["mentions"] = .array(mentions)
            operations.append(try insert("messages", id: id, data: ["thread_id": .string(threadId), "thread_source_message_id": rootId.map(CoreJSON.string) ?? .null,
                "body": .string(body), "client_request_id": .string(mutationId), "instruction_event_json": .string(proof), "metadata_json": .string(String(decoding: try CoreJSON.object(["mentions": .array(mentions), "metadata": metadata]).canonicalData(), as: UTF8.self))], container: channelId))
            operations.append(try insert("message_signatures", id: CoreApplicationMutations.transactionId("signature:" + event.id, boundary: app.boundary), data: ["message_id": .string(id), "message_row_version": .string("1"), "event_id": .string(event.id), "signer_pubkey": .string(event.pubkey), "signature_hex": .string(event.sig), "event_kind": .integer(33358), "signed_at_seconds": .string(String(event.created_at)), "body_sha256": .string(SHA256Hex.of(body)), "signed_workspace_id": .string(app.boundary.workspaceId), "signed_channel_id": .string(channelId), "signed_thread_id": .string(threadId)], container: channelId))
            let directory = mentions.isEmpty ? nil : try await app.authority()
            for mention in mentions {
                guard let npub = mention["npub"]?.text, let kind = mention["type"]?.text, let label = mention["label"]?.text,
                      let member = directory?["members"]?.values?.first(where: { $0["npub"]?.text == npub }),
                      (member["kind"]?.text == "agent") == (kind == "agent") else { throw FreshCoreError("mention_recipient_unavailable") }
                let metadata: CoreJSON = .object(["source_event_id": .string(event.id), "source_row_version": .string("1"), "body_sha256": .string(SHA256Hex.of(body)), "source_author_npub": .string(app.boundary.signerNpub)])
                operations.append(try insert("message_mentions", id: CoreApplicationMutations.transactionId("mention:" + event.id + ":" + kind + ":" + npub, boundary: app.boundary), data: ["message_id": .string(id), "mentioned_actor_id": member["actor_id"]!, "mentioned_npub": .string(npub), "mention_kind": .string(kind), "label": .string(label), "metadata_json": .string(String(decoding: metadata.canonicalData(), as: UTF8.self))], container: channelId))
            }
            operations += try await attachmentOperations(message: id, channel: channelId, encoded: metadata["attachments"] ?? .array([]))
            return operations
        }
    }
    func sessionAssertion(_ session: CoreEditSession, table: String, id: String) throws -> CoreJSON {
        guard session.holderNpub == app.boundary.signerNpub else { throw FreshCoreError("edit_session_binding_mismatch") }
        return .object(["kind": .string("edit_session_assert"), "table": .string(table), "key": .string(id), "lease_id": .string(session.id), "lease_token": .string(session.token), "editor_session_id": .string(session.editorSessionId)])
    }
    /// Exact private source, head CAS, immutable version and publication commit together under the current edit lease.
    public func publishDocument(id: String, channelId: String, privateUploadId: String, objectId: String, versionId: String,
                                expectedVersion: String, title: String, bytes: Data, mutationId: String, session: CoreEditSession, contentType: String = "text/markdown") async throws -> CoreJSON {
        _ = try CoreValidation.uuid(id); _ = try CoreValidation.uuid(privateUploadId); _ = try CoreValidation.uuid(objectId); _ = try CoreValidation.uuid(versionId)
        guard let previous = Int64(expectedVersion), previous > 0, previous < 9_007_199_254_740_991 else { throw FreshCoreError("invalid_document_cas") }
        let logical: CoreJSON = .object(["doc": .string(id), "channel": .string(channelId), "upload": .string(privateUploadId), "object": .string(objectId), "version": .string(versionId), "expected": .string(expectedVersion), "title": .string(title), "hash": .string(SHA256Hex.of(bytes)), "type": .string(contentType), "session": session.proof])
        try await mutations.claimIntent(intentId: mutationId, logicalInput: logical)
        if let receipt = try await mutations.replay(intentId: mutationId) { return receipt }
        let current = try await app.read(table: "docs", key: id)
        guard current.row["container_id"]?.text == channelId, let activity = current.row["activity_version"]?.text.flatMap(Int64.init), activity < Int64.max else { throw FreshCoreError("invalid_document_activity") }
        // Field layout is app-owned, verified against the exact bundled declaration by the server.
        let head: CoreJSON = .object(["kind": .string("row_update"), "table": .string("docs"), "key": .string(id), "expected_row_version": .string(expectedVersion),
            "data": .object(["title": .string(title), "storage_object_id": .string(objectId), "sha256_hex": .string(SHA256Hex.of(bytes)), "size_bytes": .string(String(bytes.count)), "content_state": .string("ready"), "current_version_id": .string(versionId), "content_type": .string(contentType), "activity_version": .string(String(activity + 1))])])
        let version = try insert("doc_versions", id: versionId, data: ["doc_id": .string(id), "saved_row_version": .string(String(previous + 1)), "title": .string(title), "content_type": .string(contentType),
            "storage_object_id": .string(objectId), "sha256_hex": .string(SHA256Hex.of(bytes)), "size_bytes": .string(String(bytes.count))], container: channelId)
        let publication: CoreJSON = .object(["kind": .string("object_publish"), "source_table": .string("private_document_uploads"), "source_key": .string(privateUploadId), "object_id": .string(objectId), "table": .string("docs"), "key": .string(id)])
        let ops = [try sessionAssertion(session, table: "docs", id: id), version, head, publication]
        return try await mutations.transact(intentId: mutationId, input: .array(ops)) { ops }
    }
}
