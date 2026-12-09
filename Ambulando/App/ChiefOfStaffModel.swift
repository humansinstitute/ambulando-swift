import AmbulandoCore
import Foundation
import Observation

/// What the Topics screen was showing (search, filters, the selected topic). The model holds it, so leaving the screen and coming back
/// finds it as it was left instead of starting over.
@MainActor @Observable
final class ChiefOfStaffBrowseState {
    var query = ""
    var section = "products"
    var kindFilter = ""
    var platformFilter = ""
    var recentFirst = false
    var includeArchived = false
    var selectedTopicId: String?
}

/// Per-workspace-boundary Chief of Staff state on the main actor.
///
/// Discovery and reads go through `ChiefOfStaffService` (which coalesces through `SyncEngine`);
/// late responses after workspace/account switch are dropped; private topic state is cleared
/// immediately on workspace switch, access loss, or assignment/epoch change.
@MainActor @Observable
final class ChiefOfStaffModel {
    enum AssignmentState: Equatable {
        case idle
        case loading
        case needsSetup
        case ready(ChiefOfStaffAssignment, channelId: String, fileId: String, versionId: String)
        case error(String)
    }

    typealias ReadyCohort = ChiefOfStaffReadyCohort
    typealias CohortState = ChiefOfStaffCohortState
    typealias Freshness = ChiefOfStaffFreshness

    let boundary: WorkspaceBoundary
    @ObservationIgnored private let service: ChiefOfStaffService
    @ObservationIgnored private let isCurrent: @MainActor (WorkspaceBoundary) -> Bool
    @ObservationIgnored private var inflight: Task<Void, Never>?
    @ObservationIgnored private var lastAssignmentCheck: Date?
    @ObservationIgnored private var cacheRevision: String?
    @ObservationIgnored private var canonicalChannelId: String?
    @ObservationIgnored private var canonicalFileId: String?

    private(set) var assignmentState: AssignmentState = .idle
    @ObservationIgnored let loader = ChiefOfStaffCohortLoader()
    var cohortState: CohortState { loader.state }
    var freshness: Freshness { loader.freshness }
    let browse = ChiefOfStaffBrowseState()
    private(set) var lastReconciliation: ChiefOfStaffScheduleReconciliationResult?
    private(set) var saving = false
    private(set) var actionError: String?
    private(set) var actionNotice: String?

    init(
        boundary: WorkspaceBoundary,
        service: ChiefOfStaffService,
        isCurrent: @escaping @MainActor (WorkspaceBoundary) -> Bool
    ) {
        self.boundary = boundary
        self.service = service
        self.isCurrent = isCurrent
    }

    var currentAssignment: ChiefOfStaffAssignment? {
        if case .ready(let assignment, _, _, _) = assignmentState { return assignment }
        return nil
    }

    var assignedAgentNpub: String? {
        currentAssignment?.assignedNpub
    }

    var assignedDisplayName: String? {
        currentAssignment?.assignedDisplayName
    }

    var viewerCanAccessCohort: Bool {
        guard let agent = assignedAgentNpub else { return false }
        return boundary.signerNpub == service.ownerNpub || boundary.signerNpub == agent
    }

    /// Honest status badge distinguishing unassigned, restricted, pending setup, scheduled/running/healthy/error/stale.
    var statusLabel: String {
        guard let assignment = currentAssignment else {
            if case .loading = assignmentState { return "Checking…" }
            if case .error = assignmentState { return "Verification required" }
            return "Unassigned"
        }
        guard assignment.isAssigned else { return "Unassigned" }
        switch cohortState {
        case .restricted:
            return "Assigned · Private index (Owner & Agent)"
        case .pendingSetup, .idle:
            return "Assigned · Index setup pending"
        case .loading:
            return "Assigned · Checking index…"
        case .error:
            return "Assigned · Index error"
        case .indexUnavailable(let why):
            return "Assigned · \(why.title)"
        case .ready(let cohort):
            switch cohort.jobStatus.scheduleState {
            case "healthy": return "Healthy"
            case "running": return "Running"
            case "scheduled": return "Scheduled"
            case "error": return "Error"
            case "disabled_stale": return "Disabled (stale assignment)"
            default: return "Assigned · Index setup pending"
            }
        }
    }

