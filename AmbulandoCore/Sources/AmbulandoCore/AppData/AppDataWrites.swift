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

    /// The cached view state of a file, held while no selection is approved or its activity has no fresh complete capture. A held file command is
    /// retried later with its exact attempt; it never fails permanently and never blocks the other records of the same item.
    static var fileInboxHeld: WriteOutcome { .retryable(status: 503, code: "file_inbox_unavailable", message: "File updates are being refreshed; will retry.") }

    /// Records read positions. The wire needs each resource's scope, channel and activity version, which the typed route derived
    /// on the server; they come from the cached view state of that resource. A resource the cache does not know yet is skipped
    /// (its next view re-sends it) rather than guessed. Release 2 stores each decided request durably before sending it.
    func markViewedGeneric(_ item: WriteItem, client c: AppDataClient, profile: AppDataProfile = .v52) async throws -> WriteOutcome {
        let resources = ((item.payloadObject["resources"] as? [[String: Any]]) ?? []).prefix(500)
        guard !resources.isEmpty else { return .done(WriteAcknowledgement()) }
        var ack = WriteAcknowledgement()
        var frozen = AppDataFrozenPlans(try await store.reader.writeItem(id: item.id)?.request ?? item.request)
        var heldFile = false
        for (index, resource) in resources.enumerated() {
            guard let type = resource["resource_type"] as? String, let id = (resource["resource_id"] as? String)?.lowercased(),
                  let kind = ViewStateRecord.ResourceType(rawValue: type) else { continue }
            var witnessed: Int?
            if kind == .file {
                // File state travels in its own partition, only with release 2, an approved selection and a fresh complete capture.
                guard profile.hasInbox, AppDataSourceSelections.files != nil, let witness = await AppDataSourceTokens.shared.witness(id) else { heldFile = true; continue }
                witnessed = witness.generation
            }
            guard let state = try await store.reader.viewState(workspaceId: item.workspaceId, type: kind, id: id), let scope = state.scopeId, let channel = state.channelId else { continue }
            let wanted = flexibleInt(resource["viewed_activity_version"]) ?? state.activityVersion
            let key = "\(index)"
            var settled = false
            var written: AppDataInbox.Row?     // the row as the server stored it after THIS read's write (release 2), so the local inbox token follows it
            for attempt in 0..<3 where !settled {
                let rows = try await c.queryPage(kind == .file ? .fileResourceViewState : .resourceViewState, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, id)], limit: 5).upserts
                if profile.hasInbox {
                    // The canonical row as read now. If nothing needs writing (already read, current token) it is still the truth the card must show.
                    written = rows.first.flatMap(AppDataInbox.Row.init)
                    // Release 2: the read also ends an unread override it covers and moves the inbox token, in the same write.
                    let plan: AppDataPlan
                    if let again = frozen.plan(key) {                       // an earlier attempt of this item: resend exactly what was stored
                        guard frozen.profile(key) == c.context.profile else { return Self.suspended("Read marks") }   // same profile header as the first send, or hold
                        // A file read decided under one provider selection is never reinterpreted under another: hold the original bytes.
                        if kind == .file, frozen.selection(key) != AppDataSourceSelections.files?.identity { return Self.fileInboxHeld }
                        plan = again
                    }
                    else {
                        let mutation = "\(item.id).\(index)" + (attempt == 0 ? "" : ".r\(attempt)")
                        guard case .write(let decided) = try AppDataInbox.plan(.view(observed: Int64(wanted)), existing: rows.first.flatMap(AppDataInbox.Row.init), expectedInboxVersion: 0,
                                                                              resource: .init(type: type, id: id, scopeId: scope, channelId: channel), mutationId: mutation) else { settled = true; break }
                        try frozen.set(key, decided, profile: c.context.profile, selection: kind == .file ? AppDataSourceSelections.files?.identity : nil)
                        try await store.writer.replaceFrozenRequest(id: item.id, request: try frozen.encoded())   // durable BEFORE the send
                        plan = decided
                    }
                    // The capture must still be the one this read was decided under, checked again after every await and right before the send.
                    if let witnessed, !(await AppDataSourceTokens.shared.stillCurrent(id, generation: witnessed)) { return Self.fileInboxHeld }
                    switch try await c.write(plan) {
                    case .committed(let row, _):
                        settled = true
                        // The committed row when the reply carries one; otherwise a canonical reread. Never the old local copy.
                        if let parsed = row.flatMap(AppDataInbox.Row.init) { written = parsed }
                        else { written = (try? await c.queryPage(kind == .file ? .fileResourceViewState : .resourceViewState, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, id)], limit: 5))?.upserts.first.flatMap(AppDataInbox.Row.init) }
                    // Explicit rejections only: the stored request is obsolete, so the next pass decides and stores a new one with a new id.
                    case .failed(409, "mutation_id_reused", _): return .conflict(message: "This read was already recorded differently. It will be checked again.")
                    case .conflict, .constraintViolation: frozen.clear(key); try await store.writer.replaceFrozenRequest(id: item.id, request: try frozen.encoded()); continue
                    case .failed(409, "monotonic_violation", _): settled = true
                    case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "mark this read")
                    }
                    continue
                }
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
            // A read that ended an unread override moved the stored inbox token. Carrying the old local token would make the person's next Done or Mark unread look stale
            // (a conflict that only adopts the stored state), so the acknowledgement brings the stored inbox state back with it.
            if profile.hasInbox {
                if let written {
                    advanced.setInbox(written.inboxVersion, dismissedThrough: written.dismissedThrough.map(Int.init), unreadOverride: written.unreadOverride.map(Int.init))
                    ack.viewStatesAuthoritative = true
                } else {
                    // No canonical row could be established (not even by a reread): the old local token is not trusted and an acknowledgement cannot clear a stored token,
                    // so the item is retried (the committed write replays its receipt) until the canonical row can be read.
                    return .retryable(status: 503, code: "inbox_state_unreadable", message: "Your inbox is being refreshed; will retry.")
                }
            }
            ack.viewStates.append(advanced)
        }
        // Other records of the item are done (a replay is a no-op); a held file read is retried with the item.
        return heldFile ? Self.fileInboxHeld : .done(ack)
    }

    /// Done, Undo and Mark unread of an activated workspace: the app-owned command planned over the actor-private generic row. The command's
    /// `observed_activity_version` is the activity the card RENDERED when the person acted (never the state at send time). The decided request is
    /// stored durably before it is sent; a retry after an uncertain outcome resends those exact bytes and mutation id, and only an explicit
    /// rejection (CAS conflict) rereads, replans and stores a new request with a new id. A changed inbox token is a domain conflict that adopts
    /// the stored state. A file command holds (retries) until its file has a fresh complete capture; tasks and the rest are never blocked by it.
    func inboxStateGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let p = item.payloadObject
        guard let type = p["resource_type"] as? String, let id = (p["resource_id"] as? String)?.lowercased(), let kind = ViewStateRecord.ResourceType(rawValue: type) else {
            return .permanent(status: nil, code: "inbox_not_supported", message: "This kind of update has no personal inbox state yet.")
        }
        var witnessed: Int?
        if kind == .file {
            guard AppDataSourceSelections.files != nil, let witness = await AppDataSourceTokens.shared.witness(id) else { return Self.fileInboxHeld }
            witnessed = witness.generation
        }
        guard let state = try await store.reader.viewState(workspaceId: item.workspaceId, type: kind, id: id), let scope = state.scopeId, let channel = state.channelId else {
            return .permanent(status: nil, code: nil, message: "This update is not available here.")
        }
        let command: AppDataInbox.Command
        if let value = p["dismissed_activity_version"] {
            // Done carries the activity the card showed; Undo carries none. A Done without it cannot be decided honestly.
            if value is NSNull { command = .restore }
            else if let through = flexibleInt(value) { command = .dismiss(observed: Int64(through)) }
            else { return .conflict(message: "This update changed before the change could be saved. Please try again.") }
        } else if p["unread"] as? Bool == true {
            // Mark unread binds its override to the activity the card RENDERED. An older queued item that did not record it is never given the
            // current state's activity: it asks for a refreshed action instead.
            guard let rendered = flexibleInt(p["observed_activity_version"]) else { return .conflict(message: "This update changed before it could be marked unread. Please try again.") }
            command = .markUnread(observed: Int64(rendered))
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
        var frozen = AppDataFrozenPlans(try await store.reader.writeItem(id: item.id)?.request ?? item.request)
        for attempt in 0..<4 {
            let family: AppDataFamily = kind == .file ? .fileResourceViewState : .resourceViewState
            let rows = try await c.queryPage(family, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, id)], limit: 5).upserts
            let existing = rows.first.flatMap(AppDataInbox.Row.init)
            let plan: AppDataPlan
            if let again = frozen.plan("inbox") {
                guard frozen.profile("inbox") == c.context.profile else { return Self.suspended("Inbox changes") }   // same profile header as the first send, or hold
                // A file command decided under one provider selection is never reinterpreted under another: hold the original bytes.
                if kind == .file, frozen.selection("inbox") != AppDataSourceSelections.files?.identity { return Self.fileInboxHeld }
                plan = again
            }
            else {
                // The first request of an item keeps the item id; a rebased request gets a new one.
                let mutation = "\(item.id)" + (attempt == 0 ? "" : ".r\(attempt)")
                switch try AppDataInbox.plan(command, existing: existing, expectedInboxVersion: expected, resource: .init(type: type, id: id, scopeId: scope, channelId: channel), mutationId: mutation) {
                case .noop, .conflict: return authoritative(existing)
                case .write(let decided):
                    try frozen.set("inbox", decided, profile: c.context.profile, selection: kind == .file ? AppDataSourceSelections.files?.identity : nil)
                    try await store.writer.replaceFrozenRequest(id: item.id, request: try frozen.encoded())   // durable BEFORE the send
                    plan = decided
                }
            }
            // Nothing may have been invalidated since the decision (canonical await, local store, a hint or reconnect): re-checked right before the send.
            if let witnessed, !(await AppDataSourceTokens.shared.stillCurrent(id, generation: witnessed)) { return Self.fileInboxHeld }
            switch try await c.write(plan) {
            case .committed(let row, _): return authoritative(row.flatMap(AppDataInbox.Row.init) ?? existing)
            // `mutation_id_reused` is NOT a plain CAS rejection: the same id may already have applied different bytes. The stored request is kept and
            // the item stops for a refreshed action; nothing is cleared or rebased blindly.
            case .failed(409, "mutation_id_reused", _): return .conflict(message: "This change was already applied differently. Please check the update and try again.")
            case .conflict, .constraintViolation:
                frozen.clear("inbox"); try await store.writer.replaceFrozenRequest(id: item.id, request: try frozen.encoded()); continue
            case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "change this update")
            }
        }
        return .retryable(status: 409, code: "view_state_conflict", message: "Your inbox changed on another device; will retry.")
    }
}
