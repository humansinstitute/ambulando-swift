import AmbulandoCore
import Foundation
import Observation
#if os(macOS)
import AppKit
#endif

/// A failed FIPS attempt kept for the shareable report until a later FIPS attempt succeeds.
struct AddWorkspaceFipsFailure: Equatable {
    let server: String
    let problem: AddWorkspaceProblem
    let report: String
}

/// One Add workspace attempt: paste or scan a code, confirm once, connect, choose a workspace, set up if needed, open.
/// Every network step keeps the existing identity, boundary and installation checks; this type only sequences them
/// and chooses what to show. It owns no persistence beyond the resume draft.
@MainActor @Observable
final class AddWorkspaceFlow {
    enum Source: Equatable {
        case instance(InstanceConnection, String)
        case workspace(WorkspaceConnection, String)
        case address(String)
    }
    enum Phase: Equatable {
        case entry, confirm, connecting, choose, review, ownerMustSetUp, opening(String), problem
    }
    enum StepState: Equatable { case pending, running, done }
    struct Step: Identifiable, Equatable { let id: String; var title: String; var state: StepState }

    private let model: AppModel
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private(set) var flow: CoreConnectionFlow?
    @ObservationIgnored private var legacyOrigin: String?
    @ObservationIgnored private var classifying: Task<Void, Never>?
    /// Set only by an explicit "Continue setting up" tap; a saved draft never chooses a workspace by itself.
    @ObservationIgnored private var resumingWorkspaceId: String?

    var input = "" { didSet { if input != oldValue { inputChanged() } } }
    private(set) var source: Source?
    private(set) var mode = "https"
    private(set) var phase: Phase = .entry
    private(set) var steps: [Step] = []
    private(set) var workspaces: [CoreWorkspace] = []
    private(set) var chips: [String: AddWorkspaceChip] = [:]
    private(set) var selected: CoreWorkspace?
    private(set) var status: CoreInstallationStatus?
    private(set) var review: CoreInstallationState?
    private(set) var problem: AddWorkspaceProblem?
    private(set) var problemStage: AddWorkspaceStage = .code
    private(set) var entryError: String?
    private(set) var resumeDraft: AddWorkspaceDraft?
    private(set) var serverIdentity: String?
    private(set) var creating = false
    private(set) var creatingName = ""
    private(set) var legacyChecked = false
    var newName = ""
    var showCreate = false
    @ObservationIgnored var onOpened: (() -> Void)?

    #if DEBUG
    /// The active Add workspace flow, for the in-process Mac check only.
    @MainActor static weak var current: AddWorkspaceFlow?
    #endif
    init(model: AppModel) { self.model = model }

    // MARK: Derived

    var account: String? { model.identity.npub }
    var accountShort: String? { account.map(AddWorkspaceCopy.shortId) }
    var routes: [String] {
        switch source {
        case .instance(let code, _): AddWorkspaceRoutes.supported(code.modes)
        case .workspace(let code, _): AddWorkspaceRoutes.supported(code.modes)
        default: []
        }
    }
    var origin: TowerOrigin? {
        switch source {
        case .instance(let code, _): try? code.origin(mode: mode)
        case .workspace(let code, _): try? code.origin(mode: mode)
        case .address(let text): try? TowerOrigin(text)
        case nil: nil
        }
    }
    var serverName: String { origin.map { AddWorkspaceCopy.serverName(origin: $0.description) } ?? "your NStack" }
    var routeLabel: String { AddWorkspaceRoutes.label(origin?.isFips == true ? "fips" : mode) }
    var onFips: Bool { origin?.isFips == true }
    var canUseHTTPSInstead: Bool { onFips && routes.contains("https") }
    var workspaceCode: WorkspaceConnection? { if case .workspace(let code, _) = source { code } else { nil } }
    var legacyEntries: [EnabledWorkspaceEntry] {
        guard let legacyOrigin else { return [] }
        return model.workspaceEntries.filter { $0.connection.origin == legacyOrigin }
    }
    var isOwner: Bool { selected.map { $0.ownerNpub == account } ?? false }
    var installedBuild: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    // MARK: Entry

    func start() {
        #if DEBUG
        Self.current = self
        #endif
        Task { await loadDraft() }
        if model.discoveredTowers.isEmpty { Task { await model.discoverTowers() } }
    }

    private func inputChanged() {
        epoch += 1
        entryError = nil; problem = nil; source = nil; resumingWorkspaceId = nil; reset()
        phase = .entry
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("nstack:") else { return }
        classify(text)
    }

