import AmbulandoCore
import AmbulandoLocalAgent
import AppKit
import Foundation
import SwiftUI

/// Storage 7 agent definitions, applied by the workspace owner's session on this Mac (decision D3).
///
/// For every enabled standard workspace on the current account that the signer owns and that has storage 7 installed:
/// the Agent Host signs this machine's usable model IDs onto its own device record, the owner's machine offer follows
/// that list, and `AgentMachineReconciler` applies admitted editions through the existing local-agent operations.
/// Creation and promotion wait for an explicit local decision here. Nothing is installed, substituted or widened.
@MainActor @Observable
final class MacAgentDefinitions {
    struct Pending: Identifiable, Equatable {
        let edition: AgentEdition
        let workspace: String
        let scope: String
        let current: AgentPortableSettings?
        var id: String { scope + "|" + edition.id }
    }

    private(set) var pending = [Pending]()
    /// Last outcome per workspace, for diagnostics and the Agents list.
    private(set) var notes = [String: String]()
    /// Whether this Mac is offered for delegated drafting, per workspace where it has an offer row (owner sessions only).
    private(set) var offers = [String: Bool]()
    /// Local answers and acted consents survive restarts (owner decisions on this Mac only).
    let ledger: any AgentOwnerLedger
    /// Coalesces overlapping live reads between this owner session and `MacRemoteAgentEditor`.
    let reads: AgentWorkspaceReadCoordinator
    /// Gates unsupported workspaces and pre-storage-7 dependent work while preserving bootstrap model reports.
    let gate: AgentOwnerWorkspaceGate
    private let wakeup = AgentCycleWakeup()
    private var forcedWorkspaces: Set<String> = []
    private var forceAll = false
    private var generation = UUID()

    init(
        ledger: any AgentOwnerLedger = AgentDefaultsLedger(.standard),
        reads: AgentWorkspaceReadCoordinator = AgentWorkspaceReadCoordinator(),
        gate: AgentOwnerWorkspaceGate = AgentOwnerWorkspaceGate()
    ) {
        self.ledger = ledger
        self.reads = reads
        self.gate = gate
    }

    func requestRefresh(workspaceId: String? = nil) {
        if let workspaceId {
            forcedWorkspaces.insert(workspaceId)
            Task { [gate] in await gate.resetWorkspace(workspaceId: workspaceId) }
        } else {
            forceAll = true
            Task { [gate] in await gate.resetAll() }
        }
        Task { [wakeup] in await wakeup.wake() }
    }

    func decide(_ item: Pending, approve: Bool) {
        ledger.setDecision(AgentLedgerApproval.key(scope: item.scope, editionId: item.edition.id), approve: approve)
        pending.removeAll { $0.id == item.id }
        requestRefresh()
    }

    /// Loads the Local Agent Host control descriptor off the main actor so disk I/O and `kill(pid, 0)` never run on UI.
    nonisolated static func loadDescriptorOffMain() async -> HostControlEndpointDescriptor? {
        await Task.detached(priority: .utility) { MacLocalAgentBridge.loadDescriptor() }.value
    }

    func run(_ model: AppModel) async {
        let token = UUID()
        generation = token
        pending = []
        notes = [:]
        offers = [:]
        forcedWorkspaces = []
        forceAll = false
        await reads.invalidateAll()
        await gate.resetAll()
        #if AMBULANDO_TEST
        return
        #else
        guard model.fixture == nil, let account = model.agentAccount else { return }
        while !Task.isCancelled && generation == token && model.agentAccount == account {
            let cycleForceAll = forceAll
            let cycleForced = forcedWorkspaces
            forceAll = false
            forcedWorkspaces = []
            let entries = model.enabledWorkspaceEntries
            let hasCandidates = entries.contains {
                $0.enabled && $0.connection.id == model.connection?.id
                    && $0.workspace.ownerNpub == $0.boundary.signerNpub
                    && $0.boundary.signerNpub == model.connection?.signerNpub
                    && $0.runtime?.typedInbox != nil
                    && $0.connection.towerNpub != nil
            }
            if hasCandidates {
                let descriptor = await Self.loadDescriptorOffMain()
                let fingerprint = descriptor == nil ? nil : await AgentRoutineSetup.fingerprint()
                if let descriptor, let fingerprint {
                    let catalogue = AgentOwnerCycleCatalogue {
                        (try? await ManagedRelayPayerClient.activeModels(origin: ManagedRelayPayerClient.origin)) ?? []
                    }
                    for entry in entries {
                        guard !Task.isCancelled, generation == token, model.agentAccount == account else { return }
                        let forced = cycleForceAll || cycleForced.contains(entry.workspace.id)
                        await pass(model, entry, token: token, descriptor: descriptor, fingerprint: fingerprint,
                                   catalogue: catalogue, force: forced)
                    }
                }
            }
            guard !Task.isCancelled, generation == token, model.agentAccount == account else { return }
            await wakeup.wait(for: .seconds(120))
        }
        #endif
    }

