import Foundation

/// Queued writes for the families a workspace serves through App Data. The durable queue, its ordering and its isolation by
/// connection/workspace are unchanged; only the wire differs. Every write is a CAS (`expected_row_version`) with an idempotent
/// client mutation id, so a retry after a lost response replays its receipt instead of applying twice.
extension WriteSender {
    static let pinConflict = "This pin changed on another device. Discard this change and pin or unpin again."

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

    static func nowISO() -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    private func existingPin(_ row: AppDataRow) -> AppDataPlanner.ExistingPin? {
        guard let typed = row.typedObject, let version = Int(row.rowVersion) else { return nil }
        return AppDataPlanner.ExistingPin(id: row.id, rowVersion: version, pinned: typed["pinned"] as? Bool == true, channelId: typed["channel_id"] as? String,
                                          scopeId: typed["scope_id"] as? String, rootRecordId: typed["root_record_id"] as? String)
    }

    /// The channel and scope of an item as the local cache knows them, for a pin created here.
    private func pinContext(_ item: WriteItem, type: String, id: String) async -> (channel: String?, scope: String?) {
        let w = item.workspaceId
        switch type {
        case "task": if let t = try? await store.reader.task(workspaceId: w, id: id) { return (t.channelId, t.scopeId) }
        case "document": if let d = try? await store.reader.doc(workspaceId: w, id: id) { return (d.channelId, d.scopeId) }
        case "thread":
            if let t = try? await store.reader.thread(workspaceId: w, id: id) {
                return (t.channelId, (try? await store.reader.channel(workspaceId: w, id: t.channelId))?.scopeId)
            }
        case "channel": if let c = try? await store.reader.channel(workspaceId: w, id: id) { return (c.id, c.scopeId) }
        default: break
        }
        return (nil, nil)
    }

    func pinRows(_ client: AppDataClient, type: String, resource: String) async throws -> [AppDataRow] {
        try await client.queryPage(.personalPin, where: [.init("resource_type", .eq, type), .init("resource_id", .eq, resource)], limit: 5).upserts
    }