    /// Codes are parsed as soon as they are pasted, scanned or imported; no separate check step.
    func submit(_ value: String) {
        #if DEBUG
        Self.current = self
        #endif
        input = value
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasPrefix("nstack:"), !text.isEmpty { continueTapped() }
    }

    private func classify(_ text: String) {
        let mine = epoch
        classifying = Task {
            do {
                if text.hasPrefix(InstanceConnection.prefix) {
                    let code = try await Task.detached { try InstanceConnection.parse(text) }.value
                    guard epoch == mine else { return }
                    try accept(.instance(code, text), preferred: code.policy.preferred, modes: code.modes)
                } else if text.hasPrefix(WorkspaceConnection.prefix) {
                    let code = try await Task.detached { try WorkspaceConnection.parse(text) }.value
                    guard epoch == mine else { return }
                    try accept(.workspace(code, text), preferred: code.policy.preferred, modes: code.modes)
                } else { throw TowerError.descriptor("this is not an Ambulando connection code") }
            } catch {
                guard epoch == mine else { return }
                entryError = (error as? TowerError).map { _ in "That isn't a valid connection code. Copy it again from your NStack." } ?? "That connection code isn't valid or has expired. Copy a new one from your NStack."
            }
        }
    }

    private func accept(_ value: Source, preferred: String, modes: [String]) throws {
        let usable = AddWorkspaceRoutes.supported(modes)
        guard !usable.isEmpty else { throw AddWorkspaceError.noSupportedRoute }
        mode = usable.contains(preferred) ? preferred : usable[0]
        source = value
        phase = .confirm
    }

    func changeRoute(_ value: String) {
        guard routes.contains(value), value != mode else { return }
        epoch += 1; mode = value; reset(); phase = .confirm
    }

    func pasteFromClipboard() {
        #if os(macOS)
        if let value = NSPasteboard.general.string(forType: .string) { submit(value) }
        #endif
    }

    func chooseFound(_ address: String) { input = address; continueTapped() }

    // MARK: Connect

    func continueTapped() {
        epoch += 1
        let mine = epoch
        let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if source == nil {
            guard !typed.isEmpty, !typed.hasPrefix("nstack:") else { return }
            guard let canonical = try? TowerOrigin(typed) else {
                entryError = "Enter an HTTPS address like https://your-nstack.example, or paste a connection code."; return
            }
            source = .address(canonical.description)
        }
        Task { await connect(epoch: mine) }
    }

    private func connect(epoch mine: Int) async {
        guard let source, let account, model.isUnlocked else { return fail(IdentityError.locked, .reach); }
        problem = nil; entryError = nil; reset()
        phase = .connecting
        let name = serverName
        switch source {
        case .instance(_, let envelope):
            steps = [Step(id: "code", title: "Connection code is valid", state: .done),
                     Step(id: "reach", title: "Reaching \(name) over \(routeLabel)", state: .running),
                     Step(id: "identity", title: "Confirming server identity", state: .pending),
                     Step(id: "list", title: "Finding your workspaces", state: .pending)]
            do {
                let next = try await model.instanceCoreConnection(envelope, mode: mode)
                guard alive(mine, account) else { return }
                mark("reach", .done); mark("identity", .done)
                serverIdentity = await next.backend.boundary.serviceNpub
                try await listWorkspaces(next, epoch: mine, account: account)
            } catch { if alive(mine, account) { fail(error, steps.first { $0.state == .running }?.id == "list" ? .list : .reach) } }
        case .workspace(_, let envelope):
            steps = [Step(id: "code", title: "Connection code is valid", state: .done),
                     Step(id: "reach", title: "Reaching \(name) over \(routeLabel)", state: .running),
                     Step(id: "identity", title: "Confirming server identity and access", state: .pending),
                     Step(id: "open", title: "Opening the workspace", state: .pending)]
            do {
                try await model.connectWorkspaceQr(envelope, mode: mode)
                guard alive(mine, account) else { return }
                mark("reach", .done); mark("identity", .done); mark("open", .done)
                clearFipsFailure()
                finish()
            } catch { if alive(mine, account) { fail(error, .identity) } }
        case .address(let text):
            steps = [Step(id: "code", title: "Address is valid", state: .done),
                     Step(id: "reach", title: "Reaching \(name) over \(routeLabel)", state: .running),
                     Step(id: "identity", title: "Reading server identity", state: .pending),
                     Step(id: "list", title: "Finding your workspaces", state: .pending)]
            do {
                let descriptor = try await model.checkDescriptor(text)
                guard alive(mine, account) else { return }
                mark("reach", .done); mark("identity", .done)
                serverIdentity = descriptor.stack?.tower_npub
                switch AddWorkspacePath.choose(capabilities: descriptor.tower?.capabilities ?? []) {
                case .core:
                    guard descriptor.tower?.capabilities?.contains("workspaces.core.v1") == true else { throw AddWorkspaceError.unsupportedServer }
                    let next = try await model.freshCoreConnection(origin: text)
                    guard alive(mine, account) else { return }
                    try await listWorkspaces(next, epoch: mine, account: account)
                case .legacy:
                    try await listLegacy(text, epoch: mine, account: account)
                }
            } catch { if alive(mine, account) { fail(error, steps.first { $0.state == .running }?.id == "list" ? .list : .reach) } }
        }
    }

