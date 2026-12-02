import Foundation

extension Reminders {
    /// Normal personal task-list defaults, independent of assignment. Archived records remain hidden.
    public static func listsPersonalState(_ state: String, showCompleted: Bool = false) -> Bool {
        state != "archive" && state != "archived" && (showCompleted || TaskState(rawValue: state)?.isTerminal != true)
    }

    public static func personalRefreshKey(_ c: ConnectionRecord, _ w: WorkspaceRecord, channel: String) -> String {
        "personal-tasks.v1:" + WorkspaceBoundary.digest([c.origin, c.id, c.signerNpub, w.appNpub, w.id, channel])
    }
}

extension StoreReader {
    /// Cached canonical metadata only. Discovery remains the workspace runtime's responsibility.
    public func personalTaskBoard(workspaceId: String, signer: String) throws -> ChannelRecord? {
        guard Reminders.viewer(try members(workspaceId: workspaceId), workspace: workspaceId, signer: signer) != nil else { return nil }
        let active = Set(try scopes(workspaceId: workspaceId).filter { Reminders.available($0.raw) }.map(\.id))
        return Reminders.personalBoard(try channels(workspaceId: workspaceId).filter {
            active.contains($0.scopeId) && Reminders.available($0.raw)
        }, workspace: workspaceId, viewer: signer)
    }

    /// SQL is bounded to one verified channel, with no general-list 500 row truncation.
    public func personalTasks(workspaceId: String, signer: String) throws -> [TaskRecord] {
        guard let board = try personalTaskBoard(workspaceId: workspaceId, signer: signer) else { return [] }
        return try tasks(workspaceId: workspaceId, channelId: board.id, includeArchived: true, limit: Int(Int32.max))
            .filter { Reminders.available($0.raw) }
    }

    func personalTasksFresh(_ key: String, now: Date) throws -> Bool {
        guard let value = try state(key), let time = Double(value) else { return false }
        let age = now.timeIntervalSince1970 - time
        return age >= 0 && age < 60
    }
}

extension WorkspaceSync {
    /// Existing task records, partition and keyed scheduler. Recheck freshness inside the job so overlapping
    /// entries cannot schedule a second successful read. Explicit Refresh bypasses the 60 second reuse window.
    public func refreshPersonalTasks(_ c: ConnectionRecord, _ w: WorkspaceRecord, force: Bool = false) async {
        guard let board = try? await store.reader.personalTaskBoard(workspaceId: w.id, signer: c.signerNpub) else { return }
        let freshness = Reminders.personalRefreshKey(c, w, channel: board.id)
        if !force, (try? await store.reader.personalTasksFresh(freshness, now: Date())) == true { return }
        let sync = self
        await engine.enqueue(Self.tasksKey(w.id, board.id), priority: .visible, force: force, retries: SyncBackoff.readRetries) {
            if !force, try await sync.store.reader.personalTasksFresh(freshness, now: Date()) { return }
            try await sync.identity.requireReader(npub: c.signerNpub)
            guard try await sync.store.reader.personalTaskBoard(workspaceId: w.id, signer: c.signerNpub)?.id == board.id else { return }
            let epoch = try await sync.store.reader.state("local-content.epoch") ?? ""
            let rows = try await sync.api(origin: try TowerOrigin(c.origin)).channelTasks(workspaceId: w.id, appNpub: w.appNpub, channelId: board.id)
            try Task.checkCancellation()
            try await sync.identity.requireReader(npub: c.signerNpub)
            guard rows.allSatisfy({ $0.workspaceId == w.id && $0.channelId == board.id }),
                  try await sync.store.reader.personalTaskBoard(workspaceId: w.id, signer: c.signerNpub)?.id == board.id else { return }
            try await sync.store.writer.savePersonalTasks(workspace: w.id, channel: board.id, rows: rows, freshness: freshness, epoch: epoch)
        }
    }
}

extension StoreWriter {
    /// The access epoch and successful-read stamp commit with the canonical rows on the writer actor.
    /// A revocation overtaking the network response cannot resurrect cached tasks or mark the read fresh.
    func savePersonalTasks(workspace: String, channel: String, rows: [TaskRecord], freshness: String, epoch: String) async throws {
        let accepted = try db.transaction {
            let current = try db.prepare("SELECT value FROM app_state WHERE key = 'local-content.epoch'")
            let saved = try current.step() ? current.text(0) ?? "" : ""
            guard saved == epoch else { return false }
            _ = try writeTasks(rows)
            _ = try removeMissing(table: "tasks", workspaceId: workspace, column: "channel_id", value: channel, keep: Set(rows.map(\.id)))
            try db.prepare("INSERT INTO app_state(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
                .run([.text(freshness), .text(String(Date().timeIntervalSince1970))])
            return true
        }
        if accepted {
            try await saveListSync(workspaceId: workspace, key: WorkspaceSync.tasksKey(workspace, channel), complete: true)
            await emit([ChangeKey(.tasks, workspace), ChangeKey(.appState)])
        }
    }
}
