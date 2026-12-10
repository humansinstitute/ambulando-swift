import Foundation

/// Scheduled by the existing boundary SyncEngine. Views continue to read SQLite while pages arrive.
public actor CoreApplicationRuntime {
    public let app: CoreApplicationClient
    public let store: LocalStore
    public let activity: WorkspaceActivity
    public let writeActivity: WorkspaceActivity
    public nonisolated var writeAuthority: WorkspaceWriteConfirmation.Authority {
        .freshInstallation(version: app.schema.version, sha256: app.schema.sha256)
    }
    let connectionId: String?
    private var catchingUp = false
    /// Runs after each completed catch-up (activation, poll, reconnect, background refresh) with writes reopened.
    /// Lifecycle owners use it to resume their own durable queues; it must only schedule work, never wait on the network.
    let caughtUp: (@Sendable () async -> Void)?
    public init(app: CoreApplicationClient, store: LocalStore, activity: WorkspaceActivity, writeActivity: WorkspaceActivity, connectionId: String? = nil,
                caughtUp: (@Sendable () async -> Void)? = nil) {
        self.app = app; self.store = store; self.activity = activity; self.writeActivity = writeActivity; self.connectionId = connectionId
        self.caughtUp = caughtUp
    }
    public func catchUp() async throws {
        guard !catchingUp else { return }
        catchingUp = true; defer { catchingUp = false }
        let lease = try activity.lease()
        do {
            try await activity.withLease(lease) { [self] in try await run() }
            try? await store.writer.rememberWorkspaceWrites(boundary: app.boundary, authority: writeAuthority,
                                                            activity: activity, lease: lease)
            if let caughtUp, activity.isEnabled { await caughtUp() }
        }
        catch {
            try activity.check(lease)
            if error is CancellationError || Task.isCancelled {
                writeActivity.pause()
                throw error
            }
            let transient = ConnectionFailure.isTransient(error)
            if !transient || !writeActivity.usesRememberedDeadline { writeActivity.pause() }
            if !transient {
                try? await store.writer.forgetWorkspaceWrites(workspaceId: app.boundary.workspaceId, activity: activity, lease: lease)
            }
            if let denied = error as? FreshCoreError, denied.code == "workspace_access_removed" {
                try await store.writer.invalidateCoreWorkspaceAccess(boundary: app.boundary, connectionId: connectionId)
            }
            throw error
        }
    }
    private func run() async throws {
        try await app.validateInstallation()
        await store.writer.bindWorkspaceActivity(activity)
        try await store.writer.prepareCoreRows()
        var cursor = try await store.reader.coreCursor(boundary: app.boundary)
        var snapshot = cursor == nil, resetOnce = false
        if snapshot { try await store.writer.startCoreSnapshot(boundary: app.boundary) }
        var seen = Set<String>(), ensuredDisplayScope = false
        for _ in 0..<500 {
            let page: CoreApplicationPage
            do { page = try await app.syncPage(cursor: cursor) }
            catch let error as FreshCoreError where error.code == "reset_required" && !resetOnce {
                resetOnce = true; snapshot = true; cursor = nil; seen.removeAll()
                try await app.requireBoundary()
                try await store.writer.startCoreSnapshot(boundary: app.boundary)
                // Preserve the current cache/outbox while constructing the replacement snapshot.
                continue
            }
            try await app.requireBoundary()
            guard seen.insert(page.cursor).inserted else { throw FreshCoreError("app_sync_cursor_repeated") }
            guard snapshot || page.phase == "delta" else { throw FreshCoreError("unexpected_app_snapshot") }
            try await store.writer.retainCorePage(boundary: app.boundary, rows: page.rows, snapshot: snapshot)
            if snapshot {
                if !page.hasMore {
                    let staged = try await store.reader.coreRows(boundary: app.boundary, snapshot: true)
                    try await project(staged, graph: page.graph, authority: page.authority, complete: true)
                    try await app.requireBoundary()
                    try await store.writer.pruneCoreSnapshot(boundary: app.boundary)
                    try await store.writer.finishCoreSnapshot(boundary: app.boundary)
                    try await store.writer.saveCoreCursor(boundary: app.boundary, cursor: page.cursor)
                    snapshot = false
                }
            } else {
                try await project(page.rows, graph: page.graph, authority: page.authority, complete: false)
                try await app.requireBoundary()
                try await store.writer.saveCoreCursor(boundary: app.boundary, cursor: page.cursor)
            }
            cursor = page.cursor
            // Snapshot completion always gets a final delta, including an empty snapshot.
            if page.phase == "delta" && !page.hasMore {
                try await app.validateInstallation()
                try await app.requireBoundary()
                try activity.check()
                writeActivity.resume()
                if !ensuredDisplayScope {
                    ensuredDisplayScope = true
                    let id = try CoreCanonicalIds.directMessageScope(workspace: app.boundary.workspaceId, app: app.boundary.appNpub, viewer: app.boundary.signerNpub)
                    let scopes = try await store.reader.coreRows(boundary: app.boundary, table: "scopes")
                    if !scopes.contains(where: { $0.id == id && !$0.deleted }) {
                        _ = try await CoreMessagingService(app: app, store: store).ensureDisplayScope()
                        continue // Materialize its actual row through the journal, never directly in a view.
                    }
                }
                return
            }
        }
        throw FreshCoreError("app_sync_page_limit")
    }
    private func project(_ rows: [CoreApplicationRow], graph: CoreJSON, authority: CoreJSON, complete: Bool) async throws {
        let boundary = app.boundary, workspace = boundary.workspaceId
        var scopes: [ScopeRecord] = [], channels: [ChannelRecord] = []
        let retained = complete ? rows : try await store.reader.coreRows(boundary: boundary)
        let participants = retained.filter { $0.table == "channel_participants" }
        try await store.writer.savePersonalInboxDirectory(workspaceId: workspace, authority: authority)
        let inboxChannel = try PersonalInboxKeys(boundary: boundary).channelId
        for entry in rows {
            try await app.requireBoundary()
            if entry.table == "messages", !entry.deleted, entry.row["container_id"]?.text == inboxChannel, let body = entry.row["body"]?.text {
                // The Inbox screen observes its own rows only; a capture body that arrives through the journal notifies it here.
                try await store.writer.upsertPersonalInboxSourceMessage(workspaceId: workspace, messageId: entry.id, body: body)
            }
            if entry.deleted {
                if personalInboxCoreTables.contains(entry.table) {
                    // A journal delete may carry the row without `deleted_at`; keep it as a tombstone, never as live.
                    var tombstone = entry.row.fields ?? [:]
                    if tombstone["deleted_at"]?.text == nil { tombstone["deleted_at"] = .string("deleted") }
                    try await store.writer.upsertPersonalInboxRow(workspaceId: workspace, table: entry.table, row: .object(tombstone))
                    continue
                }
                let tombstone: EventPlan.Tombstone?
                switch entry.table {
                case "messages": tombstone = .message(entry.id)
                case "threads": tombstone = .thread(entry.id)
                case "tasks": tombstone = .task(entry.id)
                case "docs": tombstone = .doc(entry.id)
                case "files": tombstone = .file(entry.id)
                case "task_comments", "doc_comments": tombstone = .comment(entry.id)
                case "reactions": tombstone = .reaction(entry.id)
                default: tombstone = nil
                }
                if let tombstone { try await store.writer.applyTombstones(workspaceId: workspace, [tombstone]) }
                continue
            }
            let bytes = try CoreNativeProjection.row(entry, boundary: boundary, schema: app.schema, graph: graph, authority: authority, participants: participants)
            switch entry.table {
            case "scopes": scopes.append(try ScopeRecord(raw: bytes))
            case "channels": channels.append(try ChannelRecord(raw: bytes))
            case "threads": try await store.writer.upsertThreads(workspaceId: workspace, [ThreadRecord(raw: bytes)])
            case "messages": try await store.writer.upsertMessages([MessageRecord(raw: bytes)])
            case "reactions": try await store.writer.upsertReaction(ReactionRecord(raw: bytes))
            case "tasks": try await store.writer.upsertTasks(workspaceId: workspace, [TaskRecord(raw: bytes)])
            case "docs": try await store.writer.upsertDocs(workspaceId: workspace, [DocRecord(raw: bytes)])
            case "files": try await store.writer.upsertFiles(workspaceId: workspace, [FileRecord(raw: bytes)])
            case "task_comments": try await store.writer.upsertComments(workspaceId: workspace, [CommentRecord(raw: bytes, parent: .task)])
            case "doc_comments": break // Project body and independent resolution revisions together below.
            default:
                if personalInboxCoreTables.contains(entry.table) {
                    try await store.writer.upsertPersonalInboxRow(workspaceId: workspace, table: entry.table, row: entry.row)
                }
                // Remaining generic rows remain durable; this does not pretend an unsupported native producer exists.
            }
        }
        var changedComments = Set(rows.filter { $0.table == "doc_comments" }.map(\.id))
        changedComments.formUnion(rows.filter { $0.table == "doc_comment_resolutions" }.compactMap { $0.row["comment_id"]?.text })
        let resolutions = retained.filter { $0.table == "doc_comment_resolutions" }
        for comment in retained where comment.table == "doc_comments" && !comment.deleted && changedComments.contains(comment.id) {
            let raw = try await CoreDocComments(services: .init(app: app, store: store)).project(comment, resolutions: resolutions, graph: graph, authority: authority)
            try await store.writer.upsertComments(workspaceId: workspace, [CommentRecord(raw: raw.canonicalData(), parent: .doc)])
        }
        try await app.requireBoundary()
        if complete || !scopes.isEmpty { try await store.writer.upsertScopes(workspaceId: workspace, scopes, complete: false) }
        let scopeIds = Set(channels.map(\.scopeId))
        for scopeId in scopeIds {
            try await app.requireBoundary()
            let selected = channels.filter { $0.scopeId == scopeId }
            if complete || !selected.isEmpty { try await store.writer.upsertChannels(workspaceId: workspace, scopeId: scopeId, selected, complete: false) }
        }
        try await app.requireBoundary()
        try await store.writer.reconcileCoreNavigation(boundary: boundary, snapshot: complete)
        if complete { try await store.writer.pruneCoreCommentCaches(boundary: boundary, authorized: retained) }
        try await store.writer.revalidateCoreAgentCache(boundary: boundary, rows: retained, graph: graph, authority: authority)
        try await projectPersonal(retained, graph: graph, authority: authority, complete: complete)
    }
    private func projectPersonal(_ rows: [CoreApplicationRow], graph: CoreJSON, authority: CoreJSON, complete: Bool) async throws {
        let sources = Dictionary(grouping: rows.filter { !$0.deleted }, by: \.table)
        let mapping = ["thread": "threads", "task": "tasks", "document": "docs", "file": "files", "channel": "channels"]
        func source(_ type: String, _ id: String) -> CoreApplicationRow? {
            guard let table = mapping[type], let row = sources[table]?.first(where: { $0.id == id }),
                  let container = row.row["container_id"]?.text,
                  graph["resources"]?.values?.contains(where: { $0["id"]?.text == container && $0["effective_permissions"]?["read"]?.flag == true }) == true else { return nil }
            return row
        }
        var pins: [PinRecord] = [], views: [ViewStateRecord] = []
        for entry in sources["personal_pins"] ?? [] {
            guard let type = entry.row["resource_type"]?.text, let id = entry.row["resource_id"]?.text,
                  let target = source(type, id) else { continue }
            var fields = entry.row.fields!
            let targetFields = try CoreJSON.parse(CoreNativeProjection.row(target, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority))
            fields["scope_id"] = targetFields["scope_id"] ?? .null
            fields["channel_id"] = type == "channel" ? .string(id) : targetFields["channel_id"] ?? .null
            pins.append(try PinRecord(raw: CoreJSON.object(fields).canonicalData()))
        }
        for (type, table) in mapping where type != "channel" {
            for entry in sources[table] ?? [] {
                guard source(type, entry.id) != nil, entry.row["activity_version"]?.text != nil else { continue }
                let target = try CoreJSON.parse(CoreNativeProjection.row(entry, boundary: app.boundary, schema: app.schema, graph: graph, authority: authority))
                let personal = sources["resource_view_states"]?.first { $0.row["resource_type"]?.text == type && $0.row["resource_id"]?.text == entry.id }
                let view: CoreJSON = .object(["workspace_id": .string(app.boundary.workspaceId), "resource_type": .string(type), "resource_id": .string(entry.id),
                    "scope_id": target["scope_id"] ?? .null, "channel_id": target["channel_id"] ?? .null, "activity_version": entry.row["activity_version"]!,
                    "viewed_activity_version": personal?.row["viewed_activity_version"] ?? .string("0"), "row_version": personal?.row["row_version"] ?? .string("0"),
                    "updated_at": entry.row["updated_at"] ?? .string("")])
                views.append(try ViewStateRecord(raw: view.canonicalData()))
            }
        }
        try await app.requireBoundary()
        if let connectionId { try await store.writer.upsertPins(connectionId: connectionId, workspaceId: app.boundary.workspaceId, pins, complete: true) }
        try await store.writer.upsertViewStates(workspaceId: app.boundary.workspaceId, views, complete: true, authoritative: true)
        let order = (sources["scope_orders"] ?? []).filter { item in
            sources["scopes"]?.contains(where: { $0.id == item.row["scope_id"]?.text }) == true
        }.sorted { ($0.row["order_position"]?.number ?? 0) < ($1.row["order_position"]?.number ?? 0) }.compactMap { $0.row["scope_id"]?.text }
        try await store.writer.setState(WorkspaceSync.scopeOrderKey(app.boundary.workspaceId), String(decoding: JSONEncoder().encode(order), as: UTF8.self))
    }

}