    /// Cached Solo destination; network is only needed for missing navigation metadata.
    func existingDeck(store: LocalStore) async throws -> ChannelRecord {
        let cached = await service.cachedAssignment()
        let assignment: ChiefOfStaffAssignment
        if let current = cached?.assignment ?? currentAssignment { assignment = current }
        else {
            await refresh()
            guard let current = currentAssignment else { throw ChiefOfStaffError.integrity("No Chief of Staff is assigned.") }
            assignment = current
        }
        let assignmentCache = await service.cachedAssignment()
        guard let agent = assignment.assignedNpub, isCurrent(boundary) else { throw CancellationError() }
        func local() async throws -> ChannelRecord? {
            let scopes = try await store.reader.scopes(workspaceId: boundary.workspaceId)
            let channels = try await store.reader.channels(workspaceId: boundary.workspaceId)
            return try ChiefOfStaffOntologyLogic.existingDeckChannel(workspaceId: boundary.workspaceId,
                scopes: scopes, channels: channels, viewerNpub: boundary.signerNpub, agentNpub: agent)
        }
        var channel = try await local()
        if channel == nil {
            try await service.discoverDeckNavigation(store: store)
            channel = try await local()
        }
        let latestCache = await service.cachedAssignment()
        guard isCurrent(boundary), latestCache == assignmentCache, (latestCache?.assignment ?? currentAssignment) == assignment else { throw CancellationError() }
        guard let channel else { throw ChiefOfStaffError.integrity("Your Chief of Staff Deck is unavailable. No replacement was created.") }
        return channel
    }

    /// `force: false` is opening the screen: what is stored is shown first, the assignment is re-verified only when not checked recently,
    /// and the index is updated by delta in the background. A user-requested refresh (`force`) always re-verifies.
    func refresh(verifyAcl: Bool = false, force: Bool = true) async {
        guard isCurrent(boundary) else { return }
        if let inflight {
            await inflight.value
            return
        }
        let work = Task { await self.performRefresh(verifyAcl: verifyAcl, force: force) }
        inflight = work
        await work.value
        inflight = nil
    }

    func reconcileLocalRemovals() async {
        let next = await service.cacheRevision()
        guard next != cacheRevision, isCurrent(boundary) else { return }
        cacheRevision = next
        if await service.cachedAssignment() == nil {
            clearDerivedState()
        }
    }

    func clearDerivedState() {
        assignmentState = .idle
        loader.reset()
        lastAssignmentCheck = nil
        lastReconciliation = nil
        actionError = nil
        actionNotice = nil
        canonicalChannelId = nil
        canonicalFileId = nil
    }