    /// One owner-session pass for one workspace. Reconciling editions and applying trigger consents are independent: a
    /// failing model report, edition read or Agent Host call never holds back a consent check, and the reverse.
    /// Pre-storage-7 workspaces still report usable models (bootstrap), while gating storage-7-dependent work.
    private func pass(
        _ model: AppModel,
        _ entry: EnabledWorkspaceEntry,
        token: UUID,
        descriptor: HostControlEndpointDescriptor,
        fingerprint: String,
        catalogue: AgentOwnerCycleCatalogue,
        force: Bool
    ) async {
        let workspaceId = entry.workspace.id
        let found: Context
        do {
            guard let made = try await context(model, entry, token: token, descriptor: descriptor,
                                               fingerprint: fingerprint, catalogue: catalogue, force: force) else { return }
            found = made
        } catch {
            guard generation == token else { return }
            if Self.unavailable(error) {
                await gate.recordStorage7Unavailable(for: entry.boundary)
                offers[workspaceId] = nil
                notes[workspaceId] = nil
            } else {
                notes[workspaceId] = "Agent definitions unavailable. Retrying."
            }
            return
        }
        // Storage 7 gating happens ONLY after device check + bootstrap model reporting in `context(...)`.
        if await gate.shouldSkipStorage7Work(for: entry.boundary, force: force) {
            guard found.current() else { return }
            offers[workspaceId] = nil
            notes[workspaceId] = nil
            return
        }
        var problems = [String]()
        var storage7Unavailable = false
        if let reconciler = found.reconciler {
            if let machine = found.machine, locallyEnabled(found) {
                do { try await processApprovals(found, machine) }
                catch { problems.append("Remote approvals unavailable. Retrying.") }
            }
            do {
                if let report = found.modelReport {
                    try await reconciler.syncOffer(label: found.deviceName, offered: nil,
                                                   modelIds: report.ids, modelsReportedAt: report.reportedAt)
                }
                let steps = try await reconciler.reconcile()
                await gate.recordStorage7Supported(for: entry.boundary)
                let blocked = Set(steps.values.compactMap { if case let .blocked(r) = $0 { r } else { nil } })
                if !blocked.isEmpty { problems.append("Blocked: " + blocked.sorted().joined(separator: ", ")) }
                if found.current() { offers[workspaceId] = try await reconciler.currentOffer()?.offered }
            } catch {
                if Self.unavailable(error) {
                    storage7Unavailable = true
                    await gate.recordStorage7Unavailable(for: entry.boundary)
                    if found.current() { offers[workspaceId] = nil }
                } else {
                    problems.append("Agent definitions unavailable. Retrying.")
                }
            }
        } else if let reason = found.reportProblem {
            problems.append(reason)
        }
        guard found.current() else { return }
        if !storage7Unavailable {
            if found.target == nil {
                problems.append("Set up the Personal Inbox here to run routines started from other devices.")
            } else {
                let consentsUnavailable = await applyConsents(found, model)
                if consentsUnavailable {
                    await gate.recordStorage7Unavailable(for: entry.boundary)
                }
            }
        }
        guard found.current() else { return }
        notes[workspaceId] = problems.isEmpty ? nil : problems.joined(separator: " ")
    }

    static func unavailable(_ error: Error) -> Bool { (error as? FreshCoreError)?.code == "agents_profile_unavailable" }

    /// Owner action: records an agent this Mac already hosts as a definition homed in the selected workspace, with its
    /// current portable settings (rev 1 `adopt`). No new identity, no copy and no file sync.
    func adopt(_ localId: String, model: AppModel) async throws {
        let ctx = try await selectedContext(model)
        guard let reconciler = ctx.reconciler else { throw AgentApplyFailure("machine_not_reported") }
        _ = try await reconciler.adopt(localId: localId)
        requestRefresh(workspaceId: ctx.workspaceId)
    }

    private func locallyEnabled(_ context: Context) -> Bool {
        context.current() && UserDefaults.standard.string(forKey: "remoteHost." + context.scope) == context.bindingId
    }

    func allowRemote(_ enabled: Bool, scope: String, model: AppModel) async throws {
        if !enabled {
            UserDefaults.standard.removeObject(forKey: "remoteProject." + scope)
            UserDefaults.standard.removeObject(forKey: "remoteHost." + scope)
            return
        }
        let context = try await selectedContext(model)
        guard context.current(), context.scope == scope, model.selectedWorkspaceBoundary?.id == scope else {
            throw IdentityError.locked
        }
        UserDefaults.standard.set(context.bindingId, forKey: "remoteHost." + scope)
        requestRefresh(workspaceId: context.workspaceId)
    }

    private func processApprovals(_ context: Context, _ machine: MacAgentMachineHost) async throws {
        let store = try context.typed.remoteReviews(owner: context.ownerActor)
        let binding = context.bindingId
        var retry = false
        for review in try await store.read() where review.target == binding && [.approve, .claim].contains(review.action) {
            guard locallyEnabled(context) else { return }
            do {
                try await RemoteClaimJournal.shared.resume(review, scope: context.scope, binding: binding,
                    send: { item, action, reason, key in
                        if action == .claim {
                            try await self.checkHost(context, machine, item)
                        }
                        try await store.send(item, action, reason: reason, key: key)
                    }, current: {
                        try await store.read().first { $0.agent == review.agent }
                    }, provision: { item in
                        try await self.install(item, context, machine)
                    })
            } catch { retry = true }
        }
        if retry { throw AgentApplyFailure("remote_retry") }
    }

    private func checkHost(_ context: Context, _ machine: MacAgentMachineHost, _ item: RemoteReview) async throws {
        let devices = try await context.typed.routineDevices(.list)
        let rows = try await context.store.rows(strictHistory: true)
        let settings = item.hostSettings
        guard locallyEnabled(context), item.target == context.bindingId,
              devices.contains(where: { $0.id == item.target && $0.fingerprint == context.fingerprint && !$0.revoked }),
              !rows.conflictsWithLegacyAgent(id: item.agent, target: item.target, name: settings.name),
              rows.chiefActorId == item.proposer, rows.members.contains(item.proposer),
              AgentDefinitions.offeredBindings(rows.machines, ownerActorId: context.ownerActor).contains(item.target),
              item.action == .approve || AgentDefinitions.modelUsable(machine.models, harness: settings.harness, modelId: settings.modelId)
        else { throw AgentApplyFailure("host_policy") }
    }

