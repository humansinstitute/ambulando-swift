import AmbulandoCore
import Foundation
import Observation

/// One exact account/workspace/application boundary, including its independently owned sync lifecycle.
@MainActor @Observable
final class EnabledWorkspaceEntry: Identifiable {
    nonisolated let boundary: WorkspaceBoundary
    let connection: ConnectionRecord
    var workspace: WorkspaceRecord
    var enabled = false
    var collapsed = false
    var colour: WorkspaceColour = .blue
    // The boundary is immutable. SwiftUI/AX asks for identity repeatedly during divider tracking;
    // hashing it here on every lookup needlessly re-enters SHA256 in the UI hot path.
    nonisolated let id: String
    var navigation: NavigationSnapshot { query.value }
    @ObservationIgnored let query = LiveQuery<NavigationSnapshot>(initial: NavigationSnapshot())
    @ObservationIgnored var runtime: NativeWorkspaceRuntime?

    init(connection: ConnectionRecord, workspace: WorkspaceRecord) throws {
        boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        id = boundary.id
        self.connection = connection; self.workspace = workspace
    }

    func observe(_ store: LocalStore) {
        let workspaceId = workspace.id, connection = connection
        query.start(store: store, matches: { key in
            [.scopes, .channels, .viewStates, .tasks, .docs, .threads, .members, .appState, .access, .workspaces, .profiles].contains(key.table)
        }) {
            guard try await store.reader.workspaces(connectionId: connection.id).contains(where: { $0.id == workspaceId }) else {
                return NavigationSnapshot(workspaceId: workspaceId, loaded: true, accessLost: true)
            }
            let scopes = try await store.reader.scopes(workspaceId: workspaceId)
            let channels = try await store.reader.channels(workspaceId: workspaceId)
            let order = try await store.reader.state(WorkspaceSync.scopeOrderKey(workspaceId))
            let collapsed = try await store.reader.state(WorkspaceSync.collapsedKey(connectionId: connection.id, workspaceId: workspaceId))
            let names = try await store.reader.people(workspaceId: workspaceId).names
            let groups = SidebarNavigation.groups(scopes: scopes, channels: channels, personalOrder: ScopeOrdering.decode(order))
            var labels: [String: String] = [:]
            for channel in channels { labels[channel.id] = SidebarNavigation.label(channel, viewerNpub: connection.signerNpub, names: names) }
            return NavigationSnapshot(workspaceId: workspaceId, groups: groups, collapsed: Set(ScopeOrdering.decode(collapsed)),
                                      unread: try await store.reader.unreadChannelIds(workspaceId: workspaceId), labels: labels, loaded: true)
        }
    }
}

@MainActor
final class NativeWorkspaceRuntime {
    #if os(macOS)
    var routineListCache: MacRoutineListCache?
    #endif
    let store: LocalStore
    let coreRuntime: CoreApplicationRuntime?
    /// Personal Inbox outbox/hydration for this exact boundary: the core engine on a generic workspace, the typed engine on a typed one.
    let personalInbox: PersonalInboxSender?
    /// Typed workspaces only: the approved-profile gate and the manager's approval. Nil on a generic workspace.
    let typedInbox: TypedInboxRuntime?
    /// Why a typed workspace has no Inbox runtime (error code only); nil when it has one or the workspace is generic.
    private(set) var typedInboxFailure: String?
    let sync: WorkspaceSync
    let engine: SyncEngine
    let activity: WorkspaceActivity
    let writeActivity: WorkspaceActivity
    let stream: LiveStream
    let outbox: OutboxSender
    let writes: WriteSender
    let saver: DocumentSaver
    let manager: ScopeChannelManager
    let transferQueue: TransferQueue?
    let uploads: ComposerUploads
    let fileCache: FileCache
    var corePollTask: Task<Void, Never>?
    var validated = false
    /// Membership and application access were verified on this activation; enough to open sends, unlike `validated`.
    var accessValidated = false
    var attemptedColdValidation = false
    var writeAuthority: WorkspaceWriteConfirmation.Authority { coreRuntime?.writeAuthority ?? .typedMembership }
    /// Last startup failure as stage, status and server code only (no ids, text or URLs); nil after a clean start.
    var lastStartupFailure: String?
    var starting: Task<Void, Never>?
    var startRevision = UUID()
    var resumeRetry: Task<Void, Never>?
    var resumeFailures = 0