    private func performRefresh(verifyAcl: Bool, force: Bool) async {
        // Local first: the stored assignment and the stored index are shown before any request is made.
        if case .idle = assignmentState {
            assignmentState = .loading
            if let cached = await service.cachedAssignment(), isCurrent(boundary) {
                canonicalChannelId = cached.canonicalChannelId
                canonicalFileId = cached.canonicalFileId
                assignmentState = .ready(
                    cached.assignment,
                    channelId: cached.canonicalChannelId ?? "",
                    fileId: cached.canonicalFileId ?? "",
                    versionId: ""
                )
            }
        }
        guard isCurrent(boundary) else { clearDerivedState(); return }

        // The cached assignment names the agent and epoch, so the index updates at once while the assignment is verified alongside.
        var early: (agent: String, epoch: Int, task: Task<Void, Never>)?
        if let assignment = currentAssignment, let agent = assignment.assignedNpub {
            let epoch = assignment.assignmentEpoch
            early = (agent, epoch, Task { await self.refreshCohort(for: assignment) })
        }
        let recentlyVerified = lastAssignmentCheck.map { Date().timeIntervalSince($0) < Self.assignmentRecheck } ?? false
        if !force, !verifyAcl, recentlyVerified, let early {
            await early.task.value
            return
        }

        do {
            let result = try await service.readAssignment(
                verifyAcl: verifyAcl,
                expectedCanonicalChannelId: canonicalChannelId,
                expectedCanonicalFileId: canonicalFileId
            )
            guard isCurrent(boundary) else { early?.task.cancel(); clearDerivedState(); return }
            cacheRevision = await service.cacheRevision()
            lastAssignmentCheck = Date()
            switch result {
            case .needsSetup, .needsFile:
                early?.task.cancel()
                canonicalChannelId = nil
                canonicalFileId = nil
                assignmentState = .needsSetup
                loader.state = .idle
                loader.freshness = .idle
            case .ready(let channel, let file, let versionId, let assignment):
                canonicalChannelId = channel.id
                canonicalFileId = file.id
                assignmentState = .ready(assignment, channelId: channel.id, fileId: file.id, versionId: versionId)
                if let early, early.agent == assignment.assignedNpub, early.epoch == assignment.assignmentEpoch {
                    await early.task.value
                } else {
                    early?.task.cancel()
                    loader.state = .idle
                    loader.freshness = .idle
                    await refreshCohort(for: assignment)
                }
            }
        } catch is CancellationError {
            early?.task.cancel()
            if !isCurrent(boundary) { clearDerivedState() }
        } catch {
            guard isCurrent(boundary) else { early?.task.cancel(); clearDerivedState(); return }
            if error is ChiefOfStaffError || CachedContentFailure.invalidates(error) {
                early?.task.cancel()
                await service.forgetCache()
                canonicalChannelId = nil
                canonicalFileId = nil
                loader.state = .idle
                loader.freshness = .idle
                assignmentState = .error(Self.message(error))
            } else if case .ready = assignmentState {
                // A cached assignment stays in use when the network cannot confirm it right now; the update indicator says so.
                if let early { await early.task.value }
                if case .ready = cohortState { loader.freshness = .failed(Self.message(error)) }
            } else {
                assignmentState = .error(Self.message(error))
            }
        }
    }

    /// Seconds a verified assignment is trusted when the screen is merely re-opened.
    private static let assignmentRecheck: TimeInterval = 300