    private func install(_ review: RemoteReview, _ context: Context, _ machine: MacAgentMachineHost) async throws -> String {
        try await checkHost(context, machine, review)
        let settings = review.hostSettings
        let permission = UserDefaults.standard.dictionary(forKey: "remoteProject." + context.scope)
        let consent = RemoteProjectConsent(binding: context.bindingId, entry: permission)
        let launch = RemoteLaunch(claim: review.id, instructions: review.instructions,
                                  workingFolder: review.workingFolder, paths: settings.folders.map(\.path),
                                  localProject: consent.matching(settings.folders.map(\.path)),
                                  modes: settings.folders.map { $0.mode == .readWrite ? .readWrite : .readOnly })
        guard locallyEnabled(context) else { throw AgentApplyFailure("host_policy") }
        // The unsandboxed helper resolves the user's home and checks directory descriptors.
        let summary: LocalAgentSummary
        do {
            summary = try await machine.client.provisionAgent(RemoteProvisionRequest(
                definitionId: review.agent, name: settings.name, home: machine.home, template: .current, launch: launch))
        } catch is LocalAgentError { throw AgentApplyFailure("host_policy") }
        let binding = AgentHostBinding(localId: summary.id, definitionId: review.agent,
                                       homeWorkspaceId: context.workspaceId, agentNpub: summary.agentNpub)
        try await checkHost(context, machine, review)
        try await machine.enrol(binding, workspaceId: context.workspaceId)
        let previous = try await machine.currentSettings(localId: summary.id)
        try await checkHost(context, machine, review)
        if !previous.sameEffect(settings) {
            try await machine.apply(settings, previous: previous, to: binding, workspaceId: context.workspaceId)
        }
        guard try await machine.currentSettings(localId: summary.id).sameEffect(settings) else {
            throw AgentApplyFailure("settings_mismatch")
        }
        return summary.agentNpub
    }

    /// Owner action (D1): offer or withdraw this Mac for delegated drafting in the selected workspace. The workspace Chief of Staff
    /// can then draft agents here; each new agent still waits for Approve on this Mac.
    func setOffered(_ offered: Bool, model: AppModel) async throws {
        let context = try await selectedContext(model)
        guard let reconciler = context.reconciler else { throw AgentApplyFailure("machine_not_reported") }
        if !offered {
            UserDefaults.standard.removeObject(forKey: "remoteProject." + context.scope)
            UserDefaults.standard.removeObject(forKey: "remoteHost." + context.scope)
        }
        try await reconciler.setOffered(offered)
        if context.current() { offers[context.workspaceId] = offered }
        requestRefresh(workspaceId: context.workspaceId)
    }

    /// Row 18 preview for the selected workspace: what this Mac runs for the agent now, without files or secrets, and
    /// whether it is already home here.
    func homePreview(_ localId: String, model: AppModel) async throws -> (settings: AgentPortableSettings, homeHere: Bool) {
        guard let reconciler = try await selectedContext(model).reconciler else { throw AgentApplyFailure("machine_not_reported") }
        let (settings, binding) = try await reconciler.machineSettings(localId: localId)
        return (settings, binding.homeWorkspaceId == model.selectedWorkspaceBoundary?.workspaceId)
    }

    /// Owner action (row 18): make the selected workspace this agent's home from the settings this Mac runs now, after the
    /// owner confirmed exactly `preview` here. That confirmation is the local approval of the promote, so the next pass
    /// switches the home and reports what it applied; a passive backup, if any, stays the base it continues from.
    func promoteHere(_ localId: String, preview: AgentPortableSettings, model: AppModel) async throws {
        let context = try await selectedContext(model)
        guard let reconciler = context.reconciler else { throw AgentApplyFailure("machine_not_reported") }
        let edition = try await reconciler.promoteFromMachine(localId: localId, preview: preview)
        ledger.setDecision(AgentLedgerApproval.key(scope: context.scope, editionId: edition.id), approve: true)
        requestRefresh(workspaceId: context.workspaceId)
    }