    private func listWorkspaces(_ next: CoreConnectionFlow, epoch mine: Int, account: String) async throws {
        mark("list", .running)
        let all = try await next.workspaces()
        guard alive(mine, account) else { return }
        flow = next; workspaces = all
        mark("list", .done)
        clearFipsFailure()
        phase = .choose
        if let resuming = resumingWorkspaceId, let match = all.first(where: { $0.id == resuming }) {
            resumingWorkspaceId = nil; resumeDraft = nil
            await choose(match)
        } else { await loadChips(next, epoch: mine) }
    }

    private func loadChips(_ next: CoreConnectionFlow, epoch mine: Int) async {
        let schema = await next.schema
        let me = account
        var results: [String: AddWorkspaceChip] = [:]
        await withTaskGroup(of: (String, AddWorkspaceChip?).self) { group in
            var iterator = workspaces.makeIterator()
            func add() { if let w = iterator.next() { group.addTask {
                guard let status = try? await next.installationStatus(w.id) else { return (w.id, nil) }
                return (w.id, AddWorkspaceChip.chip(status: status, schema: schema, isOwner: w.ownerNpub == me))
            } } }
            for _ in 0..<4 { add() }
            while let (id, chip) = await group.next() { if let chip { results[id] = chip }; add() }
        }
        if epoch == mine { chips = results }
    }

