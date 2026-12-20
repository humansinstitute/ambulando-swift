import Foundation

public struct MacDeckSelection {
    public enum Action: String, CaseIterable, Sendable {
        case done = "Done", read = "Mark read", unread = "Mark unread"
    }

    public let session = UUID()
    public private(set) var ids = Set<String>()
    public private(set) var running = false
    public private(set) var message: String?

    public init() {}

    public mutating func toggle(_ id: String) {
        guard !running else { return }
        message = nil
        if !ids.insert(id).inserted { ids.remove(id) }
    }

    public mutating func reconcile(_ visible: Set<String>) {
        ids.formIntersection(visible)
    }

    public mutating func begin(_ visible: [DeckActivity.Item]) -> [DeckActivity.Item] {
        guard !running else { return [] }
        var remaining = ids
        let rows = visible.filter { remaining.remove($0.id) != nil }
        ids = Set(rows.map(\.id))
        running = !rows.isEmpty
        message = nil
        return rows
    }

    public mutating func finish(total: Int, failures: [String: String]) {
        running = false
        ids.formIntersection(failures.keys)
        if let reason = failures.values.sorted().first {
            message = "\(total - failures.count) of \(total) succeeded. \(failures.count) unconfirmed. \(reason)"
        }
    }
}

private struct DeckTarget {
    let id: String
    let recordId: String
    let kind: DeckActivity.Kind
    let isUnread: Bool

    init(_ item: DeckActivity.Item) {
        id = item.id
        recordId = item.recordId
        kind = item.kind
        isUnread = item.isUnread
    }

    init(_ state: ViewStateRecord) {
        kind = switch state.resourceType {
        case .thread: .chat
        case .document: .document
        case .task: .task
        case .file: .file
        }
        recordId = state.resourceId
        id = kind.rawValue + ":" + recordId
        isUnread = state.unread || state.inboxMarkedUnread
    }
}

extension WriteSender {
    /// Snapshot contains every synced cursor, even for resources outside the
    /// activity window or hydration limit. Never use the unversioned bulk POST.
    public func markAllDeckRead(snapshot: DeckInboxSnapshot, channelId: String?,
                                connection: ConnectionRecord, workspace: WorkspaceRecord) async throws -> (total: Int, failures: [String: String]) {
        let channels = try await store.reader.channels(workspaceId: workspace.id)
        let excluded = SidebarNavigation.typedInboxChannelIds(channels)
        var states = [String: ViewStateRecord]()
        var targets = [DeckTarget]()
        for state in snapshot.viewStates.values {
            guard state.workspaceId == workspace.id, channelId == nil || channelId == state.channelId,
                  !excluded.contains(state.channelId ?? ""),
                  state.unread || state.needsAttention || state.inboxMarkedUnread else { continue }
            if state.resourceType == .file, let file = try await store.reader.file(workspaceId: workspace.id, id: state.resourceId) {
                // A file-list refresh may have moved the file since Deck rendered.
                guard !file.archived, file.channelId == state.channelId else { continue }
            }
            let target = DeckTarget(state)
            states[target.id] = state
            targets.append(target)
        }
        let failures = await submitDeckChanges(.read, rows: targets, states: states, history: true,
                                               connection: connection, workspace: workspace)
        return (targets.count, failures)
    }

    /// Submit through the same durable queue as individual edits. A retired write alone
    /// isn't evidence of success (rejected inbox preferences are also retired).
    public func applyDeckAction(_ action: MacDeckSelection.Action, rows: [DeckActivity.Item],
                                states: [String: ViewStateRecord], history: Bool,
                                connection: ConnectionRecord, workspace: WorkspaceRecord) async -> [String: String] {
        var failures = await submitDeckChanges(action, rows: rows.map(DeckTarget.init), states: states, history: history,
                                               connection: connection, workspace: workspace)
        if action == .done {
            // Completed but unread tasks stay in Deck. Only mark confirmed tasks
            // read, through the activity version the viewer actually selected.
            let completed = rows.filter { $0.kind == .task && failures[$0.id] == nil && states[$0.id] != nil }
            let readFailures = await submitDeckChanges(.read, rows: completed.map(DeckTarget.init), states: states, history: history,
                                                       connection: connection, workspace: workspace)
            for (id, reason) in readFailures { failures[id] = "Task completed. Mark read failed. " + reason }
        }
        return failures
    }

