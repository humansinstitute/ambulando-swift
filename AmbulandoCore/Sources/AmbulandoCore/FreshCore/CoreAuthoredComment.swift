import Foundation

enum CoreAuthoredComment {
    static func mentions(_ body: String) throws -> [CoreJSON] {
        let entries = MentionCodec.segments(body).compactMap { segment -> CoreJSON? in
            guard case .mention(let mention) = segment else { return nil }
            return .object(["type": .string(mention.type.rawValue), "npub": .string(mention.npub), "label": .string(mention.label)])
        }
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0["type"]!.text! + ":" + $0["npub"]!.text!).inserted }
        guard !unique.contains(where: { $0["type"]?.text == "agent" }) else { throw FreshCoreError("agent_comment_execution_unavailable") }
        return try CoreMessageMentions.validate(body: body, encoded: .array(unique))
    }
    static func metadata(app: CoreApplicationClient, table: String, id: String, parent: String, channel: String, version: String,
                         body: String, original: CoreJSON, mentions: [CoreJSON]) async throws -> CoreJSON {
        guard !mentions.contains(where: { $0["type"]?.text == "agent" }) else { throw FreshCoreError("agent_comment_execution_unavailable") }
        _ = try CoreMessageMentions.validate(body: body, encoded: .array(mentions))
        guard ["task_comments", "doc_comments", "file_comments"].contains(table), Int64(version).map({ $0 > 0 && String($0) == version }) == true else { throw FreshCoreError("invalid_comment_proof_context") }
        let tags = [["protocol", MessageInstructionSignature.protocolName], ["purpose", "ambulando_comment_v1"], ["workspace_id", app.boundary.workspaceId], ["app_npub", app.boundary.appNpub],
            ["record_id", id], ["source_table", table], ["parent_id", parent], ["channel_id", channel], ["source_row_version", version], ["body_sha256", SHA256Hex.of(body)]]
        try await app.requireBoundary()
        let event = try await app.backend.signer.sign(NostrEventTemplate(kind: 33358, tags: tags, content: body))
        try await app.requireBoundary()
        guard NostrKeys.npub(publicKeyHex: event.pubkey) == app.boundary.signerNpub else { throw FreshCoreError("identity_changed") }
        var detached = try CoreJSON.parse(JSONEncoder().encode(event)).fields!
        detached["content"] = nil
        var fields = original.fields ?? [:]
        fields["mentions"] = .array(mentions)
        fields["authored_comment_v1"] = .object(["version": .integer(1), "event": .object(detached)])
        let metadata = CoreJSON.object(fields)
        guard try metadata.canonicalData().count <= 32_768 else { throw FreshCoreError("comment_metadata_limit") }
        return metadata
    }
    static func verify(row: CoreJSON, table: String, boundary: WorkspaceBoundary, authority: CoreJSON, eventId: String? = nil) throws -> NostrEvent {
        guard let text = row["metadata_json"]?.text, let metadata = try? CoreJSON.parse(Data(text.utf8)), metadata["authored_comment_v1"]?["version"]?.number == 1,
              var proof = metadata["authored_comment_v1"]?["event"]?.fields, Set(proof.keys) == ["id", "pubkey", "created_at", "kind", "tags", "sig"], proof["content"] == nil, let body = row["body"]?.text,
              let id = row["id"]?.text, let channel = row["container_id"]?.text, let version = row["row_version"]?.text,
              let parent = row[table == "task_comments" ? "task_id" : table == "doc_comments" ? "doc_id" : "file_id"]?.text else { throw FreshCoreError("comment_proof_invalid") }
        proof["content"] = .string(body)
        let event = try JSONDecoder().decode(NostrEvent.self, from: CoreJSON.object(proof).canonicalData())
        guard event.kind == 33358, SignatureVerifier.verify(event), eventId == nil || event.id == eventId,
              let actor = authority["members"]?.values?.first(where: { $0["npub"]?.text == NostrKeys.npub(publicKeyHex: event.pubkey) })?["actor_id"]?.text,
              row["updated_by_actor_id"]?.text == actor else { throw FreshCoreError("comment_author_proof_invalid") }
        let expected = ["protocol": MessageInstructionSignature.protocolName, "purpose": "ambulando_comment_v1", "workspace_id": boundary.workspaceId, "app_npub": boundary.appNpub,
            "record_id": id, "source_table": table, "parent_id": parent, "channel_id": channel, "source_row_version": version, "body_sha256": SHA256Hex.of(body)]
        for (key, value) in expected { guard event.tags.filter({ $0.first == key }) == [[key, value]] else { throw FreshCoreError("comment_proof_invalid") } }
        _ = try CoreMessageMentions.validate(body: body, encoded: metadata["mentions"] ?? .array([]))
        return event
    }
}
