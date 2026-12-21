import Foundation

/// Read paths for tasks, documents, files, the inbox and reactions. Like chat catch-up, every request is a keyed
/// `SyncEngine` job (bounded concurrency, coalescing, cancellation, backoff) and results land in SQLite; screens only
/// observe the store. Parsing happens inside the job, never on the main actor.
extension WorkspaceSync {
    public static func tasksKey(_ w: String, _ c: String) -> String { "tasks:\(w):\(c)" }
    public static func taskKey(_ w: String, _ t: String) -> String { "task:\(w):\(t)" }
    public static func docsKey(_ w: String, _ c: String) -> String { "docs:\(w):\(c)" }
    public static func docKey(_ w: String, _ d: String) -> String { "doc:\(w):\(d)" }
    public static func filesKey(_ w: String, _ c: String) -> String { "files:\(w):\(c)" }
    public static func fileInboxKey(_ w: String) -> String { "file-inbox:\(w)" }
    public static func inboxKey(_ w: String) -> String { "inbox:\(w)" }
    public static func reactionsKey(_ w: String, _ scope: String) -> String { "reactions:\(w):\(scope)" }

    /// Most targets refreshed for one conversation's reactions (Tower lists reactions per target).
    public static let reactionTargetLimit = 40
    /// Most inbox records fetched individually because they are not in local lists yet.
    public static let inboxHydrationLimit = 30
    /// Most individual reads per inbox pass, including records Tower reports gone.
    static let inboxHydrationAttempts = 120

    func channelIds(_ workspace: WorkspaceRecord, scopeId: String?) async throws -> [String] {
        try await store.reader.channels(workspaceId: workspace.id).filter { scopeId == nil || $0.scopeId == scopeId }.map(\.id)
    }

    // MARK: Tasks

