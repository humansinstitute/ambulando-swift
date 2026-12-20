import AmbulandoCore
import Foundation
import SwiftUI

/// What the labelled, sandboxed web view shows: an HTML naplet. WApps and Context Tree artifact pages have HTTPS
/// addresses of their own and open as in-app browser tabs instead (`BrowserModel.launch`).
enum WebContentSource: Hashable, Codable {
    case htmlNaplet(canvasId: String, napletId: String, title: String)
    case installedNapplet(key: String, title: String)
    case dailyMetrics
    case workspaceReport
    case screeningRoom
    case runtimeApp(id: String, title: String)
}

/// The viewer's pins with the state of any pin or unpin still waiting in the write queue.
struct PinsSnapshot: Sendable, Equatable {
    var items: [PinnedItem] = []
    /// Latest queued pin write per resource (`type:id`), overlaid on the stored state until Tower acknowledges it.
    var pending: [String: WriteItem] = [:]
    var stored: [String: Bool] = [:]
    var orderWrite: WriteItem?
    var loaded = false

    static func key(_ type: PinRecord.ResourceType, _ id: String) -> String { "\(type.rawValue):\(id)" }

    /// Pinned as the user last asked (a pending write wins over the stored row).
    func isPinned(_ type: PinRecord.ResourceType, _ id: String) -> Bool {
        if let write = pending[Self.key(type, id)], write.isPending, let pinned = write.payloadObject["pinned"] as? Bool { return pinned }
        return stored[Self.key(type, id)] ?? false
    }

    func failure(_ type: PinRecord.ResourceType, _ id: String) -> WriteItem? {
        pending[Self.key(type, id)].flatMap { $0.isPending ? nil : $0 }
    }
}

extension AppModel {
    // MARK: Surfaces (Canvas, Context, Agents, Toolbox)