    init(entry: EnabledWorkspaceEntry, store: LocalStore, shared: SyncEngine, identity: IdentityService, outboxGuard: OutboxGuardSlot? = nil,
         transport: HTTPTransport, freshApplication: ((WorkspaceActivity, WorkspaceActivity) throws -> CoreApplicationClient)? = nil, events: EventStreamTransport, background: BackgroundTransfers?, staging: URL, cacheRoot: URL,
         afterWikiCreate: @escaping @Sendable (ConnectionRecord, WriteItem, DocRecord, LocalStore, DocumentSaver, WorkspaceRecord) async throws -> Void) throws {
        self.store = store
        activity = WorkspaceActivity(enabled: false)
        writeActivity = WorkspaceActivity(enabled: false)
        engine = SyncEngine(parent: shared, namespace: entry.id, connectionNamespace: entry.boundary.connectionNamespace, activity: activity)
        let fresh = try freshApplication?(activity, writeActivity)
        let selectedTransport: any HTTPTransport
        if let fresh { selectedTransport = FreshCoreTransport(app: fresh, store: store) }
        else { selectedTransport = transport }
        let readActivity = activity, writeGate = writeActivity
        let workspaceEngine = engine
        let inbox = fresh.flatMap { app -> PersonalInboxSender? in
            guard app.schema.tables["inbox_bindings"] != nil else { return nil }
            // The Inbox's Chief of Staff is the one assigned in Settings, read from its local cache (offline and relaunch safe).
            let assignment = ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: entry.boundary, ownerNpub: entry.workspace.ownerNpub)
            return PersonalInboxSender(engine: workspaceEngine, inbox: CorePersonalInboxEngine(app: app, store: store), writeActivity: writeGate, assignment: assignment)
        }
        // A typed workspace has no core application: its Inbox is the typed engine over typed App Data, gated by the manager's approval.
        var typed: TypedInboxRuntime?
        if fresh == nil {
            do {
                typed = try TypedInboxRuntime.make(
                    boundary: entry.boundary, store: store, signer: identity,
                    transport: NativeDirectTransport(base: WorkspaceHTTPTransport(base: selectedTransport, activity: readActivity),
                                                     writeActivity: writeGate, boundary: entry.boundary),
                    engine: workspaceEngine, writeActivity: writeGate,
                    assignment: ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: entry.boundary, ownerNpub: entry.workspace.ownerNpub))
            } catch {
                // Fail closed: no typed Inbox runtime, captures are not accepted for this workspace. The code is kept for diagnostics only.
                typedInboxFailure = (error as? FreshCoreError)?.code ?? String(describing: type(of: error))
            }
        }
        typedInbox = typed
        personalInbox = inbox ?? typed?.sender
        // Each completed catch-up (activation, the core poll, background refresh) resumes queued Inbox captures and choices,
        // including a transient outage while this workspace stays open and the Inbox screen is not visible. A completed
        // catch-up proves the backend is reachable, so it bypasses the Inbox key's backoff; refused items are not retried.
        let caughtUp: (@Sendable () async -> Void)? = inbox.map { sender in { @Sendable in await sender.kickIfNeeded(force: true) } }
        coreRuntime = fresh.map { CoreApplicationRuntime(app: $0, store: store, activity: readActivity, writeActivity: writeGate, connectionId: entry.connection.id,
                                                         caughtUp: caughtUp) }
        let guarded = WorkspaceHTTPTransport(base: selectedTransport, activity: activity)
        // Per-workspace cancellable transfers use the bounded foreground scheduler. They never enter a shared,
        // workspace-unqualified system transfer registry.
        sync = WorkspaceSync(store: store, engine: engine, identity: identity, transport: guarded, boundary: entry.boundary,
                             coreApplication: coreRuntime, writeActivity: writeGate)
        stream = LiveStream(sync: sync, transport: WorkspaceEventStreamTransport(base: events, activity: activity))
        let writeTransport = WorkspaceHTTPTransport(base: guarded, activity: writeActivity)
        outbox = OutboxSender(store: store, engine: engine, identity: identity, transport: writeTransport, staging: staging, guardSlot: outboxGuard)
        let sync = sync, workspace = entry.workspace
        saver = DocumentSaver(store: store, identity: identity, transport: writeTransport, freshDocuments: fresh.map { CoreDocumentService(app: $0, store: store) })
        let saver = saver
        writes = WriteSender(store: store, engine: engine, identity: identity, transport: writeTransport, staging: staging,
                             afterNotificationWrite: { connection, workspaceId in
            guard workspaceId == workspace.id else { return }
            await sync.refreshNotifications(connection, workspace, priority: .background)
        }, afterWikiCreate: { connection, item, created in
            try await afterWikiCreate(connection, item, created, store, saver, workspace)
        })
        manager = ScopeChannelManager(store: store, identity: identity, transport: writeTransport)
        let pasted = ComposerUploadTransfer(engine: engine, identity: identity, transport: writeTransport)
        let connection = entry.connection
        if let fresh, let background {
            transferQueue = try? TransferQueue(app: fresh, store: store, background: background, staging: staging, gate: writeGate) {
                _ = await sync.refreshCoreApplication(priority: .background, force: true)
            }
        } else if let background {
            let client = TowerClient(origin: try TowerOrigin(connection.origin), transport: writeTransport, signer: identity)
            transferQueue = try? TransferQueue(client: client, boundary: entry.boundary, store: store, background: background,
                                               staging: staging, gate: writeGate) { channel in
                await sync.refreshFiles(connection, workspace, channelId: channel, force: true)
            }
        } else { transferQueue = nil }
        let queue = transferQueue
        uploads = ComposerUploads(store: store, staging: staging, appNpub: entry.boundary.appNpub) { job in
            let size = try job.staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            if size > TransferQueue.threshold {
                guard let queue else { throw ComposerUploadError.tooLarge }
                return try await queue.attach(job)
            }
            guard size <= TowerAPI.maxDownloadBytes else { throw ComposerUploadError.tooLarge }
            return try await pasted.upload(job, connection: connection)
        }
        fileCache = FileCache(root: cacheRoot.appendingPathComponent(entry.id, isDirectory: true))
        transferQueue?.useCache(fileCache)
    }

    func startCorePolling() {
        guard corePollTask == nil, coreRuntime != nil else { return }
        let sync = sync
        corePollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, self.activity.isEnabled else { return }
                _ = await sync.refreshCoreApplication(priority: .background, force: true)
            }
        }
    }
    func stopForeground() async {
        corePollTask?.cancel(); corePollTask = nil
        await stream.stop()
    }
    func pause() async {
        transferQueue?.suspend()
        writeActivity.pause()
        activity.pause() // synchronous gate precedes all actor hops
        validated = false
        accessValidated = false
        startRevision = UUID()
        starting?.cancel(); starting = nil
        resumeRetry?.cancel(); resumeRetry = nil
        resumeFailures = 0
        await engine.pause()
        await stopForeground()
        await saver.forgetAll()
    }
}

struct NativeWorkspaceListing: Equatable, Sendable {
    var connection: ConnectionRecord
    var workspace: WorkspaceRecord
}

/// Typed App Data queries use POST but are read-only. All mutations still require the write gate.
private struct NativeDirectTransport: HTTPTransport {
    let base: WorkspaceHTTPTransport
    let writeActivity: WorkspaceActivity
    let boundary: WorkspaceBoundary

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "GET" || request.httpMethod == "HEAD" { return try await base.send(request) }
        let prefix = "/api/v5/workspaces/\(boundary.workspaceId)/apps/\(boundary.appNpub)/tables/"
        if request.httpMethod == "POST", let url = request.url,
           let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath, path.hasPrefix(prefix) {
            let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 2, parts[1] == "query", !parts[0].isEmpty, parts[0].utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) { return try await base.send(request) }
        }
        return try await WorkspaceHTTPTransport(base: base, activity: writeActivity).send(request)
    }
}