    private func selectedContext(_ model: AppModel) async throws -> Context {
        guard let boundary = model.selectedWorkspaceBoundary,
              let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == boundary }),
              let descriptor = await Self.loadDescriptorOffMain(),
              let fingerprint = await AgentRoutineSetup.fingerprint() else { throw IdentityError.locked }
        let catalogue = AgentOwnerCycleCatalogue {
            (try? await ManagedRelayPayerClient.activeModels(origin: ManagedRelayPayerClient.origin)) ?? []
        }
        guard let context = try await context(model, entry, token: generation, descriptor: descriptor,
                                              fingerprint: fingerprint, catalogue: catalogue, force: true) else {
            throw IdentityError.locked
        }
        return context
    }

    struct Context {
        let workspaceId: String
        let boundary: WorkspaceBoundary
        let scope: String
        let deviceName: String
        let modelReport: (ids: [String], reportedAt: String)?
        /// Nil when this pass has no current signed model report (the report is retried next pass).
        var machine: MacAgentMachineHost? = nil
        let reconciler: AgentMachineReconciler?
        let reportProblem: String?
        let current: @MainActor @Sendable () -> Bool
        let store: AgentWorkspaceTables
        let coalescedStore: CoalescedAgentDefinitionStore<AgentWorkspaceTables>
        /// Nil without a Personal Inbox here: consents are then left for the local enable.
        let target: PersonalInboxTarget?
        let typed: TypedInboxRuntime
        let ownerActor: String
        let bindingId: String
        let fingerprint: String
    }

    /// The owner-session context for one workspace on the current account. Nil where this session is not the owner, this
    /// Mac is not enrolled or revoked there, or the workspace's Routines check is backed off. Bootstrap model reporting
    /// runs before storage-7 checks; storage-7 approval itself no longer depends on any machine's models.
    private func context(
        _ model: AppModel,
        _ entry: EnabledWorkspaceEntry,
        token: UUID,
        descriptor: HostControlEndpointDescriptor,
        fingerprint: String,
        catalogue: AgentOwnerCycleCatalogue,
        force: Bool
    ) async throws -> Context? {
        let scope = entry.boundary
        guard let connection = model.connection,
              entry.connection.id == connection.id, let sync = model.sync, let manager = model.manager,
              entry.workspace.ownerNpub == scope.signerNpub, scope.signerNpub == connection.signerNpub,
              let runtime = entry.runtime, let typed = runtime.typedInbox, let service = entry.connection.towerNpub
        else { return nil }
        if await gate.shouldSkipRoutinesCheck(for: scope, force: force) { return nil }
        let account = model.agentAccount
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak model] in
            guard let self, let model else { return false }
            return self.generation == token && model.agentAccount == account && model.isUnlocked
                && entry.enabled && entry.runtime === runtime && model.enabledWorkspaceEntries.contains { $0 === entry }
        }
        let owner = scope.signerNpub
        let workspaceId = scope.workspaceId
        guard let ownerActor = try await runtime.store.reader.members(workspaceId: workspaceId)
            .first(where: { $0.npub == owner })?.actorId.lowercased() else { return nil }
        let rawStore = try typed.agentWorkspaceTables(ownerActorId: ownerActor)
        let coalescedStore = CoalescedAgentDefinitionStore(base: rawStore, boundary: scope,
                                                           ownerActorId: ownerActor, coordinator: reads,
                                                           forceReads: force)
        let devices: [WorkspaceRoutineDevice]
        do {
            devices = try await reads.devices(for: scope, force: force) {
                try await typed.routineDevices(.list)
            }
            await gate.recordRoutinesSuccess(for: scope)
        } catch {
            await gate.recordRoutinesFailure(for: scope, error: error)
            if AgentOwnerWorkspaceGate.isRoutinesUnsupported(error) {
                if current() {
                    offers[workspaceId] = nil
                    notes[workspaceId] = nil
                }
                return nil
            }
            throw error
        }
        guard let device = devices.first(where: { $0.fingerprint == fingerprint && !$0.revoked }) else {
            await gate.recordNotEnrolledOrRevoked(for: scope)
            if current() {
                offers[workspaceId] = nil
                pending.removeAll { $0.scope == scope.id }
                notes[workspaceId] = "Enrol this Mac in Routines to host agents here."
            }
            return nil
        }
        let target = runtime.personalInbox.map { PersonalInboxTarget(entry: entry, runtime: runtime, sender: $0) }
        func make(_ reconciler: AgentMachineReconciler?, report: (ids: [String], reportedAt: String)? = nil,
                  problem: String? = nil) -> Context {
            Context(workspaceId: workspaceId, boundary: scope, scope: scope.id, deviceName: device.name,
                    modelReport: report, reconciler: reconciler, reportProblem: problem, current: current,
                    store: rawStore, coalescedStore: coalescedStore, target: target, typed: typed,
                    ownerActor: ownerActor, bindingId: device.id, fingerprint: fingerprint)
        }
        // Only the managed relay's public tariff list (fetched once per cycle); the host decides what is usable here.
        let modelsCatalogue = await catalogue.models()
        let ids: [String], reportedAt: String
        if let reused = await gate.reusableModelReport(for: scope, device: device, catalogue: modelsCatalogue, force: force) {
            (ids, reportedAt) = (reused.modelIds, reused.reportedAt)
        } else {
            do {
                let report = try await AgentRoutineSetup.reportModels(WorkspaceModelReport(
                    origin: scope.origin, service: service, workspace: workspaceId, app: scope.appNpub, binding: device.id,
                    manifest: AgentsSchema.digest, catalogue: modelsCatalogue))
                guard let object = try JSONSerialization.jsonObject(with: report) as? [String: Any],
                      let reported = object["model_ids"] as? [String], let at = object["models_reported_at"] as? String
                else { return make(nil, problem: "This Mac’s model list couldn’t be confirmed. Retrying.") }
                (ids, reportedAt) = (reported, at)
                await gate.recordModelReport(for: scope, bindingId: device.id, catalogue: modelsCatalogue,
                                             modelIds: reported, reportedAt: at)
            } catch {
                return make(nil, problem: "This Mac’s model list couldn’t be reported. Retrying.")
            }
        }
        guard current() else { return nil }
        let machine = MacAgentMachineHost(
            client: LocalAgentHostClient(descriptor: descriptor),
            home: try AgentHomeWorkspace(origin: scope.origin, workspaceId: workspaceId, appNpub: scope.appNpub),
            ownerNpub: owner, models: ids,
            membership: { npub in
                guard await current() else { throw IdentityError.locked }
                let target = try await sync.addLocalAgentMember(connection, entry.workspace, agentNpub: npub)
                guard target.ownerNpub == owner, target.humanNpub == owner else { throw IdentityError.locked }
                try await manager.confirmAgentGroups(connection, entry.workspace, npub: npub, encrypted: target.encrypted)
                return target.encrypted
            },
            members: { try await rawStore.memberNpubs() },
            sign: { template in
                guard await current() else { throw IdentityError.locked }
                try await sync.identity.requireSigner(npub: owner)
                return try await sync.identity.sign(template)
            })
        let label = entry.workspace.label
        let approval = AgentLedgerApproval(ledger: ledger, scope: scope.id) { [weak self] edition, settings in
            await self?.ask(edition, settings, workspace: label, scope: scope.id)
        }
        let reconciler = AgentMachineReconciler(workspaceId: workspaceId, ownerActorId: ownerActor, machineBindingId: device.id,
                                                store: coalescedStore, host: machine, approval: approval)
        var result = make(reconciler, report: (ids, reportedAt))
        result.machine = machine
        return result
    }

    /// Phase 3 (machine rule 5): a verified consent, by the owner or a live delegate who did not write the edition, enables
    /// the approved schedule of the **current** assignment on this Mac instead of the local enable. Each assignment is read
    /// through the existing execution checks; nothing is assigned, re-signed or relayed. Acts once per assignment
    /// (`AgentOwnerConsents`), and a failure on one version never stops the others.
    /// Returns `true` if storage 7 reported `agents_profile_unavailable`.
    @discardableResult
    private func applyConsents(_ context: Context, _ model: AppModel) async -> Bool {
        guard let target = context.target else { return false }
        let scope = target.boundary
        guard let service = target.entry.connection.towerNpub else { return false }
        let consents: [RoutineTriggerConsent]
        do {
            consents = try await context.store.consents().filter { $0.pins.bindingId == context.bindingId }
        } catch {
            return Self.unavailable(error)
        }
        guard !consents.isEmpty else { return false }
        let delegation: (grants: [AgentGrant], members: Set<String>)
        if let rows = try? await context.coalescedStore.rows() {
            delegation = (rows.grants, rows.members)
        } else if let live = try? await context.store.delegation() {
            delegation = live
        } else {
            return false
        }
        guard let library = try? await context.typed.routineLibrary(validate: MacRoutineExecution.validator) else { return false }
        var candidates = [AgentConsentCandidate]()
        for version in Set(consents.map(\.pins.versionId)).sorted() {
            guard context.current(), let proposal = library.proposals[version], proposal.isCurrent,
                  proposal.payload["triggers"]?.values?.contains(where: { $0["kind"]?.text == "schedule" }) == true,
                  (try? RoutineTestInputs(payload: proposal.payload))?.names.isEmpty == true,
                  let key = try? AgentRoutineSetup.scheduleKey(origin: scope.origin, service: service, workspace: scope.workspaceId,
                      app: scope.appNpub, owner: scope.signerNpub, channel: proposal.channel, edition: proposal.version, digest: proposal.digest),
                  // Existing checks: current ledger head for exactly this edition, enrolled binding and authorised agents.
                  let record = try? await context.typed.routineExecution(proposal, assigning: false, validate: MacRoutineExecution.validator),
                  let decision = record["decision"]?.text, let creator = record["creator"]?.text,
                  let binding = record["binding"], binding["binding_id"]?.text == context.bindingId,
                  binding["verified_fingerprint"]?.text == context.fingerprint,
                  let pins = try? RoutineTriggerConsent.Pins(channelId: proposal.channel, routineId: proposal.payload["routine_id"]?.text ?? "",
                                                             versionId: proposal.version, decisionId: decision, bindingId: context.bindingId,
                                                             payloadSha256: proposal.digest)
            else { continue }
            let current = context.current
            candidates.append(AgentConsentCandidate(
                assignment: .init(current: true, pins: pins, editionAuthorActorId: creator),
                enabled: { try await AgentRoutineSetup.scheduleStatus(key).enabled },
                enable: { @MainActor in
                    guard current() else { throw IdentityError.locked }
                    _ = try await MacRoutineExecution.launch(proposal, target: target, model: model, inputs: Data("{}".utf8),
                                                             source: UUID().uuidString.lowercased(), scheduleKey: key)
                }))
        }
        guard context.current(), !candidates.isEmpty else { return false }
        _ = await AgentOwnerConsents.apply(consents, candidates: candidates, ownerActorId: context.ownerActor,
                                           grants: delegation.grants, members: delegation.members, ledger: ledger, scope: scope.id)
        return false
    }

    private func ask(_ edition: AgentEdition, _ current: AgentPortableSettings?, workspace: String, scope: String) {
        // Delegated storage-7 creates have no immutable launch instructions or signed working directory.
        guard edition.kind != .create || edition.meta.creatorActorId == edition.meta.ownerId else { return }
        let item = Pending(edition: edition, workspace: workspace, scope: scope, current: current)
        if !pending.contains(item) { pending.removeAll { $0.id == item.id }; pending.append(item) }
    }
}

