import Foundation

extension WorkspaceEnrollmentBinding {
    func allowsReview(in context: HostBridgeContext, target: String, caller: String) -> Bool {
        enabled && agentNpub == target && caller != target && trustedAuthors.contains(caller)
            && origin == context.origin && workspaceId == context.workspace_id && appNpub == context.app_npub
    }
}

extension LocalAgentRegistry {
    /// All network reads use the requesting engine. The target contributes only a current
    /// trust decision and the stable activity identifier for the exact historical turn.
    func reviewSession(_ session: HostLaunchBridge.Session, message: String) async throws -> Data? {
        let c = session.context, caller = session.agentNpub
        guard let engine = engines[session.agentId], engine.identity.npub == caller,
              let channel = c.channel_id, let thread = c.thread_id, let workspace = c.workspace_id,
              isLowercaseUUID(channel), isLowercaseUUID(thread), isLowercaseUUID(workspace), isLowercaseUUID(message),
              let binding = try engine.db.listBindings().first(where: {
                  $0.enabled && $0.origin == c.origin && $0.workspaceId == workspace &&
                  $0.appNpub == c.app_npub && $0.agentNpub == caller
              }), session.authorized() else { return nil }
        let base = "/api/v4/flightdeck-pg/workspaces/\(workspace)"
        let data = try await engine.nstackClient.executeJSON(binding: binding, method: "GET", pathAndQuery: base + "/messages/\(message)")
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let m = envelope["message"] as? [String: Any], m["id"] as? String == message,
              m["workspace_id"] as? String == workspace, m["channel_id"] as? String == channel,
              m["thread_id"] as? String == thread, m["record_state"] as? String == "active",
              let author = m["created_by_actor_npub"] as? String,
              let metadata = m["metadata"] as? [String: Any],
              let job = metadata["ambulando_local_agent_job_id"] as? String, !job.isEmpty,
              let target = engines.values.first(where: { $0.identity.npub == author }) else { return nil }
        func trusted(_ id: String? = nil) throws -> Bool {
            guard engines[session.agentId] === engine, engines[target.agentKey] === target,
                  session.authorized(), !Task.isCancelled else { return false }
            return try target.db.listBindings().contains {
                (id == nil || $0.id == id) && $0.allowsReview(in: c, target: author, caller: caller)
            }
        }
        guard try trusted(), let a = try target.db.activity(jobId: job), try trusted(a.bindingId),
              a.turnId == job, a.channelId == channel, a.threadId == thread, isLowercaseUUID(a.activityId) else { return nil }
        let path = base + "/agent-activities?channel_id=\(channel)&thread_id=\(thread)&activity_id=\(a.activityId)&history_limit=200"
        let page = try await engine.nstackClient.executeJSON(binding: binding, method: "GET", pathAndQuery: path)
        guard let object = try JSONSerialization.jsonObject(with: page) as? [String: Any],
              let rows = object["agent_activities"] as? [[String: Any]], rows.count == 1, let row = rows.first,
              row["visibility"] as? String == "user_visible", row["workspace_id"] as? String == workspace,
              row["channel_id"] as? String == channel, row["thread_id"] as? String == thread,
              row["agent_npub"] as? String == author, row["turn_id"] as? String == job,
              row["activity_id"] as? String == a.activityId, try trusted(a.bindingId) else { return nil }
        let events = Self.publicReviewEvents(row, turn: job)
        var result: [String: Any] = ["message_id": message, "turn_id": job, "agent_npub": author,
                                     "trigger_message_id": a.triggerMessageId, "events": events, "history_limit": 200]
        for key in ["state", "label", "summary", "body", "created_at", "updated_at"] {
            result[key] = row[key] as? String
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    nonisolated static func publicReviewEvents(_ row: [String: Any], turn: String) -> [[String: Any]] {
        let history = row["commentary_history"] as? [[String: Any]] ?? []
        return history.compactMap { entry -> [String: Any]? in
            guard entry["visibility"] == nil || entry["visibility"] as? String == "user_visible",
                  entry["state"] == nil || entry["state"] as? String == "working",
                  entry["turn_id"] == nil || entry["turn_id"] as? String == turn,
                  entry["agent_activity_id"] == nil || entry["agent_activity_id"] as? String == row["id"] as? String,
                  let sequence = Int(String(describing: entry["sequence"] ?? "")), sequence >= 0 else { return nil }
            var event: [String: Any] = ["sequence": sequence]
            for key in ["label", "summary", "body", "created_at"] { event[key] = entry[key] as? String }
            return event
        }.sorted { ($0["sequence"] as? Int ?? 0) < ($1["sequence"] as? Int ?? 0) }
    }
}
