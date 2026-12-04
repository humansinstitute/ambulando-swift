import Foundation

extension CoreApplicationClient {
    /// An admitted event remains verifiable after an ordinary edit. History is read only under the current source ACL.
    func verifiedMessageEvent(_ current: CoreApplicationRow, eventId: String, authority: CoreJSON) async throws -> NostrEvent {
        guard current.table == "messages", !current.deleted else { throw FreshCoreError("agent_source_unavailable") }
        func verify(_ row: CoreJSON) -> NostrEvent? {
            guard row["id"]?.text == current.id, row["workspace_id"]?.text == boundary.workspaceId,
                  row["container_id"] == current.row["container_id"], row["thread_id"] == current.row["thread_id"], row["created_by_actor_id"] == current.row["created_by_actor_id"],
                  let encoded = row["instruction_event_json"]?.text, let event = try? JSONDecoder().decode(NostrEvent.self, from: Data(encoded.utf8)),
                  event.id == eventId, event.kind == 33358, event.content == row["body"]?.text, SignatureVerifier.verify(event),
                  authority["members"]?.values?.contains(where: { $0["actor_id"] == row["created_by_actor_id"] && $0["npub"]?.text == NostrKeys.npub(publicKeyHex: event.pubkey) }) == true else { return nil }
            for (key, value) in [("protocol", MessageInstructionSignature.protocolName), ("body_sha256", SHA256Hex.of(event.content)), ("workspace_id", boundary.workspaceId), ("app_npub", boundary.appNpub), ("record_id", current.id), ("channel_id", row["container_id"]!.text!), ("thread_id", row["thread_id"]!.text!)] {
                guard event.tags.filter({ $0.first == key }) == [[key, value]] else { return nil }
            }
            return event
        }
        if let event = verify(current.row) { return event }
        var after = "0"
        for _ in 0..<100 {
            let page = try await backend.send(path: base + rowSuffix("messages", current.id) + "/history", query: [URLQueryItem(name: "after_version", value: after), URLQueryItem(name: "limit", value: "10")], profile: schema.version)
            guard let revisions = page["revisions"]?.values, revisions.count <= 10, let more = page["has_more"]?.flag else { throw FreshCoreError("malformed_message_history") }
            for revision in revisions { if let row = revision["row"], let event = verify(row) { return event } }
            if !more { throw FreshCoreError("agent_source_unavailable") }
            guard let next = page["next_after_version"]?.text, let value = Int64(next), value > (Int64(after) ?? 0) else { throw FreshCoreError("malformed_message_history") }; after = next
        }
        throw FreshCoreError("message_history_limit")
    }
}