/// `AgentMachineHost` over the existing Agent Host operations for one home workspace. The owner signs membership and
/// trusted-author proofs; the agent never holds a human key. Every change uses the same route as the local settings.
struct MacAgentMachineHost: AgentMachineHost {
    let client: LocalAgentHostClient
    let home: AgentHomeWorkspace
    let ownerNpub: String
    let models: [String]
    /// Adds the agent as a workspace member and confirms its groups (owner signs). Returns whether the workspace is E1.
    let membership: @Sendable (String) async throws -> Bool
    let members: @Sendable () async throws -> Set<String>
    let sign: @Sendable (AmbulandoCore.NostrEventTemplate) async throws -> AmbulandoCore.NostrEvent

    func bindings() async throws -> [AgentHostBinding] {
        let agents = try await client.agents()
        return try await client.remoteAgents().compactMap { entry in
            guard entry.binding.claim == nil, let agent = agents.first(where: { $0.id == entry.agentId }) else { return nil }
            return AgentHostBinding(localId: entry.agentId, definitionId: entry.binding.definitionId,
                                    homeWorkspaceId: entry.binding.home.workspaceId, agentNpub: agent.agentNpub,
                                    templateVersion: entry.binding.template.version)
        }
    }

    func usableModels() async throws -> [String] { models }