    private func listLegacy(_ text: String, epoch mine: Int, account: String) async throws {
        mark("list", .running)
        await model.connectDiscoveredTower(text)
        guard alive(mine, account) else { return }
        if model.pendingTowerWorkspaceChoice == nil { throw LegacyConnectFailure(message: model.notice ?? "The connection was refused.") }
        legacyOrigin = model.pendingTowerWorkspaceChoice
        let deadline = ContinuousClock.now + .seconds(4)
        while legacyEntries.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(150)) }
        guard alive(mine, account) else { return }
        legacyChecked = true
        mark("list", .done)
        clearFipsFailure()
        phase = .choose
    }

    func checkAgain() {
        let mine = epoch
        Task {
            if let flow {
                do {
                    let all = try await flow.workspaces()
                    guard epoch == mine else { return }
                    workspaces = all; await loadChips(flow, epoch: mine)
                } catch { if epoch == mine { fail(error, .list) } }
            } else if legacyOrigin != nil {
                await model.refreshPendingTowerWorkspaces()
            }
        }
    }

    // MARK: Choose, set up, open

    func openLegacy(_ entry: EnabledWorkspaceEntry) {
        guard let account, model.isUnlocked, entry.boundary.signerNpub == account else { fail(IdentityError.locked, .open, workspace: entry.workspace.label); return }
        phase = .opening(entry.workspace.label)
        model.choosePendingWorkspace(entry)
        let mine = epoch
        Task {
            // Success is this exact boundary (backend, signer, app and workspace) being selected, not a matching workspace id.
            let deadline = ContinuousClock.now + .seconds(15)
            while model.selectedWorkspaceBoundary != entry.boundary, epoch == mine, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if model.selectedWorkspaceBoundary == entry.boundary, model.isUnlocked, model.identity.npub == account {
                if epoch == mine { finish() }
            } else if epoch == mine {
                selected = nil; fail(FreshCoreError("workspace_open_incomplete"), .open, workspace: entry.workspace.label)
            }
        }
    }

    func choose(_ workspace: CoreWorkspace) async {
        guard let flow, let account else { return }
        let mine = epoch
        selected = workspace; problem = nil; review = nil; status = nil
        phase = .opening(workspace.name)
        do {
            let next = try await flow.select(workspace.id)
            guard epoch == mine, selected?.id == workspace.id else { return }
            status = next
            let chip = AddWorkspaceChip.chip(status: next, schema: await flow.schema, isOwner: workspace.ownerNpub == account)
            switch chip {
            case .ready: try await openSelected(epoch: mine)
            case .needsNewerApp:
                let newer = next.isNewer(than: await flow.schema)
                fail(FreshCoreError(newer ? "application_update_required" : "application_upgrade_unavailable"), .select, workspace: workspace.name)
            case .ownerMustSetUp, .ownerMustUpdate: phase = .ownerMustSetUp
            case .needsSetup, .updateNeeded: try await prepareReview(epoch: mine)
            }
        } catch { if epoch == mine { fail(error, .select, workspace: workspace.name) } }
    }

    /// Reading the review is a read-only preview on the server; it stores local review state only.
    private func prepareReview(epoch mine: Int) async throws {
        guard let flow, let selected else { return }
        var state = try await flow.restoreReview()
        if state?.phase == .submitted || state?.phase == .installed {
            status = try await flow.reconcile()
            state = try await flow.restoreReview()
            if let status, status.isCurrent(for: await flow.schema) { try await openSelected(epoch: mine); return }
        }
        if state?.phase == .held { try await flow.cancelReview(); state = nil }
        if state == nil { do { _ = try await flow.review() } catch { throw ReviewFailure(underlying: error) }; state = try await flow.restoreReview() }
        guard epoch == mine, self.selected?.id == selected.id else { return }
        review = state
        phase = .review
        await saveDraft(selected)
    }

    private struct ReviewFailure: Error { let underlying: Error }
    private struct LegacyConnectFailure: Error { let message: String }

    func setUpAndOpen() {
        guard let flow, let review, let selected else { return }
        let mine = epoch
        let name = selected.name
        phase = .opening(name)
        Task {
            do {
                if review.phase == .submitted {
                    status = try await flow.reconcile()
                    let schema = await flow.schema
                    if !(status?.isCurrent(for: schema) ?? false) { try await flow.retry(reviewedApprovalSha256: review.review.approvalSha256) }
                } else { try await flow.approve(reviewedApprovalSha256: review.review.approvalSha256) }
                self.review = try await flow.restoreReview(); status = try await flow.reconcile()
                guard epoch == mine else { return }
                try await openSelected(epoch: mine)
            } catch {
                self.review = try? await flow.restoreReview()
                if epoch == mine { fail(error, .approve, workspace: name) }
            }
        }
    }

    private func openSelected(epoch mine: Int) async throws {
        guard let flow, let selected else { return }
        phase = .opening(selected.name)
        do { try await model.openApprovedFreshWorkspace(flow: flow, workspace: selected) }
        catch { throw OpenFailure(underlying: error) }
        // Leaving the setup screen cancels this flow's epoch; the workspace is open either way, so tidy up regardless.
        clearFipsFailure()
        await clearDraft()
        if epoch == mine { finish() }
    }
    private struct OpenFailure: Error { let underlying: Error }

    func notNow() {
        Task {
            if let flow, review != nil { try? await flow.cancelReview() }
            await clearDraft()
            review = nil; selected = nil; phase = .choose
        }
    }

    func backToList() { selected = nil; review = nil; problem = nil; phase = flow != nil || legacyOrigin != nil ? .choose : .entry }

    /// Reconcile first, then an exact retry; replaces the separate status and retry buttons.
    func tryAgain() {
        switch problemStage {
        case .create: problem = nil; phase = .choose
        case .approve, .open:
            if let selected, flow != nil { problem = nil; Task { await choose(selected) } } else { restart() }
        case .select, .review:
            if let selected, flow != nil { problem = nil; Task { await choose(selected) } } else { restart() }
        case .list where flow != nil: problem = nil; phase = .choose; checkAgain()
        default: restart()
        }
    }

    func restart() { epoch += 1; problem = nil; if source == nil { phase = .entry } else { continueTapped() } }

    func useHTTPSInstead() { guard canUseHTTPSInstead else { return }; changeRoute("https"); continueTapped() }

    private(set) var encryptedNotice: String?
    private(set) var createdEncryptedId: String?
    var canCreateEncrypted: Bool { (legacyOrigin != nil || flow != nil) && origin != nil && model.isUnlocked }

    func createEncrypted(code: String? = nil) {
        guard canCreateEncrypted, !creating, createdEncryptedId == nil, let origin, let account else { return }
        var invite: PrivateWorkspaceInvite?
        if let code {
            guard let parsed = PrivateWorkspaceInvite.parse(code), parsed.origin == origin.description else {
                encryptedNotice = "Check the private invitation and selected server."
                return
            }
            invite = parsed
        }
        let mine = epoch
        creating = true
        creatingName = "Encrypted workspace"
        encryptedNotice = nil
        Task {
            defer { creating = false }
            if legacyOrigin == nil {
                await model.connectDiscoveredTower(origin.description)
                guard alive(mine, account) else { return }
            }
            guard model.pendingTowerWorkspaceChoice == origin.description else {
                encryptedNotice = model.notice ?? "Reconnect to this NStack before creating a workspace."
                return
            }
            do {
                let id = try await model.createEncryptedWorkspace(origin: origin, account: account, invitation: invite)
                guard alive(mine, account) else { return }
                createdEncryptedId = id
                legacyOrigin = origin.description
                let deadline = ContinuousClock.now + .seconds(12)
                while alive(mine, account), ContinuousClock.now < deadline {
                    if let entry = legacyEntries.first(where: { $0.workspace.id == id && $0.boundary.signerNpub == account }) {
                        openLegacy(entry)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(150))
                }
                if alive(mine, account) { encryptedNotice = "Waiting for the workspace to appear in the list." }
            } catch {
                if alive(mine, account) { encryptedNotice = "Could not confirm the workspace. Check the workspace list before retrying. " + error.localizedDescription }
            }
        }
    }

    func create() {
        guard let flow else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let mine = epoch
        creating = true; creatingName = name
        Task {
            defer { creating = false }
            do {
                let pending = try await flow.pendingCreate()
                _ = pending == nil ? try await flow.create(name: name) : try await flow.retryCreate()
                let all = try await flow.workspaces()
                guard epoch == mine else { return }
                workspaces = all; newName = ""; showCreate = false
                await loadChips(flow, epoch: mine)
            } catch { if epoch == mine { fail(error, .create) } }
        }
    }

    // MARK: Problems and diagnostics

    private func fail(_ error: Error, _ stage: AddWorkspaceStage, workspace: String? = nil) {
        var stage = stage
        var underlying = error
        if let wrapped = error as? OpenFailure { underlying = wrapped.underlying; stage = .open }
        else if let wrapped = error as? ReviewFailure { underlying = wrapped.underlying; stage = .review }
        let named = workspace ?? selected?.name
        if let legacy = error as? LegacyConnectFailure {
            let value = AddWorkspaceProblem(kind: .other, title: "Couldn't connect to \(serverName)", detail: "Nothing was lost. Check the address and try again.", technical: legacy.message)
            model.notice = nil; problem = value; problemStage = stage; phase = .problem; return
        }
        var value = AddWorkspaceErrors.problem(for: underlying, stage: stage, server: serverName, workspace: named, account: accountShort)
        if stage == .open, value.kind == .other, let named {
            value = AddWorkspaceProblem(kind: .other, title: "\(named) is set up but couldn't open yet", detail: "Nothing was lost. Try opening it again.", technical: value.technical + (model.notice.map { "\n" + $0 } ?? ""))
        }
        if model.notice != nil, stage == .reach || stage == .list || stage == .identity { model.notice = nil }
        problem = value; problemStage = stage
        for index in steps.indices where steps[index].state == .running { steps[index].state = .pending }
        #if os(macOS)
        if let origin, origin.isFips {
            let report = MacFipsReport.make(origin: origin, approved: model.fipsTransport.isApproved(origin), stage: Self.stageName(stage), error: underlying, build: installedBuild)
            model.addWorkspaceFipsFailure = AddWorkspaceFipsFailure(server: serverName, problem: value, report: report)
        }
        #endif
        phase = .problem
    }

    private static func stageName(_ stage: AddWorkspaceStage) -> String {
        switch stage {
        case .code: "reading the connection code"
        case .reach: "reaching the NStack"
        case .identity: "confirming server identity"
        case .list: "finding workspaces"
        case .select: "choosing a workspace"
        case .review: "reviewing setup"
        case .approve: "setting up Ambulando"
        case .open: "opening the workspace"
        case .create: "creating a workspace"
        }
    }

    private func clearFipsFailure() { if onFips { model.addWorkspaceFipsFailure = nil } }

    func copyFipsReport() { if let report = model.addWorkspaceFipsFailure?.report { Pasteboard.copy(report) } }
    func copyAccount() { if let account { Pasteboard.copy(account) } }
    func copyOwnerRequest() {
        guard let selected, let account else { return }
        Pasteboard.copy("Please set up or update Ambulando in the workspace \"\(selected.name)\" on \(serverName). My account: \(account)")
    }
    func copyDetails() { if let problem { Pasteboard.copy("\(problem.title)\n\(problem.technical)\nServer: \(serverName)\nInstalled build: \(installedBuild)") } }

    // MARK: Resume

    private func saveDraft(_ workspace: CoreWorkspace) async {
        guard let account, let catalog = model.catalogStore else { return }
        let code: String
        switch source { case .instance(_, let text), .workspace(_, let text): code = text; case .address(let text): code = text; case nil: return }
        let draft = AddWorkspaceDraft(account: account, code: code, mode: mode, workspaceId: workspace.id, workspaceName: workspace.name)
        if let text = try? draft.encoded() { try? await catalog.writer.setState(AddWorkspaceDraft.key(account: account), text) }
    }
    private func clearDraft() async {
        guard let account, let catalog = model.catalogStore else { return }
        try? await catalog.writer.setState(AddWorkspaceDraft.key(account: account), nil)
        resumeDraft = nil
    }
    private func loadDraft() async {
        guard let account, let catalog = model.catalogStore,
              let text = try? await catalog.reader.state(AddWorkspaceDraft.key(account: account)) else { return }
        resumeDraft = AddWorkspaceDraft.decode(text, account: account)
    }
    /// Re-verifies the server and identity from scratch, then reopens the interrupted workspace's setup.
    func resume() {
        guard let draft = resumeDraft else { return }
        input = draft.code
        resumeDraft = draft
        resumingWorkspaceId = draft.workspaceId
        Task {
            // The code is parsed again, never trusted from storage; the saved route is only a preference.
            await classifying?.value
            if draft.code.hasPrefix("nstack:") {
                guard source != nil else { return }
                if let saved = draft.mode, routes.contains(saved) { mode = saved }
            }
            continueTapped()
        }
    }
    func dismissResume() { Task { await clearDraft() } }

    // MARK: Plumbing

    private func alive(_ mine: Int, _ account: String) -> Bool { epoch == mine && model.isUnlocked && model.identity.npub == account }
    private func mark(_ id: String, _ state: StepState) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].state = state
        if state == .done, let next = steps.firstIndex(where: { $0.state == .pending }), index + 1 == next { steps[next].state = .running }
    }
    private func reset() {
        flow = nil; legacyOrigin = nil; legacyChecked = false; workspaces = []; chips = [:]; selected = nil; status = nil; review = nil
        steps = []; serverIdentity = nil; showCreate = false
        encryptedNotice = nil; createdEncryptedId = nil
    }
    func cancel() {
        epoch += 1
        model.cancelFreshCoreConnection()
        model.cancelPendingTowerSelection()
        reset(); problem = nil; entryError = nil
        phase = source == nil ? .entry : .confirm
    }
    /// Leaving the screen stops this flow's own work. Shared connection state is cancelled only when this flow is using
    /// it, so an idle copy of the screen disappearing can't interrupt another copy mid-connection. A retained copy then
    /// reopens at the start; an interrupted setup comes back only through its saved draft, which re-verifies everything.
    func leave() {
        let idle = flow == nil && legacyOrigin == nil && [Phase.entry, .confirm, .problem].contains(phase)
        if idle { epoch += 1 } else { cancel() }
        input = ""; source = nil; resumingWorkspaceId = nil; problem = nil; entryError = nil; phase = .entry
    }
    func finish() {
        let done = onOpened
        epoch += 1
        reset(); source = nil; input = ""; phase = .entry
        done?()
    }
}

/// A private, manually transferred code. Never pass the serialized code to a server.
struct PrivateWorkspaceInvite: Codable {
    let origin, app, workspace, id: String
    let secret: Data

    func code() throws -> String { "amb1." + (try JSONEncoder().encode(self)).base64EncodedString() }

    static func parse(_ input: String) -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("amb1."), text.count < 4096, let data = Data(base64Encoded: String(text.dropFirst(5))),
              let value = try? JSONDecoder().decode(Self.self, from: data), value.secret.count == 32,
              NostrKeys.isValidNpub(value.app), UUID(uuidString: value.workspace) != nil,
              UUID(uuidString: value.id) != nil else { return nil }
        return value
    }
}
