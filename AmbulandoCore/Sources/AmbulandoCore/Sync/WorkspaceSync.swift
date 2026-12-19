import Foundation

/// The workspace read path: nStack descriptor → workspace discovery → scopes → channels, materialised into
/// the local store. All work is scheduled through `SyncEngine`; views only read the store.
public struct WorkspaceSync: Sendable {
    public let store: LocalStore
    public let engine: SyncEngine
    public let identity: IdentityService
    public let transport: HTTPTransport
    /// Live-update state per workspace (event stream batches, poll requests, diagnostics).
    public let live: LiveRegistry
    /// Background `URLSession` transfers for presigned object-store URLs, when the app provides them.
    public let transfers: BackgroundTransfers?
    public let boundary: WorkspaceBoundary?
    let attentionAccess = AttentionPreferenceAccess()
    let inboxSnapshots = InboxSnapshots()
    public let discoveryOnly: Bool
    public let coreApplication: CoreApplicationRuntime?
    private let writeActivity: WorkspaceActivity?

    public init(store: LocalStore, engine: SyncEngine, identity: IdentityService, transport: HTTPTransport,
                live: LiveRegistry = LiveRegistry(), transfers: BackgroundTransfers? = nil,
                boundary: WorkspaceBoundary? = nil, discoveryOnly: Bool = false, coreApplication: CoreApplicationRuntime? = nil,
                writeActivity: WorkspaceActivity? = nil) {
        self.store = store; self.engine = engine; self.identity = identity; self.transport = transport
        self.live = live; self.transfers = transfers
        self.boundary = boundary; self.discoveryOnly = discoveryOnly; self.coreApplication = coreApplication
        self.writeActivity = writeActivity
    }

    /// A workspace-level access refusal fences further writes while discovery reconciles cached data.
    func revokeWriteReadiness(_ workspace: WorkspaceRecord) async {
        guard boundary?.workspaceId == workspace.id, boundary?.appNpub == workspace.appNpub,
              let writeActivity, let lease = try? engine.activity.lease() else { return }
        writeActivity.pause()
        try? await store.writer.forgetWorkspaceWrites(workspaceId: workspace.id, activity: engine.activity, lease: lease)
    }

    func api(origin: TowerOrigin, signed: Bool = true) -> TowerAPI {
        TowerAPI(client: TowerClient(origin: origin, transport: transport, signer: signed ? identity : nil), transfers: transfers)
    }

    /// Reads the public descriptor for an origin the user typed. No identity is used.
    public func checkDescriptor(origin: TowerOrigin) async throws -> NStackDescriptor {
        try await api(origin: origin, signed: false).descriptor()
    }

    /// Validates the descriptor, binds the origin to the unlocked identity, and persists the connection.
    public func connect(origin: TowerOrigin) async throws -> ConnectionRecord {
        guard case .unlocked(let npub) = await identity.state else { throw IdentityError.locked }
        let descriptor = try await checkDescriptor(origin: origin)
        return try await store.writer.saveConnection(ConnectionRecord(origin: origin, signerNpub: npub, towerNpub: descriptor.stack?.tower_npub))
    }