    /// One job per channel (the task list route is per channel).
    public func refreshTasks(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, scopeId: String? = nil, channelId: String? = nil, reuseRecent: Bool = false,
                             priority: SyncPriority = .visible, force: Bool = false) async {
        guard let channels = try? await channelIds(workspace, scopeId: scopeId) else { return }
        let sync = self
        for channel in channels where channelId == nil || channel == channelId {
            if reuseRecent && !force,
               (try? await store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.tasksKey(workspace.id, channel))) == true { continue }
            await engine.enqueue(Self.tasksKey(workspace.id, channel), priority: priority, force: force, retries: SyncBackoff.readRetries, replacePending: !reuseRecent || force) {
                // Recheck inside the keyed job: a navigation rerun queued during the first fetch
                // must reuse its successful result rather than immediately fetch/write the same list.
                if reuseRecent && !force,
                   try await sync.store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.tasksKey(workspace.id, channel)) { return }
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let tasks = try await sync.api(origin: try TowerOrigin(connection.origin)).channelTasks(workspaceId: workspace.id, appNpub: workspace.appNpub, channelId: channel)
                try Task.checkCancellation()
                try await sync.store.writer.upsertTasks(workspaceId: workspace.id, tasks, completeChannel: channel)
                try await sync.store.writer.saveListSync(workspaceId: workspace.id, key: Self.tasksKey(workspace.id, channel), complete: true)
            }
        }
    }

    /// Task detail: the task and its comments (user priority).
    public func refreshTask(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, taskId: String, priority: SyncPriority = .user, force: Bool = false) async {
        let sync = self
        await engine.enqueue(Self.taskKey(workspace.id, taskId), priority: priority, force: force) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let task = try await api.task(workspaceId: workspace.id, appNpub: workspace.appNpub, taskId: taskId)
            try await sync.store.writer.upsertTasks(workspaceId: workspace.id, [task])
            let comments = try await api.taskComments(workspaceId: workspace.id, appNpub: workspace.appNpub, taskId: taskId)
            try Task.checkCancellation()
            try await sync.store.writer.upsertComments(workspaceId: workspace.id, comments, complete: (.task, task.id))
        }
    }

    // MARK: Documents

    public func refreshDocs(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, scopeId: String? = nil, channelId: String? = nil, reuseRecent: Bool = false,
                            priority: SyncPriority = .visible, force: Bool = false) async {
        guard let channels = try? await channelIds(workspace, scopeId: scopeId) else { return }
        let sync = self
        for channel in channels where channelId == nil || channel == channelId {
            if reuseRecent && !force,
               (try? await store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.docsKey(workspace.id, channel))) == true { continue }
            await engine.enqueue(Self.docsKey(workspace.id, channel), priority: priority, force: force, retries: SyncBackoff.readRetries, replacePending: !reuseRecent || force) {
                // Recheck inside the keyed job: a navigation rerun queued during the first fetch
                // must reuse its successful result rather than immediately fetch/write the same list.
                if reuseRecent && !force,
                   try await sync.store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.docsKey(workspace.id, channel)) { return }
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let page = try await sync.api(origin: try TowerOrigin(connection.origin)).channelDocs(workspaceId: workspace.id, appNpub: workspace.appNpub, channelId: channel)
                try Task.checkCancellation()
                // A possibly truncated page is never used to remove local documents.
                try await sync.store.writer.upsertDocs(workspaceId: workspace.id, page.docs, completeChannel: page.complete ? channel : nil)
                try await sync.store.writer.saveListSync(workspaceId: workspace.id, key: Self.docsKey(workspace.id, channel), complete: page.complete)
            }
        }
    }

    /// Opening a document fetches its canonical body (verified) and comments.
    public func refreshDoc(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, docId: String, priority: SyncPriority = .user, force: Bool = false) async {
        let sync = self
        await engine.enqueue(Self.docKey(workspace.id, docId), priority: priority, force: force) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let fetched = try await api.docBody(workspaceId: workspace.id, appNpub: workspace.appNpub, docId: docId)
            try Task.checkCancellation()
            let text = DocumentBody(bytes: fetched.body.bytes, contentType: fetched.body.contentType).markdown
            try await sync.store.writer.saveDocBody(fetched.body, doc: fetched.doc, searchText: text)
            let comments = try await api.docComments(workspaceId: workspace.id, appNpub: workspace.appNpub, docId: docId)
            try Task.checkCancellation()
            try await sync.store.writer.upsertComments(workspaceId: workspace.id, comments, complete: (.doc, fetched.doc.id))
        }
    }

    // MARK: Files

    public func refreshFiles(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, scopeId: String? = nil, channelId: String? = nil, reuseRecent: Bool = false,
                             priority: SyncPriority = .visible, force: Bool = false) async {
        guard let channels = try? await channelIds(workspace, scopeId: scopeId) else { return }
        let sync = self
        for channel in channels where channelId == nil || channel == channelId {
            if reuseRecent && !force,
               (try? await store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.filesKey(workspace.id, channel))) == true { continue }
            await engine.enqueue(Self.filesKey(workspace.id, channel), priority: priority, force: force, retries: SyncBackoff.readRetries, replacePending: !reuseRecent || force) {
                // Recheck inside the keyed job: a navigation rerun queued during the first fetch
                // must reuse its successful result rather than immediately fetch/write the same list.
                if reuseRecent && !force,
                   try await sync.store.reader.listSyncFresh(workspaceId: workspace.id, key: Self.filesKey(workspace.id, channel)) { return }
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let api = sync.api(origin: try TowerOrigin(connection.origin))
                let files = try await api.channelFiles(workspaceId: workspace.id, appNpub: workspace.appNpub, channelId: channel)
                try Task.checkCancellation()
                let changed = try await sync.store.writer.upsertFilesTrackingChanges(workspaceId: workspace.id, files.files, completeChannel: files.complete ? channel : nil)
                if !changed.isEmpty {
                    await sync.refreshFilePositionsIfNeeded(api, connection, workspace, changedFileIds: changed)
                }
                let folders = try await api.channelFolders(workspaceId: workspace.id, appNpub: workspace.appNpub, channelId: channel)
                try Task.checkCancellation()
                try await sync.store.writer.upsertFolders(workspaceId: workspace.id, channelId: channel, folders.folders, complete: folders.complete)
                try await sync.store.writer.saveListSync(workspaceId: workspace.id, key: Self.filesKey(workspace.id, channel), complete: files.complete)
            }
        }
    }

    /// Enrich local mention lookup from every channel File page. Normal File ACLs apply.
    public func refreshMentionFiles(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, channelId: String) async throws {
        let sync = self, cancellation = MentionFileCancellation()
        try await withTaskCancellationHandler {
            try await engine.perform("mention-files:\(workspace.id):\(channelId)", priority: .user) {
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let api = sync.api(origin: try TowerOrigin(connection.origin))
                let accessEpoch = try await sync.store.reader.state("local-content.epoch") ?? ""
                let rows: [Data]
                do { rows = try await api.client.list(path: TowerAPI.base(workspace.id) + "/channels/" + TowerAPI.uuid(channelId) + "/files", appNpub: workspace.appNpub, key: "files") }
                catch TowerError.http(let status, _, _) where status == 403 || status == 404 {
                    try await sync.store.writer.upsertFiles(workspaceId: workspace.id, [], completeChannel: channelId, expectedAccessEpoch: accessEpoch, cancelled: { cancellation.isCancelled })
                    throw TowerError.http(status: status, code: "channel_files_unavailable", stage: "File mentions")
                }
                let files = try rows.map(FileRecord.init(raw:))
                guard files.allSatisfy({ $0.workspaceId == workspace.id && $0.channelId == channelId }) else { throw TowerError.malformed("mention files") }
                try Task.checkCancellation()
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let changed = try await sync.store.writer.upsertFilesTrackingChanges(workspaceId: workspace.id, files, completeChannel: channelId, expectedAccessEpoch: accessEpoch, cancelled: { cancellation.isCancelled })
                if !changed.isEmpty { await sync.refreshFilePositionsIfNeeded(api, connection, workspace, changedFileIds: changed) }
            }
        } onCancel: { cancellation.cancel() }
    }

    // File lists can finish after the first Inbox snapshot. Coalesce an incremental
    // file-position follow-up for only the changed files instead of rebuilding the whole inbox.
    private func refreshFilePositionsIfNeeded(_ api: TowerAPI, _ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                                              changedFileIds: Set<String>) async {
        let access = await api.appDataAccess(.fileResourceViewState, workspaceId: workspace.id, appNpub: workspace.appNpub)
        guard access.route == .generic, let key = try? WorkspaceBoundary(connection: connection, workspace: workspace).id else { return }
        await inboxSnapshots.recordChangedFiles(key, ids: changedFileIds)
        await engine.enqueue(Self.fileInboxKey(workspace.id), priority: .background, delay: .milliseconds(250),
                             retries: SyncBackoff.readRetries) {
            try await self.synchronizeQueuedFileInbox(connection, workspace)
        }
    }

    // MARK: Inbox

    /// View states (unread and attention), then the few records they point at that are not stored yet.
    public func refreshInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, priority: SyncPriority = .visible, force: Bool = false, reuseBaseline: Bool = false) async {
        if await refreshCoreApplication(priority: priority, force: force) { return }
        await refreshAttentionTypes(connection, workspace, force: force)
        let sync = self
        await engine.enqueue(Self.inboxKey(workspace.id), priority: priority, force: force, retries: SyncBackoff.readRetries) {
            try await sync.synchronizeInbox(connection, workspace, reuseBaseline: reuseBaseline && !force)
        }
    }

    /// Refresh only the resources named by supported events. A moved or inaccessible record
    /// may be absent from its old channel, so reconcile with the complete snapshot in that case.
    func synchronizeViewStateEvents(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                                    targets: [EventPlan.ViewStateScope: [String: TowerEvent]],
                                    preferNonFileFallback: Bool = false) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let complete = try await inboxSnapshots.refreshScoped(key) {
            try await self.identity.requireReader(npub: connection.signerNpub)
            let api = self.api(origin: try TowerOrigin(connection.origin))
            let access = await api.appDataAccess(.resourceViewState, workspaceId: workspace.id, appNpub: workspace.appNpub)
            if access.route == .suspended { throw TowerAPI.appDataSuspended }
            var states: [ViewStateRecord] = []
            for (scope, events) in targets {
                var ids = Set<String>()
                for (id, event) in events {
                    try Task.checkCancellation()
                    // Reuse the cached activity and mention policy only if the event describes
                    // the same projection. Generic routes resolve their own authority below.
                    if access.route == .typed, let delta = event.viewStateDelta,
                       let local = try await self.store.reader.viewState(workspaceId: workspace.id, type: scope.type, id: id),
                       let inbox = delta.inboxVersion, let localInbox = local.inboxVersion,
                       local.scopeId == delta.scopeId, local.channelId == delta.channelId,
                       local.activityVersion == delta.activityVersion, local.attentionActivityVersion == delta.attentionActivityVersion {
                        if local.rowVersion >= delta.rowVersion, localInbox >= inbox,
                           local.viewedActivityVersion >= delta.viewedActivityVersion { continue }
                        if local.rowVersion <= delta.rowVersion, localInbox <= inbox {
                            var state = ViewStateRecord(workspaceId: workspace.id, resourceType: scope.type, resourceId: id,
                                scopeId: local.scopeId, channelId: local.channelId, activityVersion: local.activityVersion,
                                viewedActivityVersion: delta.viewedActivityVersion, attentionActivityVersion: local.attentionActivityVersion,
                                mentionActivityVersion: local.mentionActivityVersion, channelMentionsOnly: local.channelMentionsOnly,
                                rowVersion: delta.rowVersion, updatedAt: delta.updatedAt)
                            state.copyInbox(from: delta)
                            states.append(state)
                            continue
                        }
                    }
                    ids.insert(id)
                }
                guard !ids.isEmpty else { continue }
                guard let rows = try await api.eventViewStates(workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                               scope: scope, ids: ids, access: access) else { return false }
                states += rows
            }
            try Task.checkCancellation()
            try await self.store.writer.upsertViewStates(workspaceId: workspace.id, states)
            try await self.hydrateInbox(states, key: key, workspace: workspace, api: api)
            return true
        }
        if !complete {
            if preferNonFileFallback {
                try await synchronizeNonFileInbox(connection, workspace)
            } else {
                try await synchronizeInbox(connection, workspace)
                await engine.clearConnectionFailure(Self.inboxKey(workspace.id))
            }
        }
    }

    /// Publishes verified non-file view states (threads, tasks, documents) immediately without waiting for or pruning
    /// file view states. Used to unblock chat unread in mixed event batches before slow or failing file work.
    func synchronizeNonFileInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let sync = self
        _ = try await inboxSnapshots.refreshScoped(key) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let states = try await api.viewStates(workspaceId: workspace.id, appNpub: workspace.appNpub)
            try await sync.store.writer.upsertViewStates(workspaceId: workspace.id, states, complete: true, scope: .nonFile)
            try await sync.hydrateInbox(states, key: key, workspace: workspace, api: api)
            return true
        }
    }

    /// Reconciles generic file inbox states for either a specific set of changed files (incremental) or the full
    /// workspace file partition (complete validated snapshot). Never prunes partial snapshots and preserves stale good
    /// file states if the personal partition read fails or is suspended.
    func synchronizeFileInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                              changedFileIds: Set<String> = [], requireFull: Bool = false) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let sync = self
        try await inboxSnapshots.refreshFileInbox(key) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let fileAccess = await api.appDataAccess(.fileResourceViewState, workspaceId: workspace.id, appNpub: workspace.appNpub)
            if fileAccess.route == .typed { return }
            let queued = await sync.inboxSnapshots.takeChangedFiles(key)
            let targetIds = changedFileIds.union(queued)
            do {
                if !requireFull && !targetIds.isEmpty {
                    let active = try await sync.store.reader.fileInboxCandidates(workspaceId: workspace.id, fileIds: targetIds)
                    let activeIds = Set(active.map(\.id))
                    let positions: FileInboxPositions
                    if activeIds.isEmpty {
                        guard fileAccess.route == .generic, fileAccess.profile?.hasInbox == true else {
                            throw TowerAPI.appDataSuspended
                        }
                        positions = FileInboxPositions(stored: [:])
                    } else {
                        guard let fetched = try await api.fileInboxPositions(workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                                             fileIds: activeIds, access: fileAccess) else { return }
                        positions = fetched
                    }
                    try await FileInboxReconciler.reconcile(store: sync.store, workspaceId: workspace.id,
                                                            positions: positions, fileIds: targetIds, complete: false)
                } else {
                    guard let positions = try await api.fileInboxPositions(workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                                           access: fileAccess) else { return }
                    try await FileInboxReconciler.reconcile(store: sync.store, workspaceId: workspace.id,
                                                            positions: positions, fileIds: nil, complete: true)
                }
            } catch {
                if !queued.isEmpty { await sync.inboxSnapshots.restoreChangedFiles(key, ids: queued) }
                throw error
            }
        }
    }

    private func synchronizeQueuedFileInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let hasBaseline = await inboxSnapshots.hasBaseline(key)
        try await synchronizeFileInbox(connection, workspace, changedFileIds: [], requireFull: !hasBaseline)
    }

    /// Shared by visible refresh and event materialization. Events await every dirty rerun before committing their cursor.
    /// On generic workspaces, verified non-file view states (chat/task/doc unread) are published before fetching file read
    /// positions so a slow or failing file partition never blocks chat unread or wipes stale good file state.
    func synchronizeInbox(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, reuseBaseline: Bool = false) async throws {
        let key = try WorkspaceBoundary(connection: connection, workspace: workspace).id
        let sync = self
        try await inboxSnapshots.refresh(key, reuseBaseline: reuseBaseline) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let fileAccess = await api.appDataAccess(.fileResourceViewState, workspaceId: workspace.id, appNpub: workspace.appNpub)
            let states = try await api.viewStates(workspaceId: workspace.id, appNpub: workspace.appNpub)
            if fileAccess.route == .typed {
                try await sync.store.writer.upsertViewStates(workspaceId: workspace.id, states, complete: true)
                try await sync.hydrateInbox(states, key: key, workspace: workspace, api: api)
                return
            }
            try await sync.store.writer.upsertViewStates(workspaceId: workspace.id, states, complete: true, scope: .nonFile)
            try await sync.hydrateInbox(states, key: key, workspace: workspace, api: api)
            if let files = try await api.fileInboxPositions(workspaceId: workspace.id, appNpub: workspace.appNpub, access: fileAccess) {
                try await FileInboxReconciler.reconcile(store: sync.store, workspaceId: workspace.id,
                                                        positions: files, fileIds: nil, complete: true)
            }
        }
    }

    private func hydrateInbox(_ states: [ViewStateRecord], key: String, workspace: WorkspaceRecord, api: TowerAPI) async throws {
        var fetched = 0, attempts = 0
        for state in states where (state.unread || state.needsAttention) && fetched < Self.inboxHydrationLimit && attempts < Self.inboxHydrationAttempts {
            try Task.checkCancellation()
            let resource = "\(key)/\(state.resourceType.rawValue):\(state.resourceId)"
            if await inboxSnapshots.isGone(resource) { continue }
            /// One bounded read; only an existing record counts against the budget, a gone one is remembered.
            func hydrate<T>(_ read: () async throws -> T, save: (T) async throws -> Void) async throws {
                attempts += 1
                let value: T
                do { value = try await read() }
                catch where Self.isRecordMissing(error) { await inboxSnapshots.markGone(resource); return }
                catch where Self.isRecordGone(error) { return }   // forbidden now: retried next pass, never remembered
                catch is CancellationError { throw CancellationError() }
                catch { fetched += 1; return }
                fetched += 1
                try await save(value)
            }
            switch state.resourceType {
            case .task:
                guard try await store.reader.task(workspaceId: workspace.id, id: state.resourceId) == nil else { continue }
                try await hydrate({ try await api.task(workspaceId: workspace.id, appNpub: workspace.appNpub, taskId: state.resourceId) }) { try await store.writer.upsertTasks(workspaceId: workspace.id, [$0]) }
            case .document:
                guard try await store.reader.doc(workspaceId: workspace.id, id: state.resourceId) == nil else { continue }
                try await hydrate({ try await api.doc(workspaceId: workspace.id, appNpub: workspace.appNpub, docId: state.resourceId) }) { try await store.writer.upsertDocs(workspaceId: workspace.id, [$0]) }
            case .thread:
                guard try await store.reader.thread(workspaceId: workspace.id, id: state.resourceId) == nil else { continue }
                try await hydrate({ try await api.thread(workspaceId: workspace.id, appNpub: workspace.appNpub, threadId: state.resourceId) }) { try await store.writer.upsertThreads(workspaceId: workspace.id, [$0]) }
            case .file:
                // Files arrive with their channel's file list; a file state alone needs no separate read.
                continue
            }
        }
    }

    // MARK: Reactions

    /// Reactions for the newest messages of one conversation (`scope` is a channel or thread id).
    public func refreshReactions(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, scope: String, messageIds: [String],
                                 priority: SyncPriority = .visible) async {
        let targets = Array(messageIds.suffix(Self.reactionTargetLimit))
        guard !targets.isEmpty else { return }
        let sync = self
        // A conversation-sized job holds its slot through up to 40 sequential requests. Give the
        // scheduler a boundary at every target so user navigation can run between reaction reads.
        // The existing engine still bounds concurrency and coalesces repeated reads of each target.
        var seen = Set<String>()
        for target in targets where seen.insert(target).inserted {
            // A message's reactions are the same in channel and thread views: share their key.
            await engine.enqueue(Self.reactionsKey(workspace.id, target), priority: priority) {
                try await sync.identity.requireReader(npub: connection.signerNpub)
                let api = sync.api(origin: try TowerOrigin(connection.origin))
                try Task.checkCancellation()
                guard let list = try? await api.reactions(workspaceId: workspace.id, appNpub: workspace.appNpub, targetType: "message", targetId: target) else { return }
                try Task.checkCancellation()
                try await sync.store.writer.replaceReactions(workspaceId: workspace.id, targets: [target], list)
            }
        }
    }
}