    func currentSettings(localId: String) async throws -> AgentPortableSettings {
        let (state, name, base) = try await local(localId)
        return try Self.core(state.portable(name: name, baseFolder: base, workspaceId: home.workspaceId, owner: ownerNpub))
    }

    func provision(_ edition: AgentEdition) async throws -> AgentHostBinding {
        guard edition.kind != .create || edition.meta.creatorActorId == edition.meta.ownerId else {
            throw AgentApplyFailure("legacy_draft")
        }
        let summary = try await client.provisionAgent(RemoteProvisionRequest(
            definitionId: edition.agentId, name: edition.settings.name, home: home,
            template: AgentTemplateReference(name: edition.templateRef, version: edition.templateVersion)))
        return AgentHostBinding(localId: summary.id, definitionId: edition.agentId, homeWorkspaceId: home.workspaceId,
                                agentNpub: summary.agentNpub, templateVersion: edition.templateVersion)
    }

    func enrol(_ binding: AgentHostBinding, workspaceId: String) async throws {
        guard workspaceId == home.workspaceId else { throw AgentApplyFailure("home_mismatch") }
        let scoped = client.scoped(to: binding.localId)
        if try await scoped.state().homeBinding(workspaceId: workspaceId, owner: ownerNpub) != nil { return }
        let encrypted = try await membership(binding.agentNpub)
        let enrolled = try await scoped.enroll(origin: home.origin, workspaceId: workspaceId, appNpub: home.appNpub,
                                               trustedAuthors: [ownerNpub], encrypted: encrypted)
        guard enrolled.enabled, enrolled.agentNpub == binding.agentNpub, enrolled.workspaceId == workspaceId else {
            throw AgentApplyFailure("enrolment_unconfirmed")
        }
    }

    func apply(_ settings: AgentPortableSettings, previous: AgentPortableSettings?, to binding: AgentHostBinding,
               workspaceId: String) async throws {
        guard workspaceId == home.workspaceId else { throw AgentApplyFailure("home_mismatch") }
        do { try await change(to: settings, localId: binding.localId) }
        catch {
            // Restore the working revision; a refusal changed nothing.
            if !(error is AgentApplyFailure), let previous { try? await change(to: previous, localId: binding.localId) }
            throw error
        }
    }

    func promote(_ binding: AgentHostBinding, workspaceId: String) async throws -> AgentHostBinding {
        guard workspaceId == home.workspaceId else { throw AgentApplyFailure("home_mismatch") }
        let moved = try await client.scoped(to: binding.localId).promoteHome(home)
        return AgentHostBinding(localId: binding.localId, definitionId: moved.definitionId, homeWorkspaceId: moved.home.workspaceId,
                                agentNpub: binding.agentNpub, templateVersion: moved.template.version)
    }

    func adopt(localId: String, definitionId: String, workspaceId: String) async throws -> AgentHostBinding {
        guard workspaceId == home.workspaceId else { throw AgentApplyFailure("home_mismatch") }
        let (agents, bound) = (try await client.agents(), try await client.scoped(to: localId).adopt(definitionId: definitionId, home: home))
        guard let agent = agents.first(where: { $0.id == localId }) else { throw AgentApplyFailure("unknown_local_agent") }
        return AgentHostBinding(localId: localId, definitionId: bound.definitionId, homeWorkspaceId: bound.home.workspaceId,
                                agentNpub: agent.agentNpub, templateVersion: bound.template.version)
    }

    // MARK: - Applying

    private func local(_ localId: String) async throws -> (LocalAgentStateSnapshot, String, String?) {
        guard let summary = try await client.agents().first(where: { $0.id == localId }) else {
            throw AgentApplyFailure("unknown_local_agent")
        }
        let scoped = client.scoped(to: localId)
        let profile = try? await scoped.profile()
        let name = profile.flatMap { $0.name.isEmpty ? nil : $0.name } ?? summary.name
        return (try await scoped.state(), name, summary.baseFolder)
    }

    private func change(to settings: AgentPortableSettings, localId: String) async throws {
        let scoped = client.scoped(to: localId)
        let (state, name, base) = try await local(localId)
        let plan: [PortableSettingsChange]
        do {
            plan = try state.changes(to: Self.host(settings), currentName: name, baseFolder: base,
                                     workspaceId: home.workspaceId, owner: ownerNpub)
        } catch let refusal as PortableSettingsRefusal { throw AgentApplyFailure(refusal.reason) }
        for step in plan {
            switch step {
            case let .name(next):
                var profile = (try await scoped.profile()) ?? LocalAgentProfile()
                profile.name = next
                _ = try await scoped.saveProfile(profile)
            case let .provider(config):
                let now = try await scoped.state()
                try await scoped.replaceProvider(config, expected: now.provider, bindings: now.bindings)
            case let .internet(mode):
                _ = try await (mode == .off ? scoped.revokeInternet() : scoped.setInternet(mode))
            case let .folders(grants):
                try await scoped.setFolders(grants)
            case let .author(key, allow):
                // Each change consumes the binding nonce, so read it fresh.
                guard let binding = try await scoped.state().homeBinding(workspaceId: home.workspaceId, owner: ownerNpub),
                      let nonce = binding.authorNonce else { throw AgentApplyFailure("not_enrolled") }
                if allow, !(try await members()).contains(key) { throw AgentApplyFailure("instructor_not_member") }
                let event = try await sign(AmbulandoCore.NostrEventTemplate(
                    kind: AuthorChange.kind, tags: AuthorChange.tags(binding, nonce: nonce, author: key, allow: allow),
                    content: "", createdAt: Int(Date().timeIntervalSince1970)))
                let proof = try JSONDecoder().decode(AmbulandoLocalAgent.NostrEvent.self, from: JSONEncoder().encode(event))
                _ = try await scoped.changeAuthor(AuthorChange(bindingId: binding.id, author: key, allow: allow, proof: proof))
            }
        }
    }