    /// Discovery job: authoritative workspace list for the connection, then each workspace's scopes.
    public func discover(_ connection: ConnectionRecord, priority: SyncPriority = .visible, force: Bool = false, includeTyped: Bool = false) async {
        let sync = self
        await engine.enqueue("discover:\(connection.id)", priority: priority, force: force, retries: SyncBackoff.readRetries) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let origin = try TowerOrigin(connection.origin)
            let typed: [WorkspaceRecord]
            if includeTyped { typed = try await sync.api(origin: origin).workspaces() }
            else if try await CoreWorkspaceDiscovery.needsTypedDiscovery(connection: connection, store: sync.store) { typed = try await sync.api(origin: origin).workspaces() }
            else { typed = [] }
            var workspaces = try await CoreWorkspaceDiscovery.merge(connection: connection, typed: typed, store: sync.store, identity: sync.identity, transport: sync.transport)
            if let boundary = sync.boundary {
                workspaces = workspaces.filter { $0.id == boundary.workspaceId && $0.appNpub == boundary.appNpub }
            }
            try Task.checkCancellation()
            try await sync.store.writer.replaceWorkspaces(connectionId: connection.id, workspaces)
            // Keeps an enabled background credential pinned to exactly the workspaces this identity can see.
            try? await sync.identity.updateBackgroundWorkspaces(origin: origin, workspaceIds: workspaces.map(\.id))
            if !sync.discoveryOnly {
                for workspace in workspaces { await sync.refreshWorkspace(connection, workspace, priority: .background, force: force) }
            }
        }
    }

    /// Scopes job for one workspace; on success schedules one channel job per scope.
    public func refreshWorkspace(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, priority: SyncPriority = .visible, force: Bool = false,
                                 includeDirectory: Bool = true) async {
        if await refreshCoreApplication(priority: priority, force: force) { return }
        let sync = self
        await engine.enqueue("scopes:\(workspace.id)", priority: priority, force: force, retries: SyncBackoff.readRetries) {
            try await sync.identity.requireReader(npub: connection.signerNpub)
            let api = sync.api(origin: try TowerOrigin(connection.origin))
            await SyncEncryptionAdmin.maintain(client: api.client, workspaceId: workspace.id, appNpub: workspace.appNpub, identity: sync.identity, signerNpub: connection.signerNpub)
            let scopes = try await api.scopes(workspaceId: workspace.id, appNpub: workspace.appNpub)
            try Task.checkCancellation()
            // Fetch every visible scope before pruning any source list: a channel may have moved to a
            // destination whose list used to be scheduled later. Canonical rows relocate cached contents.
            var lists: [(ScopeRecord, [ChannelRecord])] = []
            for scope in scopes {
                let channels = try await api.channels(workspaceId: workspace.id, scopeId: scope.id, appNpub: workspace.appNpub)
                lists.append((scope, channels))
            }
            try Task.checkCancellation()
            for (scope, channels) in lists {
                try await sync.store.writer.upsertChannels(workspaceId: workspace.id, scopeId: scope.id, channels, complete: false)
            }
            try await sync.store.writer.upsertScopes(workspaceId: workspace.id, scopes, complete: true)
            for (scope, channels) in lists {
                try await sync.store.writer.upsertChannels(workspaceId: workspace.id, scopeId: scope.id, channels, complete: true)
                for channel in channels {
                    if try await sync.store.reader.channelSync(workspaceId: workspace.id, channelId: channel.id)?.complete != true {
                        await sync.catchUpChannel(connection, workspace, channelId: channel.id, priority: .background)
                    }
                }
            }
            if includeDirectory { await sync.refreshDirectory(connection, workspace, priority: .background) }
        }
    }
}

extension WorkspaceSync {
    /// The local installation catalogue is the durable source for create-only backfill.
    public func refreshPrivateSiteLinks(
        installationChanged: Bool,
        installed: @escaping @MainActor @Sendable () -> [PrivateSiteLink],
        receive: @escaping @MainActor @Sendable ([PrivateSiteLink]) -> Void
    ) async {
        guard let boundary, let writeActivity else { return }
        let key = "private-site-links:" + boundary.id
        await engine.enqueue(key, priority: .background, force: true, retries: SyncBackoff.readRetries,
                             replacePending: installationChanged) {
            try await identity.requireSigner(npub: boundary.signerNpub)
            let lease = try writeActivity.lease()
            let cached = try await store.reader.state(key)
            if let cached, let links = try? JSONDecoder().decode([PrivateSiteLink].self, from: Data(cached.utf8)) {
                await receive(links.filter { $0.valid(in: boundary) })
            }
            // Generic app rows have a dedicated NStack contract. FreshCoreTransport only
            // projects File operations locally. Keep its backend and boundary checks here.
            let network: any HTTPTransport
            if let app = (transport as? CoreServiceProviding)?.coreServices?.app {
                guard app.boundary == boundary else { throw TowerError.unsafePath }
                network = CoreHostTransport(base: app.backend.transport, app: app)
            } else { network = transport }
            let gated = WorkspaceHTTPTransport(base: network, activity: writeActivity)
            let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: gated,
                                     signer: BoundarySigner(inner: identity, signerNpub: boundary.signerNpub))
            let directory = try PrivateSiteDirectory(boundary: boundary, client: client)
            guard try await client.encryptedScope(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub) == nil else { return }
            let (links, occupied) = try await directory.list()
            try writeActivity.check(lease)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let value = String(decoding: try encoder.encode(links), as: UTF8.self)
            if value != cached {
                try await store.writer.setState(key, value)
                await receive(links)
            }
            var seen = occupied
            for link in await installed() where link.valid(in: boundary) && seen.insert(link.key(boundary.signerNpub)).inserted {
                try writeActivity.check(lease)
                try await identity.requireSigner(npub: boundary.signerNpub)
                try await directory.create(link)
            }
        }
    }
}