    func openContextTree(_ workspace: WorkspaceRecord, scopeId: String, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshContextTree(c, workspace, scopeId: scopeId, force: force) }
    }

    func openContextComponent(_ workspace: WorkspaceRecord, scopeId: String, componentId: String, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshContextReferences(c, workspace, scopeId: scopeId, componentId: componentId, force: force) }
    }

    func openCanvases(_ workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshCanvases(c, workspace, force: force) }
    }

    func openCanvas(_ workspace: WorkspaceRecord, canvasId: String, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshCanvas(c, workspace, canvasId: canvasId, force: force) }
    }

    /// Runs one confirmed canvas edit (`CanvasEditor`) for the selected workspace. Errors come back classified for the
    /// board; a result for a workspace the user has since left is dropped.
    func editCanvas<T: Sendable>(_ body: @escaping @Sendable (CanvasEditor, ConnectionRecord, WorkspaceRecord) async throws -> T) async -> Result<T, CanvasEditError> {
        guard let sync, let connection, let workspace = selectedWorkspace else { return .failure(.unexpected("No workspace is selected.")) }
        guard isUnlocked else { return .failure(.locked) }
        let epoch = wikiContextEpoch
        do {
            let value = try await body(CanvasEditor(sync: sync), connection, workspace)
            guard epoch == wikiContextEpoch, selectedWorkspace?.appNpub == workspace.appNpub, self.connection?.id == connection.id, selectedWorkspace?.id == workspace.id else { return .failure(.unexpected("The workspace changed before Tower answered.")) }
            return .success(value)
        } catch let error as CanvasEditError {
            return .failure(error)
        } catch {
            return .failure(.unexpected(error.localizedDescription))
        }
    }

    func nstackAgentConnections(_ workspace: WorkspaceRecord) async throws -> [NStackAutopilotConnection] {
        guard let sync, let connection, isUnlocked, workspace.id == selectedWorkspace?.id,
              workspace.appNpub == selectedWorkspace?.appNpub else { throw IdentityError.locked }
        return try await sync.nstackAgentConnections(connection, workspace)
    }

    func discoverNStackAgents(_ workspace: WorkspaceRecord, connectionId: String = "", address: String = "") async throws -> NStackAgentSetup {
        guard let sync, let connection, isUnlocked, workspace.id == selectedWorkspace?.id,
              workspace.appNpub == selectedWorkspace?.appNpub else { throw IdentityError.locked }
        return try await sync.discoverNStackAgents(connection, workspace, connectionId: connectionId, address: address)
    }

    func installNStackAgents(_ setup: NStackAgentSetup, selected: Set<String>, workspace: WorkspaceRecord, freshChannelId: String? = nil, freshHostConnectionId: String? = nil, watching: Bool = false, allowInbox: Bool = false) async throws -> [CoreEnrollmentReview] {
        guard let sync, let connection, isUnlocked, workspace.id == selectedWorkspace?.id,
              workspace.appNpub == selectedWorkspace?.appNpub else { throw IdentityError.locked }
        return try await sync.installNStackAgents(setup, selected: selected, connection: connection, workspace: workspace, freshChannelId: freshChannelId, freshHostConnectionId: freshHostConnectionId, watching: watching, allowInbox: allowInbox)
    }

    func approveFreshAgentEnrollment(_ setup: NStackAgentSetup, review: CoreEnrollmentReview) async throws {
        guard let sync, let connection, let workspace = selectedWorkspace, isUnlocked else { throw IdentityError.locked }
        try await sync.approveFreshAgentEnrollment(connection, workspace, setup: setup, review: review)
    }
    func cancelFreshAgentEnrollment(_ review: CoreEnrollmentReview) async throws {
        guard let sync, let connection, let workspace = selectedWorkspace else { throw TowerError.unsafePath }
        try await sync.cancelFreshAgentEnrollment(connection, workspace, review: review)
    }

    func setFreshInboxProducer(_ agent: WorkspaceAgentRecord, enabled: Bool, workspace: WorkspaceRecord) async throws {
        guard let sync, let connection, isUnlocked, workspace.id == selectedWorkspace?.id else { throw IdentityError.locked }
        try await sync.setFreshInboxProducer(connection, workspace, agent: agent, enabled: enabled)
    }

    /// Agents and the activity of the context's channels (bounded by `WorkspaceSync.agentActivityChannelLimit`).
    func openAgents(_ workspace: WorkspaceRecord, channelIds: [String], force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshAgents(c, workspace, channelIds: channelIds, force: force) }
    }

    /// The open conversation's agent lifecycles with their newest public commentary (and recovery of missed entries).
    func openThreadActivity(_ threadId: String, channelId: String, in workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshThreadActivity(c, workspace, channelId: channelId, threadId: threadId, force: force) }
    }

    /// Tower's activity for the Deck's channels, so "Agent working" is current without opening Agents (bounded).
    func openDeckActivity(_ workspace: WorkspaceRecord, channelIds: [String]) {
        let channels = Array(channelIds.prefix(WorkspaceSync.agentActivityChannelLimit))
        withWorkspace(workspace) { sync, c in
            for channel in channels { await sync.refreshAgentActivity(c, workspace, channelId: channel, priority: .background, reuseRecent: true) }
        }
    }

    /// A board shown on a canvas or opened full screen: requested at user priority (coalesces with a queued job; a stored
    /// current version is not fetched again).
    func openBoard(_ board: BoardReference, in workspace: WorkspaceRecord) {
        withWorkspace(workspace) { sync, c in await sync.refreshBoard(c, workspace, board: board, priority: .user) }
    }

    func openToolbox(_ workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in
            await sync.refreshToolbox(c, workspace, force: force)
            await sync.refreshInstalledNapplets(c, workspace, force: force)
        }
    }

    func ensureThread(_ threadId: String, in workspace: WorkspaceRecord) {
        withWorkspace(workspace) { sync, c in await sync.ensureThread(c, workspace, threadId: threadId) }
    }

    /// Opens a conversation by id in Chat. A thread not stored yet is fetched first (bounded wait); one that cannot be read
    /// is reported instead of opening an empty screen.
    func openThreadById(_ threadId: String) {
        guard let store, let sync, let connection, let workspace = selectedWorkspace else { return }
        let epoch = wikiContextEpoch
        Task {
            guard epoch == wikiContextEpoch else { return }
            if (try? await store.reader.thread(workspaceId: workspace.id, id: threadId)) == nil {
                guard epoch == wikiContextEpoch else { return }
                await sync.ensureThread(connection, workspace, threadId: threadId)
                for _ in 0..<50 {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard epoch == wikiContextEpoch else { return }
                    if (try? await store.reader.thread(workspaceId: workspace.id, id: threadId)) != nil { break }
                    if syncError(forKey: WorkspaceSync.threadRecordKey(workspace.id, threadId)) != nil { break }
                }
            }
            let stored = try? await store.reader.thread(workspaceId: workspace.id, id: threadId)
            guard epoch == wikiContextEpoch else { return }
            if stored != nil { openThreadMention(threadId) }
            else { notice = "This conversation is not available on this \(Device.name)." }
        }
    }

    // MARK: Pins

    func observePins(connection: ConnectionRecord, workspaceId: String) {
        guard let store else { return }
        let connectionId = connection.id
        pins.start(store: store, matches: { key in
            (key.workspaceId == workspaceId && [.pins, .writes, .files, .tasks, .docs, .threads, .channels, .messages, .members, .agents].contains(key.table)) || key.table == .profiles
        }) {
            async let items = store.reader.pinnedItems(connectionId: connectionId, workspaceId: workspaceId)
            async let writes = store.reader.writes(connectionId: connectionId, workspaceId: workspaceId)
            var pending: [String: WriteItem] = [:]
            let allWrites = try await writes
            for write in allWrites where write.kind == .pinSet {
                guard let type = write.string("resource_type").flatMap(PinRecord.ResourceType.init(rawValue:)), let id = write.targetId else { continue }
                pending[PinsSnapshot.key(type, id)] = write   // rows are in creation order: the latest wins
            }
            let list = try await items
            return PinsSnapshot(items: list, pending: pending,
                                stored: Dictionary(list.map { (PinsSnapshot.key($0.pin.resourceType, $0.pin.resourceId), true) }, uniquingKeysWith: { a, _ in a }),
                                orderWrite: allWrites.last { $0.kind == .pinMove }, loaded: true)
        }
        if let workspace = workspaces.value.first(where: { $0.id == workspaceId }), let sync, canRead {
            Task { await sync.refreshPins(connection, workspace, priority: .background) }
        }
    }

    /// One immutable typed target/anchor CAS through the existing durable queue.
    func movePin(_ item: PinnedItem, before anchor: PinnedItem?, in workspace: WorkspaceRecord) {
        guard let store, let connection else { return }
        let connectionId = connection.id, epoch = wikiContextEpoch
        Task {
            do {
                let supported = try await store.reader.state("pin-order-support:\(connectionId):\(workspace.id)") == "1"
                guard epoch == wikiContextEpoch else { return }
                guard supported else {
                    notice = "Pin ordering needs the updated Tower connection. Refresh and try again."
                    return
                }
                let target = item.pin
                var payload: [String: any Sendable] = ["resource_type": target.resourceType.rawValue,
                    "resource_id": target.resourceId, "expected_row_version": target.rowVersion,
                    "mutation_id": UUID().uuidString.lowercased()]
                if let anchor {
                    payload["before"] = ["resource_type": anchor.pin.resourceType.rawValue,
                        "resource_id": anchor.pin.resourceId, "expected_row_version": anchor.pin.rowVersion] as [String: any Sendable]
                }
                submit(WriteIntent(kind: .pinMove, targetId: target.resourceId, payload: payload), in: workspace)
            } catch { if epoch == wikiContextEpoch { notice = error.localizedDescription } }
        }
    }

    /// Pins or unpins through the durable write queue. The expected row version is the stored pin's (0 if never pinned);
    /// a stale one is re-read and either found already done or reported without silently rebasing.
    func setPinned(_ pinned: Bool, type: PinRecord.ResourceType, id: String, in workspace: WorkspaceRecord) {
        guard let store, let connection else { return }
        let connectionId = connection.id, epoch = wikiContextEpoch
        Task {
            let stored = try? await store.reader.pin(connectionId: connectionId, workspaceId: workspace.id, type: type, resourceId: id)
            guard epoch == wikiContextEpoch else { return }
            submit(WriteIntent(kind: .pinSet, targetId: id, payload: ["resource_type": type.rawValue, "pinned": pinned,
                                                                       "expected_row_version": stored?.rowVersion ?? 0,
                                                                       "mutation_id": UUID().uuidString.lowercased()]), in: workspace)
        }
    }
}