    // MARK: - Mapping (identical wire values on both sides)

    static func host(_ s: AgentPortableSettings) throws -> PortableAgentSettings {
        guard let internet = InternetPermissionMode(rawValue: s.internet.rawValue) else { throw AgentApplyFailure("internet_unavailable") }
        return PortableAgentSettings(name: s.name, harness: s.harness.rawValue, modelId: s.modelId, instructors: s.instructors,
                                     internet: internet, folders: try s.folders.map {
                                         guard let mode = FolderAccessMode(rawValue: $0.mode.rawValue) else { throw AgentApplyFailure("folder_invalid") }
                                         return .init(path: $0.path, mode: mode)
                                     })
    }

    static func core(_ s: PortableAgentSettings) throws -> AgentPortableSettings {
        guard let harness = AgentHarness(rawValue: s.harness), let internet = AgentInternetMode(rawValue: s.internet.rawValue)
        else { throw AgentApplyFailure("harness_unavailable") }
        return try AgentPortableSettings(name: s.name, harness: harness, modelId: s.modelId, instructors: s.instructors,
                                         internet: internet, folders: s.folders.map {
                                             guard let mode = AgentFolder.Mode(rawValue: $0.mode.rawValue) else { throw AgentApplyFailure("folder_invalid") }; return try AgentFolder(path: $0.path, mode: mode)
                                         })
    }
}

// MARK: - Owner UI on this Mac

/// Creation and promotion requests waiting for the owner on this Mac. Approving provisions or promotes through the
/// existing operations on the next pass; declining records `rejected`. Nothing changes until one is chosen.
struct MacAgentDefinitionApprovals: View {
    @Environment(MacUI.self) private var ui

    var body: some View {
        let definitions = ui.agentDefinitions
        if !definitions.pending.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Waiting for your approval on this Mac").font(.amb(.footnote).weight(.semibold))
                ForEach(definitions.pending) { item in
                    let s = item.edition.settings
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.edition.kind == .promote ? "Make \(item.workspace) the home of \(s.name)" : "Create \(s.name) in \(item.workspace)")
                            .font(.amb(.body).weight(.medium))
                        // Exactly the settings applied on Approve (checked again after applying).
                        MacAgentSettingsPreview(settings: s)
                        HStack {
                            Button("Approve") { definitions.decide(item, approve: true) }
                                .accessibilityIdentifier("agentDefinitions.approve")
                            Button("Decline", role: .destructive) { definitions.decide(item, approve: false) }
                                .accessibilityIdentifier("agentDefinitions.decline")
                        }
                    }
                    .padding(10)
                    .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
                    .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
                }
            }
        }
    }
}

/// Owner control for the selected workspace (D1): offer this Mac to the workspace Chief of Staff
/// for drafting new agents. Shown only where this Mac reported its models as the workspace owner. Each new
/// agent still waits for Approve here; withdrawing stops further delegated drafts but changes no existing agent.
struct MacAgentDefinitionOffer: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        let definitions = ui.agentDefinitions
        if let workspaceId = model.selectedWorkspaceBoundary?.workspaceId {
            if let offered = definitions.offers[workspaceId] {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(get: { offered }, set: { change($0) })) {
                        Text("Let delegates draft agents on this Mac").font(.amb(.body))
                    }
                    .toggleStyle(.switch)
                    .disabled(busy || !model.isUnlocked)
                    .accessibilityIdentifier("agentDefinitions.offer")
                    if offered, let scope = model.selectedWorkspaceBoundary {
                        RemoteHostConsent(scope: scope.id).id(scope.id)
                    }
                    Text(offered ? "The workspace Chief of Staff can propose new agents here."
                                 : "Only you can create agents on this Mac.")
                        .font(.amb(.caption)).foregroundStyle(.secondary)
                    if let failure { Text(failure).font(.amb(.caption)).foregroundStyle(.red) }
                }
            }
            if let note = definitions.notes[workspaceId] {
                Text(note).font(.amb(.caption)).foregroundStyle(.secondary).accessibilityIdentifier("agentDefinitions.note")
            }
        }
    }

    private func change(_ on: Bool) {
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do { try await ui.agentDefinitions.setOffered(on, model: model) }
            catch { failure = "Couldn’t change the offer. Check the connection and try again." }
        }
    }
}

