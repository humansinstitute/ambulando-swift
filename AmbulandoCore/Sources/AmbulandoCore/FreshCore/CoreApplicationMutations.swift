import Foundation

/// Durable exact transaction intent. A response loss never causes new CAS values, signatures or IDs to be invented.
public actor CoreApplicationMutations {
    let app: CoreApplicationClient
    let store: LocalStore
    var busy = Set<String>()
    public init(app: CoreApplicationClient, store: LocalStore) { self.app = app; self.store = store }
    /// Local intent names may be descriptive; the generic wire contract always requires a canonical UUID.
    static func transactionId(_ intent: String, boundary: WorkspaceBoundary) -> String {
        if let id = try? CoreValidation.uuid(intent) { return id }
        let h = WorkspaceBoundary.digest([boundary.id, "core-transaction-v1", intent])
        return String(h.prefix(8)) + "-" + String(h.dropFirst(8).prefix(4)) + "-4" + String(h.dropFirst(13).prefix(3)) + "-a" + String(h.dropFirst(17).prefix(3)) + "-" + String(h.dropFirst(20).prefix(12))
    }
    public func claimIntent(intentId: String, logicalInput: CoreJSON) async throws {
        guard CoreValidation.token(intentId) else { throw FreshCoreError("invalid_mutation_id") }
        try await app.requireBoundary()
        let key = "ambulando.core.logical-intent.v1:" + app.boundary.id + ":" + SHA256Hex.of(Data(intentId.utf8))
        let fingerprint = try SHA256Hex.of(logicalInput.canonicalData())
        if try await store.writer.compareAndSetCoreState(key, expected: nil, replacement: fingerprint) { return }
        guard try await store.reader.state(key) == fingerprint else { throw FreshCoreError("mutation_intent_reused", status: 409) }
    }
    public func replay(intentId: String) async throws -> CoreJSON? {
        guard CoreValidation.token(intentId) else { throw FreshCoreError("invalid_mutation_id") }
        try await app.requireBoundary()
        let key = "ambulando.core.intent.v1:" + app.boundary.id + ":" + SHA256Hex.of(Data(intentId.utf8))
        guard let saved = try await store.reader.state(key) else { return nil }
        let value = try CoreJSON.parse(Data(saved.utf8))
        guard let body = value["body"], body["client_mutation_id"]?.text == Self.transactionId(intentId, boundary: app.boundary) else { throw FreshCoreError("invalid_mutation_state") }
        return try await submitFrozen(key: key, saved: saved, envelope: value, body: body, intentId: intentId)
    }
    public func transact(intentId: String, input: CoreJSON, prepare: @Sendable () async throws -> [CoreJSON]) async throws -> CoreJSON {
        guard CoreValidation.token(intentId), busy.insert(intentId).inserted else { throw FreshCoreError("mutation_in_progress") }
        defer { busy.remove(intentId) }
        try await app.requireBoundary()
        let key = "ambulando.core.intent.v1:" + app.boundary.id + ":" + SHA256Hex.of(Data(intentId.utf8))
        let fingerprint = try SHA256Hex.of(input.canonicalData())
        var saved = try await store.reader.state(key)
        if saved == nil {
            let graph = try await app.graph()
            guard let revision = graph["access_revision"]?.text else { throw FreshCoreError("missing_access_revision") }
            let operations = try await prepare()
            guard !operations.isEmpty, operations.count <= 100 else { throw FreshCoreError("atomic_operation_limit") }
            let body = CoreJSON.object(["client_mutation_id": .string(Self.transactionId(intentId, boundary: app.boundary)), "expected_access_revision": .string(revision), "ops": .array(operations)])
            let envelope = CoreJSON.object(["fingerprint": .string(fingerprint), "body": body])
            let encoded = String(decoding: try envelope.canonicalData(), as: UTF8.self)
            try await app.requireBoundary()
            if try await store.writer.compareAndSetCoreState(key, expected: nil, replacement: encoded) { saved = encoded }
            else { saved = try await store.reader.state(key) }
        }
        try await app.requireBoundary()
        guard let saved else { throw FreshCoreError("mutation_state_conflict") }
        let envelope = try CoreJSON.parse(Data(saved.utf8))
        guard envelope["fingerprint"]?.text == fingerprint, let body = envelope["body"], body["client_mutation_id"]?.text == Self.transactionId(intentId, boundary: app.boundary) else { throw FreshCoreError("mutation_intent_reused") }
        let bytes = try body.canonicalData()
        guard bytes.count <= 1_000_000 else { throw FreshCoreError("atomic_request_limit") }
        return try await submitFrozen(key: key, saved: saved, envelope: envelope, body: body, intentId: intentId)
    }
    private func submitFrozen(key: String, saved: String, envelope: CoreJSON, body: CoreJSON, intentId: String) async throws -> CoreJSON {
        let result: CoreJSON
        do { result = try await app.send("POST", "/resources/transaction", raw: body.canonicalData()) }
        catch let error as FreshCoreError where error.status == 409 && error.code == "resource_access_conflict" {
            // This documented rejection precedes all writes and receipt creation. Refresh only the authority pin,
            // preserving CAS versions, row IDs, durable message proofs, objects and edit-session assertions.
            let graph = try await app.graph()
            guard let revision = graph["access_revision"]?.text, var fields = body.fields, var retained = envelope.fields else { throw FreshCoreError("invalid_mutation_state") }
            fields["expected_access_revision"] = .string(revision)
            let refreshed = CoreJSON.object(fields); retained["body"] = refreshed
            let encoded = String(decoding: try CoreJSON.object(retained).canonicalData(), as: UTF8.self)
            try await app.requireBoundary()
            guard try await store.writer.compareAndSetCoreState(key, expected: saved, replacement: encoded) else { throw FreshCoreError("mutation_state_conflict") }
            result = try await app.send("POST", "/resources/transaction", raw: refreshed.canonicalData())
        }
        guard result["status"]?.text == "committed", result["client_mutation_id"]?.text == Self.transactionId(intentId, boundary: app.boundary) else { throw FreshCoreError("malformed_transaction_receipt") }
        return result
    }
}