    /// Pin or unpin. Same contract as the typed route: a CAS conflict that already matches the wanted state is done; one that does
    /// not keeps the newer server state and asks for a fresh action. A pin is never resurrected over another device's unpin.
    func setPinGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let p = item.payloadObject
        guard let type = p["resource_type"] as? String, let target = item.targetId, let pinned = p["pinned"] as? Bool, let mutation = p["mutation_id"] as? String else {
            return .permanent(status: nil, code: nil, message: "Missing pin.")
        }
        // The released pin enum has no file value: refuse locally rather than send a request the server must reject.
        guard AppDataCodec.pinTypes.contains(type) else {
            return .permanent(status: nil, code: "pin_type_unsupported", message: "This kind of item can't be pinned in this workspace yet.")
        }
        let resource = target.lowercased()
        for attempt in 0..<3 {
            let rows = try await pinRows(c, type: type, resource: resource)
            let existing = rows.first.flatMap(existingPin)
            if let row = rows.first, existing?.pinned == pinned {
                var a = WriteAcknowledgement(); a.pins = row.typed.flatMap { try? PinRecord(raw: $0) }.map { [$0] } ?? []; return .done(a)
            }
            let context: (channel: String?, scope: String?) = existing == nil ? await pinContext(item, type: type, id: resource) : (nil, nil)
            guard let plan = try AppDataPlanner.pin(existing: existing, type: type, resourceId: resource, pinned: pinned, pinnedAt: Self.nowISO(),
                                                    channelId: context.channel, scopeId: context.scope, mutationId: attempt == 0 ? mutation : "\(mutation).r\(attempt)") else {
                return .done(WriteAcknowledgement())
            }
            switch try await c.write(plan) {
            case .committed(let row, _):
                var a = WriteAcknowledgement(); a.pins = row?.typed.flatMap { try? PinRecord(raw: $0) }.map { [$0] } ?? []; return .done(a)
            case .conflict(_, let current):
                if let typed = current?.typed, let pin = try? PinRecord(raw: typed) {
                    if pin.pinned == pinned { var a = WriteAcknowledgement(); a.pins = [pin]; return .done(a) }
                    try await store.writer.upsertPins(connectionId: item.connectionId, workspaceId: item.workspaceId, [pin], complete: false)
                }
                return .permanent(status: 409, code: "thread_pin_conflict", message: Self.pinConflict)
            case .constraintViolation:
                // Another row already owns this (type, resource) for the actor under a different id: the next pass reads and adopts it.
                continue
            case .failed(let status, let code, _):
                return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "change this pin")
            }
        }
        return .conflict(message: "Your pin changed on another device; tap Retry to apply this change.")
    }

    /// Reorders one pin. The expected versions of the target and anchor must still match; the position changes of every moved row
    /// commit in one atomic batch. Servers without the batch route get the same updates as individual CAS writes.
    func movePinGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let p = item.payloadObject
        guard let type = p["resource_type"] as? String, let resource = (p["resource_id"] as? String)?.lowercased(),
              let expected = p["expected_row_version"] as? Int, let mutation = p["mutation_id"] as? String else { return .permanent(status: nil, code: nil, message: "Missing pin.") }
        let anchor = p["before"] as? [String: Any]
        let conflict = WriteOutcome.permanent(status: 409, code: "pin_order_conflict",
                                              message: "Pin order changed on another device. The latest order was kept; discard this move and move the item again.")
        let all = try await c.readAll(.personalPin).upserts
        func ordered(_ row: AppDataRow) -> AppDataPlanner.OrderedPin? {
            guard let t = row.typedObject, let type = t["resource_type"] as? String, let resource = t["resource_id"] as? String, let version = Int(row.rowVersion) else { return nil }
            return AppDataPlanner.OrderedPin(id: row.id, type: type, resourceId: resource, pinned: t["pinned"] as? Bool == true, pinnedAt: t["pinned_at"] as? String,
                                             orderPosition: flexibleInt(t["order_position"]), rowVersion: version)
        }
        let pins = all.compactMap(ordered)
        let target = pins.first { $0.type == type && $0.resourceId == resource && $0.pinned }
        let before = anchor.flatMap { a in pins.first { $0.type == a["resource_type"] as? String && $0.resourceId == (a["resource_id"] as? String)?.lowercased() && $0.pinned } }
        let staleTarget = target?.rowVersion != expected
        let staleAnchor = anchor.map { a in before == nil || before?.rowVersion != flexibleInt(a["expected_row_version"]) } ?? false
        if target == nil || staleTarget || staleAnchor {
            let latest = try await genericPinsFrom(all, workspace: item.workspaceId)
            try await store.writer.upsertPins(connectionId: item.connectionId, workspaceId: item.workspaceId, latest, complete: true)
            return conflict
        }
        let plans = try AppDataPlanner.pinOrder(pins: pins, move: "\(type):\(resource)", before: before.map { "\($0.type):\($0.resourceId)" }, mutationId: mutation)
        guard !plans.isEmpty else { return .done(WriteAcknowledgement()) }
        var written: [AppDataRow] = []
        switch try await c.batch(mutationId: mutation, plans) {
        case .committed(_, let rows): written = rows.compactMap { $0 }
        case .conflict:
            let latest = try await genericPinsFrom(try await c.readAll(.personalPin).upserts, workspace: item.workspaceId)
            try await store.writer.upsertPins(connectionId: item.connectionId, workspaceId: item.workspaceId, latest, complete: true)
            return conflict
        case .failed(404, _, _):
            // No batch route on this server: the same CAS updates, one by one. A stale one conflicts and stops the rest.
            for plan in plans {
                switch try await c.write(plan) {
                case .committed(let row, _): if let row { written.append(row) }
                case .conflict, .constraintViolation:
                    let latest = try await genericPinsFrom(try await c.readAll(.personalPin).upserts, workspace: item.workspaceId)
                    try await store.writer.upsertPins(connectionId: item.connectionId, workspaceId: item.workspaceId, latest, complete: true)
                    return conflict
                case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "reorder pins")
                }
            }
        case .failed(let status, let code, _):
            return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "reorder pins")
        }
        var ack = WriteAcknowledgement()
        ack.pins = written.compactMap { $0.typed.flatMap { try? PinRecord(raw: $0) } }
        return .done(ack)
    }

    private func genericPinsFrom(_ rows: [AppDataRow], workspace: String) async throws -> [PinRecord] {
        try rows.compactMap { row in try row.typed.map { try PinRecord(raw: $0) } }.filter { $0.workspaceId == workspace }
    }

    /// Records read positions. The wire needs each resource's scope, channel and activity version, which the typed route derived
    /// on the server; they come from the cached view state of that resource. A resource the cache does not know yet is skipped
    /// (its next view re-sends it) rather than guessed.
    func markViewedGeneric(_ item: WriteItem, client c: AppDataClient) async throws -> WriteOutcome {
        let resources = ((item.payloadObject["resources"] as? [[String: Any]]) ?? []).prefix(500)
        guard !resources.isEmpty else { return .done(WriteAcknowledgement()) }
        let local = Dictionary(try await store.reader.viewStates(workspaceId: item.workspaceId).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var ack = WriteAcknowledgement()
        for (index, resource) in resources.enumerated() {
            guard let type = resource["resource_type"] as? String, let id = (resource["resource_id"] as? String)?.lowercased(),
                  let state = local["\(type):\(id)"], let scope = state.scopeId, let channel = state.channelId else { continue }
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
                case .failed(let status, let code, _): return Self.classifyGeneric(status: status, code: code, attempts: item.attempts + 1, what: "mark this read")
                }
            }
            if !settled { return .retryable(status: 409, code: "view_state_conflict", message: "Your read position changed on another device; will retry.") }
            ack.viewStates.append(ViewStateRecord(workspaceId: state.workspaceId, resourceType: state.resourceType, resourceId: state.resourceId, scopeId: state.scopeId,
                                                  channelId: state.channelId, activityVersion: state.activityVersion, viewedActivityVersion: max(wanted, state.viewedActivityVersion),
                                                  attentionActivityVersion: state.attentionActivityVersion, mentionActivityVersion: state.mentionActivityVersion,
                                                  channelMentionsOnly: state.channelMentionsOnly, rowVersion: state.rowVersion, updatedAt: state.updatedAt))
        }
        return .done(ack)
    }
}