/// Owner action (row 18) on an agent this Mac hosts and has enrolled in the selected workspace, homed in another
/// workspace: preview the settings this Mac runs now (no files, keys or secrets), then make this workspace its home with
/// exactly those. Works without a backup here; an earlier backup is continued, not used for the settings.
struct MacAgentDefinitionPromote: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let localId: String
    @State private var preview: AgentPortableSettings?
    @State private var busy = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let preview {
                Text("Make this workspace its home with the settings this Mac uses now:").font(.amb(.caption).weight(.semibold))
                MacAgentSettingsPreview(settings: preview)
                HStack {
                    Button("Switch home") { confirm(preview) }
                        .disabled(busy || !model.isUnlocked)
                        .accessibilityIdentifier("agentDefinitions.promote.confirm")
                    Button("Cancel") { self.preview = nil }
                }
            } else {
                Button("Make this workspace its home…") { load() }
                    .disabled(busy || !model.isUnlocked)
                    .accessibilityIdentifier("agentDefinitions.promote")
            }
            if let result { Text(result).font(.amb(.caption)).foregroundStyle(.secondary) }
        }
    }

    private func load() {
        busy = true
        result = nil
        Task {
            defer { busy = false }
            do {
                let found = try await ui.agentDefinitions.homePreview(localId, model: model)
                if found.homeHere { result = "This workspace is already its home." } else { preview = found.settings }
            } catch let failure as AgentApplyFailure where failure.reason == "unknown_local_agent" {
                result = "Use Allow editing from other devices to make this workspace its home."
            } catch {
                result = "Couldn’t read this agent’s settings. Check that this workspace has agent definitions installed and this Mac is enrolled in Routines."
            }
        }
    }

    private func confirm(_ settings: AgentPortableSettings) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await ui.agentDefinitions.promoteHere(localId, preview: settings, model: model)
                preview = nil
                result = "Switching home. Other workspaces keep their copies as passive backups."
            } catch let failure as AgentApplyFailure {
                preview = nil
                switch failure.reason {
                case "settings_changed": result = "This agent’s settings changed. Review them again."
                case "home_conflict": result = "Another home request for this agent is waiting here. Review it in Agents."
                case "already_home": result = "This workspace is already its home."
                default: result = "Couldn’t switch home (\(failure.reason))."
                }
            } catch {
                result = "Couldn’t switch home. Check the connection and try again."
            }
        }
    }
}

/// Portable settings as the owner reviews them before approving: exactly what the machine applies.
struct MacAgentSettingsPreview: View {
    let settings: AgentPortableSettings

    var body: some View {
        let s = settings
        VStack(alignment: .leading, spacing: 2) {
            Text("Name: \(s.name)")
            Text("Harness: \(s.harness.rawValue)" + (s.modelId.isEmpty ? " (default model)" : " · \(s.modelId)"))
            Text("Internet: \(s.internet.rawValue)")
            Text(s.folders.isEmpty ? "No extra folders" : "Folders: " + s.folders.map { "\($0.path) (\($0.mode == .readWrite ? "read and write" : "read only"))" }.joined(separator: ", "))
            Text(s.instructors.isEmpty ? "Only you can instruct it" : "Also instructed by: " + s.instructors.joined(separator: ", "))
        }
        .font(.amb(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
    }
}

/// Owner action on an agent this Mac already hosts and has enrolled in the selected workspace: record its portable
/// settings so they can be edited from other devices. Keeps its identity, files and home folder.
struct MacAgentDefinitionAdopt: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let localId: String
    @State private var busy = false
    @State private var result: String?

    var body: some View {
        Button("Allow editing from other devices") {
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await ui.agentDefinitions.adopt(localId, model: model)
                    result = "Settings shared with this workspace."
                } catch let failure as AgentApplyFailure where failure.reason == "home_elsewhere" {
                    result = "This agent is already managed from another workspace."
                } catch {
                    result = "Couldn’t share settings. Check that this workspace has agent definitions installed and this Mac is enrolled in Routines."
                }
            }
        }
        .disabled(busy || !model.isUnlocked)
        .accessibilityIdentifier("agentDefinitions.adopt")
        if let result { Text(result).font(.amb(.caption)).foregroundStyle(.secondary) }
    }
}


private struct RemoteHostConsent: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let scope: String
    @State private var enabled = false
    @State private var projects: [String] = []
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        Toggle("Allow agents approved on other devices", isOn: Binding(get: { enabled }, set: { value in
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await ui.agentDefinitions.allowRemote(value, scope: scope, model: model)
                    enabled = value
                    if !value { projects = [] }
                    failed = false
                } catch { failed = true }
            }
        }))
        .onAppear { enabled = UserDefaults.standard.string(forKey: "remoteHost." + scope) != nil }
        .disabled(busy || !model.isUnlocked)
        if enabled {
            Button("Authorize project for remote agents…") {
                guard let binding = UserDefaults.standard.string(forKey: "remoteHost." + scope) else { return }
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = false
                panel.resolvesAliases = false
                panel.message = "Allow remotely approved agents in this workspace to request read or write access to this exact project."
                guard panel.runModal() == .OK, let path = panel.url?.path, path != "/",
                      model.isUnlocked, model.selectedWorkspaceBoundary?.id == scope,
                      UserDefaults.standard.string(forKey: "remoteHost." + scope) == binding else { return }
                var consent = RemoteProjectConsent(binding: binding, entry: UserDefaults.standard.dictionary(forKey: "remoteProject." + scope))
                consent.add(path)
                UserDefaults.standard.set(consent.entry, forKey: "remoteProject." + scope)
                projects = consent.paths
            }
            .onAppear {
                let binding = UserDefaults.standard.string(forKey: "remoteHost." + scope) ?? ""
                projects = RemoteProjectConsent(binding: binding, entry: UserDefaults.standard.dictionary(forKey: "remoteProject." + scope)).paths
            }
            ForEach(Array(projects.enumerated()), id: \.offset) { _, path in
                HStack {
                    Text(verbatim: path)
                    Button("Remove") {
                        guard model.isUnlocked, model.selectedWorkspaceBoundary?.id == scope,
                              let binding = UserDefaults.standard.string(forKey: "remoteHost." + scope) else { return }
                        let key = "remoteProject." + scope
                        let consent = RemoteProjectConsent(binding: binding, entry: UserDefaults.standard.dictionary(forKey: key))
                        projects = consent.paths.filter { !$0.utf8.elementsEqual(path.utf8) }
                        UserDefaults.standard.set(["binding": binding, "paths": projects] as [String: Any], forKey: key)
                    }
                }
            }
        }
        Text("New agents can request folders under ~/Ambulando Remote or one exact authorized project. Add each project separately. Turning off hosting clears project permission for future agents.")
            .font(.caption)
        if failed { Text("Couldn’t change remote hosting.") }
    }
}