    private func submitDeckChanges(_ action: MacDeckSelection.Action, rows: [DeckTarget],
                                   states: [String: ViewStateRecord], history: Bool,
                                   connection: ConnectionRecord, workspace: WorkspaceRecord) async -> [String: String] {
        var failures = [String: String]()
        var pending = [String: (DeckTarget, WriteItem)]()
        var seen = Set<String>()
        for row in rows where seen.insert(row.id).inserted {
            do {
                let intent: WriteIntent
                if action == .done && row.kind == .task {
                    let task = try await store.reader.task(workspaceId: workspace.id, id: row.recordId)
                    if task?.taskState == .done { continue }
                    guard task?.taskState?.isTerminal != true else {
                        failures[row.id] = "Archived tasks cannot be completed."
                        continue
                    }
                    intent = WriteIntent(kind: .taskState, targetId: row.recordId, payload: ["state": TaskState.done.rawValue])
                } else {
                    guard let state = states[row.id], state.workspaceId == workspace.id, state.resourceId == row.recordId else {
                        failures[row.id] = "View state is unavailable."
                        continue
                    }
                    let resource: [String: any Sendable] = ["resource_type": state.resourceType.rawValue, "resource_id": row.recordId]
                    if action == .read {
                        guard state.unread || state.needsAttention || state.inboxMarkedUnread else { continue }
                        var viewed = resource
                        viewed["viewed_activity_version"] = state.activityVersion
                        intent = WriteIntent(kind: .viewMark, targetId: row.recordId, payload: ["resources": [viewed]])
                    } else {
                        guard !history, let version = state.inboxVersion else {
                            failures[row.id] = "This action requires an inbox row."
                            continue
                        }
                        if action == .done && state.isInboxDismissed { continue }
                        if action == .unread && row.isUnread && !state.isInboxDismissed { continue }
                        var payload = resource
                        payload["expected_inbox_version"] = max(0, version)
                        payload["observed_activity_version"] = state.activityVersion
                        if action == .done {
                            payload["dismissed_activity_version"] = state.activityVersion
                            if row.kind == .chat {
                                guard state.resourceType == .thread else {
                                    failures[row.id] = "Thread state is unavailable."
                                    continue
                                }
                                // One durable command binds both effects to the rendered activity, even on retry.
                                payload["unread"] = false
                                payload["viewed_activity_version"] = state.activityVersion
                            }
                        } else { payload["unread"] = true }
                        intent = WriteIntent(kind: .inboxState, targetId: row.recordId, payload: payload)
                    }
                }

                let existing = try await store.reader.writes(connectionId: connection.id, workspaceId: workspace.id, targetId: row.recordId)
                if let prior = existing.first(where: { $0.groupKey == intent.groupKey }) {
                    guard prior.kind == intent.kind, prior.appNpub == workspace.appNpub,
                          (prior.payloadObject.filter { $0.key != "ambiguous" } as NSDictionary).isEqual(to: intent.payload) else {
                        failures[row.id] = "Resolve the earlier pending change first."
                        continue
                    }
                    if prior.state == .failed || prior.state == .retrying { try await retry(prior.id, connection: connection) }
                    pending[row.id] = (row, prior)
                } else {
                    let write = try await submit(intent, connection: connection, workspace: workspace)
                    pending[row.id] = (row, write)
                }
            } catch { failures[row.id] = error.localizedDescription }
        }

        let deadline = ContinuousClock.now + .seconds(15)
        var retired = Set<String>()
        while !pending.isEmpty {
            do {
                let writes = try await store.reader.writes(connectionId: connection.id, workspaceId: workspace.id)
                let active = Dictionary(uniqueKeysWithValues: writes.map { ($0.id, $0) })
                for (id, (row, write)) in pending {
                    if let current = active[write.id] {
                        if current.isPending && current.state != .retrying && ContinuousClock.now < deadline { continue }
                        failures[id] = current.lastError ?? "Still queued for sync."
                    } else if write.kind == .taskState {
                        let saved = try await store.reader.task(workspaceId: workspace.id, id: row.recordId)
                        if saved?.taskState != .done { failures[id] = "Task completion was not confirmed." }
                    } else if let before = states[id] {
                        let saved = try await store.reader.viewState(workspaceId: workspace.id, type: before.resourceType, id: row.recordId)
                        // The queue retires just before the authoritative view-state upsert.
                        let confirmed = switch action {
                        case .done:
                            (saved?.inboxDismissedActivityVersion ?? -1) >= before.activityVersion &&
                            (row.kind != .chat || ((saved?.viewedActivityVersion ?? -1) >= before.activityVersion &&
                                (saved?.inboxUnreadActivityVersion ?? Int.max) > before.activityVersion))
                        case .read: (saved?.viewedActivityVersion ?? -1) >= before.activityVersion && saved?.inboxMarkedUnread == false
                        case .unread: saved?.inboxMarkedUnread == true && saved?.isInboxDismissed == false
                        }
                        if !confirmed {
                            if retired.insert(id).inserted { continue }
                            failures[id] = "Inbox change was not confirmed."
                        }
                    }
                    pending.removeValue(forKey: id)
                }
                if !pending.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
            } catch {
                for id in pending.keys { failures[id] = error.localizedDescription }
                break
            }
        }
        return failures
    }
}