    private func refreshCohort(for assignment: ChiefOfStaffAssignment) async {
        guard isCurrent(boundary) else { clearDerivedState(); return }
        guard let agentNpub = assignment.assignedNpub else {
            loader.state = .idle
            return
        }
        if !viewerCanAccessCohort {
            loader.state = .restricted
            return
        }
        let epoch = assignment.assignmentEpoch
        let service = self.service
        let source = ChiefOfStaffCohortSource(
            cached: { await service.cachedCohort(agentNpub: agentNpub, assignmentEpoch: epoch) },
            read: { progress in try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: epoch, progress: progress) }
        )
        let boundary = self.boundary
        await loader.load(source: source, epoch: epoch, isCurrent: { [weak self] in self?.isCurrent(boundary) == true }, describe: Self.message)
        if !isCurrent(boundary) { clearDerivedState() }
    }

    func saveAssignment(
        agentNpub: String?,
        scopeIdForSetup: String?,
        reconcileSchedule: ChiefOfStaffScheduleReconciler? = nil
    ) async {
        guard isCurrent(boundary), !saving else { return }
        saving = true
        actionError = nil
        actionNotice = nil
        defer { saving = false }
        let expectedRev = currentAssignment?.assignmentRevision
        do {
            let saved = try await service.setAssignment(
                agentNpub: agentNpub,
                expectedRevision: expectedRev,
                scopeIdForSetup: scopeIdForSetup,
                reconcileSchedule: reconcileSchedule
            )
            guard isCurrent(boundary) else { clearDerivedState(); return }
            canonicalChannelId = saved.channel.id
            canonicalFileId = saved.file.id
            assignmentState = .ready(saved.assignment, channelId: saved.channel.id, fileId: saved.file.id, versionId: saved.versionId)
            loader.state = .idle
            lastReconciliation = saved.reconciliation
            switch saved.reconciliation {
            case .reconciled(_, let state):
                actionNotice = agentNpub == nil
                    ? "Chief of Staff removed and schedule reconciled (\(state))."
                    : "Chief of Staff saved and schedule reconciled (\(state))."
            case .accepted(_, let state):
                actionNotice = agentNpub == nil
                    ? "Chief of Staff removed. Autopilot accepted the schedule cleanup (\(state)); status updates when it finishes."
                    : "Chief of Staff saved. Autopilot accepted index setup (\(state)); status updates when it finishes."
            case .unavailable(let reason):
                actionNotice = agentNpub == nil
                    ? "Chief of Staff removed. \(reason)"
                    : "Chief of Staff saved. \(reason)"
            case .failed(let reason):
                actionError = "Assignment saved, but schedule reconciliation failed: \(reason)"
            }
            await refreshCohort(for: saved.assignment)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(boundary) else { return }
            actionError = Self.message(error)
        }
    }

    func appendCorrection(_ correction: ChiefOfStaffCorrection) async -> Bool {
        guard isCurrent(boundary), !saving, let assignment = currentAssignment, let agentNpub = assignment.assignedNpub else {
            return false
        }
        saving = true
        actionError = nil
        actionNotice = nil
        defer { saving = false }
        do {
            let updated = try await service.appendCorrection(
                agentNpub: agentNpub,
                assignmentEpoch: assignment.assignmentEpoch,
                correction: correction
            )
            guard isCurrent(boundary) else { clearDerivedState(); return false }
            let boundary = self.boundary
            _ = await loader.replaceCorrections(updated, isCurrent: { [weak self] in self?.isCurrent(boundary) == true })
            guard isCurrent(boundary) else { clearDerivedState(); return false }
            actionNotice = "Correction saved."
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrent(boundary) else { return false }
            actionError = Self.message(error)
            return false
        }
    }

    static func message(_ error: Error) -> String {
        if let err = error as? ChiefOfStaffError { return err.localizedDescription }
        if case TowerError.http(let status, _, _) = error {
            if status == 403 { return "You don’t have permission to access this Chief of Staff resource." }
            if status == 404 { return "This Chief of Staff record is no longer available." }
        }
        return error.localizedDescription
    }
}

// MARK: - AppModel wiring

extension AppModel {
    /// Per-workspace-boundary Chief of Staff model, created on first use and cleared on workspace/account switch.
    func chiefOfStaffModel(for workspace: WorkspaceRecord) -> ChiefOfStaffModel? {
        guard isUnlocked, let sync, let connection, let boundary = selectedWorkspaceBoundary,
              workspace.id == selectedWorkspace?.id,
              workspace.appNpub == selectedWorkspace?.appNpub
        else { return nil }
        if let existing = chiefOfStaffModels[boundary.id] { return existing }
        guard var service = try? sync.chiefOfStaff(connection, workspace) else { return nil }
        // Only a typed workspace can have the topic index tables; every other workspace never makes an App Data request for them.
        service.tablesPackage = workspaceEntries.first { $0.boundary == boundary }?.runtime?.typedInbox?.chiefOfStaffPackage
        let model = ChiefOfStaffModel(boundary: boundary, service: service) { [weak self] b in
            self?.isUnlocked == true && self?.selectedWorkspaceBoundary == b
        }
        chiefOfStaffModels[boundary.id] = model
        return model
    }