public struct CoreEditSession: Codable, Sendable, Equatable {
    public let id: String
    public let token: String
    public let editorSessionId: String
    public let holderNpub: String
    public let expiresAt: String
    public let mode: String
    public var proof: CoreJSON { .object(["lease_id": .string(id), "lease_token": .string(token), "editor_session_id": .string(editorSessionId)]) }
    init(_ value: CoreJSON) throws {
        guard let id = value["id"]?.text, let token = value["lease_token"]?.text, !token.isEmpty, token.utf8.count <= 256,
              let editor = value["editor_session_id"]?.text, CoreValidation.token(editor), let holder = value["holder_actor_npub"]?.text,
              let expires = value["expires_at"]?.text, ISO8601DateFormatter().date(from: expires) != nil || Self.fractional.date(from: expires) != nil,
              let mode = value["mode"]?.text, ["exclusive", "concurrent"].contains(mode) else { throw FreshCoreError("malformed_edit_session") }
        self.id = try CoreValidation.uuid(id); self.token = token; editorSessionId = editor; holderNpub = try CoreValidation.npub(holder); expiresAt = expires; self.mode = mode
    }
    private static var fractional: ISO8601DateFormatter { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }
}

extension CoreApplicationClient {
    func rowSuffix(_ table: String, _ key: String) throws -> String {
        _ = try schema.table(table); guard CoreValidation.token(key) else { throw TowerError.unsafePath }
        return "/tables/\(table)/rows/\(key)"
    }
    public func acquireEditSession(table: String, key: String, editorSessionId: String, mutationId: String,
                                   mode: String = "exclusive", ttl: Int = 120, takeoverLeaseId: String? = nil) async throws -> CoreEditSession {
        guard CoreValidation.token(editorSessionId), CoreValidation.token(mutationId), ["exclusive", "concurrent"].contains(mode), (1...300).contains(ttl) else { throw FreshCoreError("invalid_edit_session_request") }
        var fields: [String: CoreJSON] = ["editor_session_id": .string(editorSessionId), "mode": .string(mode), "ttl_seconds": .integer(Int64(ttl)), "client_mutation_id": .string(mutationId)]
        if let takeoverLeaseId { fields["expected_lease_id"] = .string(try CoreValidation.uuid(takeoverLeaseId)) }
        let result = try await send("POST", rowSuffix(table, key) + "/edit-sessions/acquire", .object(fields))
        guard let raw = result["session"] else { throw FreshCoreError("malformed_edit_session") }
        let session = try CoreEditSession(raw)
        guard session.editorSessionId == editorSessionId, session.holderNpub == boundary.signerNpub, session.mode == mode else { throw FreshCoreError("edit_session_binding_mismatch") }
        return session
    }
    public func renewEditSession(table: String, key: String, session: CoreEditSession, mutationId: String, ttl: Int = 120) async throws -> CoreEditSession {
        guard CoreValidation.token(mutationId), (1...300).contains(ttl), session.holderNpub == boundary.signerNpub else { throw FreshCoreError("invalid_edit_session_request") }
        let value = try await send("POST", rowSuffix(table, key) + "/edit-sessions/\(session.id)/renew",
                                   .object(["lease_token": .string(session.token), "client_mutation_id": .string(mutationId), "ttl_seconds": .integer(Int64(ttl))]))
        guard let raw = value["session"] else { throw FreshCoreError("malformed_edit_session") }
        let renewed = try CoreEditSession(raw)
        guard renewed.id == session.id, renewed.editorSessionId == session.editorSessionId, renewed.holderNpub == session.holderNpub else { throw FreshCoreError("edit_session_binding_mismatch") }
        return renewed
    }
    public func releaseEditSession(table: String, key: String, session: CoreEditSession, mutationId: String) async throws {
        guard CoreValidation.token(mutationId), session.holderNpub == boundary.signerNpub else { throw FreshCoreError("invalid_edit_session_request") }
        let value = try await send("POST", rowSuffix(table, key) + "/edit-sessions/\(session.id)/release", .object(["lease_token": .string(session.token), "client_mutation_id": .string(mutationId)]))
        guard value["released"]?.flag == true else { throw FreshCoreError("edit_session_release_unconfirmed") }
    }
    /// Bytes must bind to an existing actor-private row. A failed canonical CAS can never expose this origin to readers.
    public func stagePrivateObject(table: String, key: String, mutationId: String, bytes: Data, fileName: String, contentType: String) async throws -> CoreJSON {
        let declaration = try schema.table(table)
        guard declaration["policy"]?["mode"]?.text == "owner_only", !bytes.isEmpty, bytes.count <= 8 * 1024 * 1024,
              (try? CoreValidation.uuid(mutationId)) != nil, !fileName.isEmpty, fileName.utf16.count <= 128, !fileName.contains(where: { "\r\n\0".contains($0) }), contentType.range(of: "^[a-z0-9.+-]+/[a-z0-9.+-]+$", options: .regularExpression) != nil else { throw FreshCoreError("private_object_request_invalid") }
        let suffix = try rowSuffix(table, key) + "/objects"
        let prepared = try await send("POST", suffix, .object(["client_mutation_id": .string(mutationId), "sha256_hex": .string(SHA256Hex.of(bytes)),
            "size_bytes": .integer(Int64(bytes.count)), "file_name": .string(fileName), "content_type": .string(contentType)]))
        guard let id = prepared["object_id"]?.text else { throw FreshCoreError("malformed_object_prepare") }
        _ = try CoreValidation.uuid(id)
        let result = try await backend.exchange(method: "PUT", path: base + suffix + "/" + id, body: bytes, profile: schema.version, contentType: contentType)
        guard (200..<300).contains(result.status) else { throw FreshCoreError((try? CoreJSON.parse(result.body))?["code"]?.text ?? "object_upload_failed", status: result.status) }
        return prepared
    }
    public func object(table: String, key: String, objectId: String, sha256: String, size: Int) async throws -> Data {
        guard CoreValidation.hash(sha256), (1...(8 * 1024 * 1024)).contains(size) else { throw FreshCoreError("invalid_object_integrity") }
        let suffix = try rowSuffix(table, key) + "/objects/" + CoreValidation.uuid(objectId)
        let result = try await backend.exchange(method: "GET", path: base + suffix, profile: schema.version)
        guard result.status == 200 else { throw FreshCoreError("object_unavailable", status: result.status) }
        guard result.body.count == size, SHA256Hex.of(result.body) == sha256 else { throw FreshCoreError("object_integrity_mismatch") }
        return result.body
    }
}