extension AppModel {
    private func dailyMetricsPlacementKey(_ workspace: WorkspaceRecord) -> String {
        "apps.daily-tracker:" + [connection?.id ?? "", connection?.origin ?? "", connection?.signerNpub ?? "", workspace.id].joined(separator: "|")
    }
    func dailyMetricsVisible(_ workspace: WorkspaceRecord) -> Bool {
        _ = dailyMetricsPlacementRevision
        return UserDefaults.standard.object(forKey: dailyMetricsPlacementKey(workspace) + ":hidden") as? Bool != true
    }
    func setDailyMetricsVisible(_ visible: Bool, in workspace: WorkspaceRecord) {
        UserDefaults.standard.set(!visible, forKey: dailyMetricsPlacementKey(workspace) + ":hidden")
        dailyMetricsPlacementRevision += 1
    }
    func dailyMetricsLast(_ workspace: WorkspaceRecord) -> Bool {
        _ = dailyMetricsPlacementRevision
        return UserDefaults.standard.bool(forKey: dailyMetricsPlacementKey(workspace) + ":last")
    }
    func setDailyMetricsLast(_ last: Bool, in workspace: WorkspaceRecord) {
        UserDefaults.standard.set(last, forKey: dailyMetricsPlacementKey(workspace) + ":last")
        dailyMetricsPlacementRevision += 1
    }
    /// Device-local test flag for the built-in Screening Room during the installed-napplet pilot.
    static let legacyScreeningPreference = "legacyScreeningRoom"
    func openScreeningRoom(in workspace: WorkspaceRecord) {
        guard selectedWorkspaceId == workspace.id, selectedWorkspace?.appNpub == workspace.appNpub else { return }
        let open = { [self] in
            toolboxPath.append(.webContent(workspaceId: workspace.id, source: .screeningRoom))
            show(.toolbox)
        }
        if fileNappletNavigation?(open) != true { open() }
    }
    func openDailyMetrics(in workspace: WorkspaceRecord) {
        guard selectedWorkspaceId == workspace.id else { return }
        let open = { [self] in
            toolboxPath.append(.webContent(workspaceId: workspace.id, source: .dailyMetrics))
            show(.toolbox)
        }
        if fileNappletNavigation?(open) == true { return }
        open()
    }
    /// Existing internal link handling only; this does not register an OS universal-link domain.
    func handleAppLink(_ url: URL) -> OpenURLAction.Result {
        #if os(macOS)
        if NSiteAddress.reserved(url) { resolveSite(url); return .handled }
        #elseif !GRANDPARENT_CHAT
        // Private aliases resolve only to a verified local installation, never to the web.
        if NSiteAddress.reserved(url) { resolveInstalledAlias(url); return .handled }
        #endif
        if url.path == "/flight-deck", let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
           parts.queryItems?.contains(where:{ $0.name == "nappletFile" }) == true {
            guard let workspace = selectedWorkspace, let c = connection else { return .handled }
            let absolute = url.host == nil ? c.origin.trimmingCharacters(in:CharacterSet(charactersIn:"/")) + url.absoluteString : url.absoluteString
            guard let id = try? GenericNappletFileLink.parse(absolute,origin:c.origin,workspace:workspace.id) else {
                notice = "This app link belongs to another workspace or server, or is invalid."; return .handled
            }
            let open = { [self] in toolboxPath.append(.file(workspaceId:workspace.id,fileId:id)); show(.toolbox) }
            if fileNappletNavigation?(open) != true { open() }; return .handled
        }
        if url.path == "/flight-deck", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let napplets = parts.queryItems?.filter({ $0.name == "napplet" }), napplets.count == 1, let napplet = napplets[0].value, ["daily-tracker", "workspace-report", "screening-room"].contains(napplet) {
            if url.host != nil && (url.scheme != "https" || url.user != nil || url.password != nil || url.host?.lowercased() != URL(string: connection?.origin ?? "")?.host?.lowercased() || url.port != URL(string: connection?.origin ?? "")?.port) { return browser.handleLink(url) }
            let workspaces = parts.queryItems?.filter { $0.name == "workspaceid" } ?? []
            guard workspaces.count == 1, let workspace = selectedWorkspace, workspaces[0].value == workspace.id else {
                notice = "This app link belongs to another workspace or server."; return .handled
            }
            if napplet == "screening-room" { openScreeningRoom(in: workspace); return .handled }
            if napplet == "workspace-report" { openWorkspaceReport(in: workspace) } else { openDailyMetrics(in: workspace) }; return .handled
        }
        return browser.handleLink(url)
    }
}

// Uses the same current-origin link and guarded native navigation policy as Daily Metrics.
extension AppModel {
    func openWorkspaceReport(in workspace: WorkspaceRecord) {
        guard selectedWorkspaceId == workspace.id else { return }
        let open = { [self] in
            toolboxPath.append(.webContent(workspaceId: workspace.id, source: .workspaceReport)); show(.toolbox)
        }
        if fileNappletNavigation?(open) == true { return }; open()
    }
}


extension AppModel {
    /// Close only the active matching File destination; preserve the preceding screen and other tabs.
    func closeGenericNapplet(fileId: String, workspaceId: String) -> Bool {
        guard selectedWorkspaceId == workspaceId, let key = Self.pathKey(mode),
              self[keyPath:key].last == .file(workspaceId:workspaceId,fileId:fileId) else { return false }
        self[keyPath:key].removeLast()
        return true
    }
}
