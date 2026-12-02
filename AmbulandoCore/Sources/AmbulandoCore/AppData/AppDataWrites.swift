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
    func markViewedGeneric(_ item: WriteItem, client c: AppDataClient, profile: AppDataProfile = .v52) async throws -> WriteOutcome {
        let resources = ((item.payloadObject["resources"] as? [[String: Any]]) ?? []).prefix(500)
        guard !resources.isEmpty else { return .done(WriteAcknowledgement()) }
        var ack = WriteAcknowledgement()
        for (index, resource) in resources.enumerated() {
            guard let type = resource["resource_type"] as? String, let id = (resource["resource_id"] as? String)?.lowercased(),
                  // File state is held (no exact activity token can be built from existing reads) and the legacy table's enum rejects it.
                  let kind = ViewStateRecord.ResourceType(rawValue: type), kind != .file,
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
                if profile.hasInbox {
                    // Release 2: the read also ends an unread override it covers and moves the inbox token, in the same write.
                    let row = rows.first.flatMap(AppDataInbox.Row.init)
                    guard case .write(let plan) = try AppDataInbox.plan(.view(observed: Int64(wanted)), existing: row, expectedInboxVersion: 0,
                                                                         resource: .init(type: type, id: id, scopeId: scope, channelId: channel), mutationId: mutation) else { settled = true; break }
                    switch try await c.write(plan) {
                    case .committed: settled = true
                    case .conflict, .constraintViolation: continue
                    case .failed(409, "monotonic_violation", _): settled = true
                    case .failed(409, "mutation_id_reused", _): continue
                    case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "mark this read")
                    }
                    continue
                }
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

    /// Done, Undo and Mark unread of an activated workspace: the app-owned command planned over the actor-private generic row. The row is
    /// read, the command is decided against the token the card showed, and the write is a row-version CAS with a receipt. A changed token
    /// is a domain conflict that adopts the stored state; a plain row-version race (a watermark moved) is replanned against the new row.
    func inboxStateGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let p = item.payloadObject
        guard let type = p["resource_type"] as? String, let id = (p["resource_id"] as? String)?.lowercased(),
              let kind = ViewStateRecord.ResourceType(rawValue: type), kind != .file else {
            return .permanent(status: nil, code: "inbox_not_supported", message: "This kind of update has no personal inbox state yet.")
        }
        guard let state = try await store.reader.viewState(workspaceId: item.workspaceId, type: kind, id: id), let scope = state.scopeId, let channel = state.channelId else {
            return .permanent(status: nil, code: nil, message: "This update is not available here.")
        }
        let command: AppDataInbox.Command
        if let value = p["dismissed_activity_version"] {
            command = value is NSNull ? .restore : .dismiss(observed: Int64(flexibleInt(value) ?? state.activityVersion))
        } else if p["unread"] as? Bool == true {
            command = .markUnread(observed: Int64(state.activityVersion))
        } else { return .permanent(status: nil, code: nil, message: "Missing inbox change.") }
        let expected = flexibleInt(p["expected_inbox_version"]) ?? 0
        func authoritative(_ row: AppDataInbox.Row?) -> WriteOutcome {
            var next = ViewStateRecord(workspaceId: state.workspaceId, resourceType: state.resourceType, resourceId: state.resourceId, scopeId: state.scopeId,
                                       channelId: state.channelId, activityVersion: state.activityVersion,
                                       viewedActivityVersion: max(state.viewedActivityVersion, row.map { Int($0.viewed) } ?? 0),
                                       attentionActivityVersion: state.attentionActivityVersion, mentionActivityVersion: state.mentionActivityVersion,
                                       channelMentionsOnly: state.channelMentionsOnly, rowVersion: state.rowVersion, updatedAt: state.updatedAt)
            next.attentionEligible = state.attentionEligible
            next.setInbox(row?.inboxVersion ?? 0, dismissedThrough: row?.dismissedThrough.map(Int.init), unreadOverride: row?.unreadOverride.map(Int.init))
            var ack = WriteAcknowledgement(); ack.viewStates = [next]; ack.viewStatesAuthoritative = true
            return .done(ack)
        }
        for attempt in 0..<4 {
            let rows = try await c.queryPage(.resourceViewState, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, id)], limit: 5).upserts
            let existing = rows.first.flatMap(AppDataInbox.Row.init)
            // The first request of an item keeps its id (a lost response replays its receipt); a rebased request gets a new one.
            let mutation = "\(item.id)" + (attempt == 0 ? "" : ".r\(attempt)")
            switch try AppDataInbox.plan(command, existing: existing, expectedInboxVersion: expected, resource: .init(type: type, id: id, scopeId: scope, channelId: channel),
                                         mutationId: mutation) {
            case .noop, .conflict: return authoritative(existing)
            case .write(let plan):
                switch try await c.write(plan) {
                case .committed(let row, _): return authoritative(row.flatMap(AppDataInbox.Row.init) ?? existing)
                case .conflict, .constraintViolation, .failed(409, "mutation_id_reused", _): continue
                case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "change this update")
                }
            }
        }
        return .retryable(status: 409, code: "view_state_conflict", message: "Your inbox changed on another device; will retry.")
    }
}