    var activeChiefOfStaffModel: ChiefOfStaffModel? {
        guard let workspace = selectedWorkspace else { return nil }
        return chiefOfStaffModel(for: workspace)
    }

    /// Mac opens the existing self-DM Deck; iPhone retains its previous Chat path pending parity.
    func openNoteToSelf() {
        #if os(macOS)
        openNoteToSelfDeck()
        #else
        guard let workspace = selectedWorkspace, let connection, let manager, let sync, let store,
              isUnlocked, let boundary = selectedWorkspaceBoundary, openingSelfNotes.insert(boundary.id).inserted else { return }
        let epoch = wikiContextEpoch
        Task { @MainActor in
            defer { openingSelfNotes.remove(boundary.id) }
            @MainActor func current() -> Bool {
                epoch == wikiContextEpoch && selectedWorkspaceBoundary == boundary && isUnlocked && self.connection?.signerNpub == connection.signerNpub
            }
            do {
                // A partial cache cannot prove absence. Read all authorized pages before every manual attempt,
                // including after an uncertain create; never automatically retry a non-idempotent POST.
                let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(connection.origin), transport: sync.transport, signer: sync.identity))
                let scopes = try await api.scopes(workspaceId: workspace.id, appNpub: workspace.appNpub)
                guard current() else { return }
                guard scopes.allSatisfy({ $0.workspaceId == workspace.id }) else { throw TowerError.malformed("scope workspace") }
                var channels: [ChannelRecord] = []
                for scope in scopes {
                    let rows = try await api.channels(workspaceId: workspace.id, scopeId: scope.id, appNpub: workspace.appNpub)
                    guard current() else { return }
                    guard rows.allSatisfy({ $0.workspaceId == workspace.id && $0.scopeId == scope.id }) else { throw TowerError.malformed("channel workspace") }
                    channels += rows
                }
                let channel: ChannelRecord
                if let existing = DirectMessagePlanner.existing(in: channels, participants: [connection.signerNpub]) {
                    channel = existing
                } else {
                    guard let scope = ChiefOfStaffOntologyLogic.directMessageScope(scopes: scopes) else {
                        notice = "Note to self is unavailable: this workspace has no direct-message scope."
                        return
                    }
                    channel = try await manager.createDirectMessage(connection, workspace, scopeId: scope.id,
                        participantNpub: connection.signerNpub, authoritativeChannels: channels)
                }
                guard current() else { return }
                try await store.writer.upsertScopes(workspaceId: workspace.id, scopes, complete: false)
                try await store.writer.upsertChannels(workspaceId: workspace.id, scopeId: channel.scopeId, [channel], complete: false)
                guard current() else { return }
                selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
                show(.chat)
                chatInboxRoute = nil
                chatPath = [.channel(workspaceId: workspace.id, channelId: channel.id)]
            } catch {
                guard current() else { return }
                notice = "Could not open Note to self. Refresh and try again; creation was not automatically retried. \(error.localizedDescription)"
            }
        }
        #endif
    }

    #if os(macOS)
    private func openNoteToSelfDeck() {
        guard !isCurrentViewLocked, let workspace = selectedWorkspace, let connection, let sync,
              isUnlocked, let boundary = selectedWorkspaceBoundary else { return }
        if fileNappletNavigation?({ self.openNoteToSelfDeck() }) == true { return }
        guard openingSelfNotes.insert(boundary.id).inserted else { return }
        let epoch = wikiContextEpoch
        Task { @MainActor in
            defer { openingSelfNotes.remove(boundary.id) }
            @MainActor func current() -> Bool {
                epoch == wikiContextEpoch && selectedWorkspaceBoundary == boundary && !isCurrentViewLocked && isUnlocked
                    && self.connection?.signerNpub == connection.signerNpub
            }
            do {
                let channel = try await sync.existingSelfDeck(connection, workspace)
                guard current() else { return }
                focusedThread = nil
                chooseInSidebar(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
            } catch {
                guard current() else { return }
                notice = "Could not open Note to self Deck: \(error.localizedDescription)"
            }
        }
    }
    #endif

    func openChiefOfStaffTopics() {
        guard let workspace = selectedWorkspace?.id else { return }
        if fileNappletNavigation?({ self.openChiefOfStaffTopics() }) == true { return }
        deckPath = [.chiefOfStaffTopics(workspaceId: workspace)]
        show(.deck)
    }

    /// Opens the existing assigned-agent Deck, preserving the explicit Message action in Topics.
    func openChiefOfStaffDeck() {
        guard !isCurrentViewLocked, let workspace = selectedWorkspace, let store,
              let cos = chiefOfStaffModel(for: workspace) else { return }
        if fileNappletNavigation?({ self.openChiefOfStaffDeck() }) == true { return }
        let boundary = selectedWorkspaceBoundary
        let epoch = wikiContextEpoch
        Task { @MainActor in
            do {
                let channel = try await cos.existingDeck(store: store)
                guard epoch == wikiContextEpoch, selectedWorkspaceBoundary == boundary, !isCurrentViewLocked else { return }
                focusedThread = nil
                chooseInSidebar(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
            } catch {
                guard epoch == wikiContextEpoch, selectedWorkspaceBoundary == boundary else { return }
                notice = "Could not open Chief of Staff Deck: \(error.localizedDescription)"
            }
        }
    }

    /// Revalidates the active workspace's Chief of Staff assignment and opens the viewer's OWN authorized 2-party DM
    /// with the assigned agent (`{viewerNpub, assignedNpub}` in the DM scope). Never opens another member's DM,
    /// self-DM, or group DM; refreshes remote DM channels before creating to avoid duplicates.
    func openChiefOfStaffDM() {
        guard let workspace = selectedWorkspace,
              let connection,
              let cos = chiefOfStaffModel(for: workspace),
              let manager
        else { return }
        let boundary = selectedWorkspaceBoundary
        let epoch = wikiContextEpoch
        Task { @MainActor in
            await cos.refresh(verifyAcl: false)
            guard epoch == wikiContextEpoch, selectedWorkspaceBoundary == boundary else { return }
            guard let agentNpub = cos.assignedAgentNpub else {
                notice = "No Chief of Staff is assigned in this workspace."
                return
            }
            let viewerNpub = connection.signerNpub
            if viewerNpub == agentNpub {
                notice = "You are the assigned Chief of Staff for this workspace."
                return
            }
            let nav = navigation.value
            let scopes = nav.groups.map(\.scope)
            let channels = nav.groups.flatMap(\.channels)
            if let existing = ChiefOfStaffOntologyLogic.findViewerDirectMessage(
                scopes: scopes,
                channels: channels,
                viewerNpub: viewerNpub,
                agentNpub: agentNpub
            ) {
                openInChat(channelId: existing.id)
                chatInboxRoute = nil
                chatPath = [.channel(workspaceId: workspace.id, channelId: existing.id)]
                return
            }
            guard let dmScope = ChiefOfStaffOntologyLogic.directMessageScope(scopes: scopes) else {
                notice = "Direct messages are not available in this workspace yet."
                return
            }
            do {
                let channel = try await manager.createDirectMessage(
                    connection,
                    workspace,
                    scopeId: dmScope.id,
                    participantNpub: agentNpub
                )
                guard epoch == wikiContextEpoch, selectedWorkspaceBoundary == boundary else { return }
                openInChat(channelId: channel.id)
                chatInboxRoute = nil
                chatPath = [.channel(workspaceId: workspace.id, channelId: channel.id)]
            } catch {
                guard epoch == wikiContextEpoch, selectedWorkspaceBoundary == boundary else { return }
                notice = "Could not open Chief of Staff DM: \(error.localizedDescription)"
            }
        }
    }
}
