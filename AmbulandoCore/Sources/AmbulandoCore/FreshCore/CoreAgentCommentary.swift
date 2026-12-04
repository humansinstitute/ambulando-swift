import Foundation

extension CoreAgents {
    /// Immutable public summaries have their own signed sequence, independent of lifecycle updates.
    func commentary(_ row: CoreApplicationRow, parent: CoreApplicationRow, binding: CoreAgentBinding, channel: String) throws -> CoreJSON {
        guard !row.deleted, row.row["workspace_id"]?.text == app.boundary.workspaceId,
              let text = row.row["metadata_json"]?.text, let proof = try CoreJSON.parse(Data(text.utf8))["runtime_event"],
              let event = try? JSONDecoder().decode(NostrEvent.self, from: proof.canonicalData()), event.kind == 33358, SignatureVerifier.verify(event),
              let t = try CoreJSON.parse(Data(event.content.utf8), limit: 8192).values, t.count == 20,
              t[0].text == "ambulando-agent-commentary-v1", t[1].text == app.boundary.workspaceId, t[2].text == app.boundary.appNpub,
              t[3].text == binding.connection.id, t[4].text == binding.roster.id, t[5] == binding.producer["id"],
              t[6].text.flatMap(Int64.init).map({ $0 > 0 }) == true, t[7].text == channel, t[8] == parent.row["thread_id"],
              t[11].text == parent.id, t[12] == parent.row["activity_id"], t[14].text == row.id, t[15] == row.row["sequence"],
              ["tool", "commentary"].contains(t[16].text ?? ""), ["started", "completed", "failed", "progress"].contains(t[17].text ?? ""),
              t[18] == .null || t[18].text != nil, t[19].text == SHA256Hex.of(row.row["body"]?.text ?? ""),
              row.row["activity_id"]?.text == parent.id, row.row["container_id"] == binding.producer["id"],
              row.row["created_by_actor_id"]?.text == binding.runtimeActor,
              NostrKeys.npub(publicKeyHex: event.pubkey) == binding.roster.row["runtime_actor_npub"]?.text,
              let parentText = parent.row["metadata_json"]?.text,
              let parentProof = try CoreJSON.parse(Data(parentText.utf8))["runtime_event"], let content = parentProof["content"]?.text,
              let p = try CoreJSON.parse(Data(content.utf8)).values, p.count == 18,
              t[9] == p[8], t[10] == p[9], t[13] == p[11] else { throw FreshCoreError("agent_commentary_proof_invalid") }
        let tags = ["protocol": MessageInstructionSignature.protocolName, "purpose": "ambulando_agent_commentary_v1", "body_sha256": SHA256Hex.of(event.content), "workspace_id": app.boundary.workspaceId, "app_npub": app.boundary.appNpub, "record_id": row.id, "channel_id": channel, "thread_id": t[8].text!]
        for (key, value) in tags { guard event.tags.filter({ $0.first == key }) == [[key, value]] else { throw FreshCoreError("agent_commentary_proof_invalid") } }
        guard let sequence = t[15].text.flatMap(Int64.init), sequence > 0 else { throw FreshCoreError("agent_commentary_proof_invalid") }
        return .object(["agent_activity_id": .string(parent.id), "turn_id": t[13], "sequence": .integer(sequence), "delivery_cursor": .string(String(sequence)), "visibility": .string("user_visible"), "body": row.row["body"] ?? .string(""), "created_at": row.row["created_at"] ?? .string("")])
    }
    func history(parent: CoreApplicationRow, channel: String, graph: CoreJSON, authority: CoreJSON, after: String?, limit: Int) async throws -> (entries: [CoreJSON], through: Int64, head: Int64) {
        guard let head = parent.row["commentary_head_seq"]?.text.flatMap(Int64.init), head >= 0,
              let cursor = Int64(after ?? "0"), cursor >= 0, cursor <= head else { throw FreshCoreError("invalid_commentary_cursor") }
        let rosterId = try CoreJSON.parse(Data(parent.row["metadata_json"]!.text!.utf8))["runtime_event"]!["content"]!.text!
        let tuple = try CoreJSON.parse(Data(rosterId.utf8)).values!
        let roster = try await app.read(table: "workspace_agents", key: tuple[4].text!)
        let binding = try await binding(roster, graph: graph, authority: authority)
        guard limit > 0, cursor < head else { return ([], cursor, head) }
        let predicates: [CoreJSON] = [("activity_id", "eq", parent.id), ("sequence", "gt", String(cursor)), ("sequence", "lte", String(head))].map { .object(["column": .string($0.0), "op": .string($0.1), "value": .string($0.2)]) }
        let page = try await app.send("POST", "/tables/agent_activity_commentary/query", .object(["where": .array(predicates), "order": .array([.object(["column": .string("sequence"), "direction": .string("asc")])]), "limit": .integer(Int64(min(200, limit))), "after": .null]))
        guard let rows = page["rows"]?.values, rows.count <= min(200, limit) else { throw FreshCoreError("malformed_commentary_page") }
        var entries: [CoreJSON] = [], through = cursor
        for raw in rows {
            try app.schema.validate(row: raw, table: "agent_activity_commentary", workspace: app.boundary.workspaceId, actor: nil)
            guard through < Int64.max, raw["sequence"]?.text == String(through + 1) else { throw FreshCoreError("commentary_sequence_gap") }
            entries.append(try commentary(.init(table: "agent_activity_commentary", row: raw, operation: "upsert"), parent: parent, binding: binding, channel: channel)); through += 1
        }
        guard through > cursor else { throw FreshCoreError("commentary_sequence_gap") }
        return (entries, through, head)
    }
}