/// Downloaded file content, content-addressed under Caches so the system may purge it. A cached copy is used only
/// when its bytes still hash to the file's current sha256.
public struct FileCache: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "[/\\\\:\\x00-\\x1f]", with: "_", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return String((cleaned.isEmpty ? "file" : cleaned).prefix(120))
    }

    public func url(for file: FileRecord) -> URL {
        let version = file.sha256.map { String($0.prefix(16)) } ?? "v\(file.rowVersion)"
        return root.appendingPathComponent(file.workspaceId, isDirectory: true)
            .appendingPathComponent("\(file.id)-\(version)", isDirectory: true)
            .appendingPathComponent(Self.safeName(file.displayName))
    }

    // Sparse listings carry no digest. Keep the verified digest beside the payload
    // under a name bound to the original object and revision. Old unverified hits miss.
    private func checksumURL(_ file: FileRecord) -> URL {
        let key = WorkspaceBoundary.digest([file.storageObjectId ?? "", String(file.rowVersion), file.displayName])
        return url(for: file).deletingLastPathComponent().appendingPathComponent(".sha256-" + key)
    }

    public func cached(_ file: FileRecord) -> URL? {
        let url = url(for: file)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let sha = file.sha256 ?? (try? String(contentsOf: checksumURL(file), encoding: .utf8)),
              (try? SHA256Hex.ofFile(url)) == sha else { return nil }
        return url
    }

    func store(_ bytes: Data, for file: FileRecord) throws -> URL {
        let url = url(for: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if file.sha256 == nil {
            try Data(SHA256Hex.of(bytes).utf8).write(to: checksumURL(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return url
    }

    /// Moves a verified downloaded file into the cache.
    func store(fileAt source: URL, for file: FileRecord, verifiedHash: String? = nil) throws -> URL {
        let url = url(for: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: source, to: url)
        if file.sha256 == nil {
            guard let verifiedHash else { throw FileTransferError.integrity }
            try Data(verifiedHash.utf8).write(to: checksumURL(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        return url
    }

    /// Deletes only exact revoked File versions and unshared attachments within this cache's boundary.
    /// User-owned drafts and upload staging are outside the cache and are never traversed.
    public func purge(workspaceId: String, fileIds: Set<String>, attachmentIds: Set<String>) throws {
        guard UUID(uuidString: workspaceId) != nil else { return }
        let workspace = root.appendingPathComponent(workspaceId, isDirectory: true)
        let ids = fileIds.filter { UUID(uuidString: $0) != nil }
        guard FileManager.default.fileExists(atPath: workspace.path) else { return }
        let entries = try FileManager.default.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)
        for entry in entries where ids.contains(where: { entry.lastPathComponent.hasPrefix($0 + "-") }) {
            try FileManager.default.removeItem(at: entry)
        }
        for id in attachmentIds where UUID(uuidString: id) != nil {
            let target = workspace.appendingPathComponent("attachments", isDirectory: true).appendingPathComponent(id)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        }
    }

    /// Removes cached content of one workspace (disconnect, workspace removal).
    public func purge(workspaceId: String) { try? FileManager.default.removeItem(at: root.appendingPathComponent(workspaceId, isDirectory: true)) }
}

extension WorkspaceSync {
    public static func downloadKey(_ w: String, _ f: String) -> String { "download:\(w):\(f)" }

    /// User-initiated download through the typed object route; the verified bytes land in the cache.
    public func download(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, file: FileRecord, cache: FileCache) async {
        let sync = self
        await engine.enqueue(Self.downloadKey(workspace.id, file.id), priority: .user, force: true) {
            let cacheLease = await sync.store.writer.fileCacheLease()
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let encrypted = try await api.client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) != nil
            if !encrypted, let (temp, hash) = try await sync.largeDownload(file, api: api) {
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                _ = try await sync.store.writer.cacheFile(at: temp, for: file, verifiedHash: hash, cache: cache, lease: cacheLease)
                await sync.store.writer.touch([ChangeKey(.files, workspace.id)])
                return
            }
            if !encrypted, let transfers = sync.transfers, let objectId = file.storageObjectId, let sha = file.sha256,
               let presigned = try? await api.presignedDownloadURL(objectId: objectId), presigned.sha256 == nil || presigned.sha256 == sha {
                // Unsigned background download from the object store; verified against the file's sha256 before caching.
                let key = "download:" + file.id + ":" + sha
                let downloaded = try await transfers.download(key: key, url: presigned.url, towerHost: api.client.origin.url.host)
                defer { Task { await transfers.forget(key) } }
                guard try SHA256Hex.ofFile(downloaded) == sha else { throw TowerError.malformed("file checksum") }
                _ = try await sync.store.writer.cacheFile(at: downloaded, for: file, cache: cache, lease: cacheLease)
                await sync.store.writer.touch([ChangeKey(.files, workspace.id)])
                return
            }
            let object = try await api.fileObject(workspaceId: workspace.id, appNpub: workspace.appNpub, fileId: file.id, expectedObject: file.storageObjectId)
            try Task.checkCancellation()
            let current = FileRecord(workspaceId: file.workspaceId, id: file.id, scopeId: file.scopeId, channelId: file.channelId, folderId: file.folderId,
                                     storageObjectId: file.storageObjectId, displayName: file.displayName, description: file.description,
                                     contentType: object.contentType ?? file.contentType, sizeBytes: object.bytes.count, sha256: object.sha256,
                                     archived: file.archived, rowVersion: file.rowVersion, createdAt: file.createdAt, updatedAt: file.updatedAt, raw: file.raw)
            _ = try await sync.store.writer.cacheFile(object.bytes, for: encrypted ? file : current, cache: cache, lease: cacheLease)
            await sync.store.writer.touch([ChangeKey(.files, workspace.id)])
        }
    }

    /// Foreground file export uses the authenticated typed route and returns only verified cached bytes.
    /// It does not mistake an object-store transfer or an enqueued job for a completed save.
    public func fileForExport(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, file: FileRecord, cache: FileCache) async throws -> URL {
        let sync = self
        return try await engine.perform(Self.downloadKey(workspace.id, file.id)) {
            let cacheLease = await sync.store.writer.fileCacheLease()
            try await sync.identity.requireReader(npub: connection.signerNpub)
            if let cached = cache.cached(file) { return cached }
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            let encrypted = try await api.client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) != nil
            if !encrypted, let (temp, hash) = try await sync.largeDownload(file, api: api) {
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                let url = try await sync.store.writer.cacheFile(at: temp, for: file, verifiedHash: hash, cache: cache, lease: cacheLease)
                await sync.store.writer.touch([ChangeKey(.files, workspace.id)])
                return url
            }
            let object = try await api.fileObject(workspaceId: workspace.id, appNpub: workspace.appNpub, fileId: file.id, expectedObject: file.storageObjectId)
            try Task.checkCancellation()
            if let expected = file.sha256, expected != object.sha256 { throw TowerError.malformed("file changed; refresh Files and retry") }
            let url = try await sync.store.writer.cacheFile(object.bytes, for: file, cache: cache, lease: cacheLease)
            await sync.store.writer.touch([ChangeKey(.files, workspace.id)])
            return url
        }
    }

    /// Chat attachment bytes (signed `GET /api/v4/storage/:id/content` on the pinned origin), cached by object id.
    public func downloadAttachment(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, objectId: String, cache: FileCache, attachment: MessageAttachment? = nil) async {
        let sync = self
        await engine.enqueue("attachment:\(workspace.id):\(objectId)", priority: .visible) {
            let target = cache.root.appendingPathComponent(workspace.id, isDirectory: true).appendingPathComponent("attachments", isDirectory: true)
                .appendingPathComponent(objectId)
            guard !FileManager.default.fileExists(atPath: target.path) else { return }
            let cacheLease = await sync.store.writer.fileCacheLease()
            try await sync.identity.requireSigner(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            if let scope = try await api.client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) {
                // Sync-encrypted workspace: the stored object is a sealed blob; only its decrypted bytes enter the cache.
                let sealed = try await api.storageContent(objectId: objectId)
                let bytes = try await SyncEncryption.shared.keyring.openBlob(sealed, objectId: objectId, scope: scope)
                try Task.checkCancellation()
                try await sync.store.writer.cacheAttachment(bytes, at: target, lease: cacheLease)
                await sync.store.writer.touch([ChangeKey(.messages, workspace.id)])
                return
            }
            if let services = api.client.coreServices {
                try services.require(workspace: workspace.id, app: workspace.appNpub)
                let (_, resource) = try await services.messageResource(objectId)
                if resource.size > Multipart.part {
                    let temp = try await resource.download()
                    defer { try? FileManager.default.removeItem(at: temp) }
                    try Task.checkCancellation()
                    try await sync.store.writer.cacheAttachment(from: temp, at: target, lease: cacheLease)
                    await sync.store.writer.touch([ChangeKey(.messages, workspace.id)])
                    return
                }
            }
            if api.client.coreServices == nil, let boundary = sync.boundary, let attachment,
               attachment.storageObjectId == objectId, (attachment.sizeBytes ?? 0) > Multipart.part, attachment.sha256 != nil {
                let temp = try await TransferResource(client: api.client, boundary: boundary, attachment: attachment).download()
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                try await sync.store.writer.cacheAttachment(from: temp, at: target, lease: cacheLease)
                await sync.store.writer.touch([ChangeKey(.messages, workspace.id)])
                return
            }
            let bytes = try await api.storageContent(objectId: objectId)
            try Task.checkCancellation()
            try await sync.store.writer.cacheAttachment(bytes, at: target, lease: cacheLease)
            await sync.store.writer.touch([ChangeKey(.messages, workspace.id)])
        }
    }
}

extension FileCache {
    public func attachment(workspaceId: String, objectId: String) -> URL? {
        let url = root.appendingPathComponent(workspaceId, isDirectory: true).appendingPathComponent("attachments", isDirectory: true).appendingPathComponent(objectId)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// Caller cancellation is recorded synchronously, before the scheduler's asynchronous cancellation hop.
private final class MentionFileCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
