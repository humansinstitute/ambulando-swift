import Foundation

/// Queued read-position writes for a workspace whose capabilities route says `resource_view_state` is generic. The durable queue,
/// its ordering and its isolation by connection/workspace are unchanged; only the wire differs. Every write is a CAS (`expected_row_version`) with an idempotent
/// client mutation id, so a retry after a lost response replays its receipt instead of applying twice.
extension WriteSender {
    static func suspended(_ what: String) -> WriteOutcome {
        .retryable(status: 503, code: "app_data_suspended", message: "\(what) are unavailable in this workspace right now; will retry.")
    }

    /// A failure answered by App Data, classified like every other queued write (401 retries, 402 is a hosting block, 429/5xx retry).
    static func classifyGeneric(status: Int, code: String?, attempts: Int, what: String) -> WriteOutcome {
        if status == 402 {
            return .permanent(status: 402, code: code, message: "This workspace's hosting is paused, so changes can't be saved right now.")
        }
        if status == 413 { return .permanent(status: 413, code: code, message: "This change is too large to save.") }
        let body = (try? JSONSerialization.data(withJSONObject: ["code": code ?? ""])) ?? Data()
        return classify(status: status, body: body, attempts: attempts, what: what)
    }

    /// Records read positions. The wire needs each resource's scope, channel and activity version, which the typed route derived
    /// on the server; they come from the cached view state of that resource. A resource the cache does not know yet is skipped
    /// (its next view re-sends it) rather than guessed.
    func markViewedGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let resources = ((item.payloadObject["resources"] as? [[String: Any]]) ?? []).prefix(500)
        guard !resources.isEmpty else { return .done(WriteAcknowledgement()) }
        var ack = WriteAcknowledgement()
        for (index, resource) in resources.enumerated() {
            guard let type = resource["resource_type"] as? String, let id = (resource["resource_id"] as? String)?.lowercased(),
                  let kind = ViewStateRecord.ResourceType(rawValue: type),
                  let state = try await store.reader.viewState(workspaceId: item.workspaceId, type: kind, id: id), let scope = state.scopeId, let channel = state.channelId else { continue }
            let wanted = flexibleInt(resource["viewed_activity_version"]) ?? state.activityVersion
            var settled = false
            for attempt in 0..<3 where !settled {
                let rows = try await c.queryPage(.resourceViewState, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, id)], limit: 5).upserts
                let existing = rows.first.flatMap { row -> AppDataPlanner.ExistingView? in
                    guard let t = row.typedObject, let v = Int(row.rowVersion) else { return nil }
                    return AppDataPlanner.ExistingView(id: row.id, rowVersion: v, viewed: String(describing: t["viewed_activity_version"] ?? "0"))
                }
                let mutation = "\(item.id).\(index)" + (attempt == 0 ? "" : ".r\(attempt)")
                guard let plan = try AppDataPlanner.viewAdvance(existing: existing, type: type, resourceId: id, scopeId: scope, channelId: channel, activityVersion: String(wanted), mutationId: mutation) else { settled = true; break }
                switch try await c.write(plan) {
                case .committed: settled = true
                // The watermark is monotonic, so a lost race is simply planned again against the newer row.
                case .conflict, .constraintViolation: continue
                // The server already holds a larger watermark: this read is covered.
                case .failed(409, "monotonic_violation", _): settled = true
                case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "mark this read")
                }
            }
            if !settled { return .retryable(status: 409, code: "view_state_conflict", message: "Your read position changed on another device; will retry.") }
            var advanced = ViewStateRecord(workspaceId: state.workspaceId, resourceType: state.resourceType, resourceId: state.resourceId, scopeId: state.scopeId,
                                           channelId: state.channelId, activityVersion: state.activityVersion, viewedActivityVersion: max(wanted, state.viewedActivityVersion),
                                           attentionActivityVersion: state.attentionActivityVersion, mentionActivityVersion: state.mentionActivityVersion,
                                           channelMentionsOnly: state.channelMentionsOnly, rowVersion: state.rowVersion, updatedAt: state.updatedAt)
            advanced.copyInbox(from: state)
            ack.viewStates.append(advanced)
        }
        return .done(ack)
    }
}
