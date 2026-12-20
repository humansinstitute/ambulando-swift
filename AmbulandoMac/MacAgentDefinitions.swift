import AmbulandoCore
import AmbulandoLocalAgent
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
        let current: AgentPortableSettings?
        var id: String { edition.id }
    }

    private(set) var pending = [Pending]()
    /// Last outcome per workspace, for diagnostics and the Agents list.
    private(set) var notes = [String: String]()
    private var decisions = [String: Bool]()
    private var refreshRequested = false
    private var generation = UUID()

    func requestRefresh() { refreshRequested = true }

    func decide(_ item: Pending, approve: Bool) {
        decisions[item.edition.id] = approve
        pending.removeAll { $0.id == item.id }
        refreshRequested = true
    }

    func run(_ model: AppModel) async {
        let token = UUID()
        generation = token
        pending = []
        notes = [:]
        decisions = [:]
        #if AMBULANDO_TEST
        return
        #else
        guard model.fixture == nil, let account = model.agentAccount else { return }
        while !Task.isCancelled && generation == token && model.agentAccount == account {
            refreshRequested = false
            for entry in model.enabledWorkspaceEntries {
                guard !Task.isCancelled, generation == token, model.agentAccount == account else { return }
                let workspaceId = entry.workspace.id
                do {
                    guard let context = try await context(model, entry, token: token) else { continue }
                    let steps = try await context.reconciler.reconcile()
                    guard context.current() else { continue }
                    await applyConsents(context, model)
                    guard context.current() else { continue }
                    let blocked = Set(steps.values.compactMap { if case let .blocked(r) = $0 { r } else { nil } })
                    notes[workspaceId] = blocked.isEmpty ? nil : "Blocked: " + blocked.sorted().joined(separator: ", ")
                } catch {
                    guard generation == token else { return }
                    // Storage 7 not installed is the normal state before activation.
                    notes[workspaceId] = (error as? FreshCoreError)?.code == "agents_profile_unavailable"
                        ? nil : "Agent definitions unavailable. Retrying."
                }
            }
            for _ in 0..<120 where !Task.isCancelled && generation == token && !refreshRequested {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        #endif
    }

    /// Owner action: records an agent this Mac already hosts as a definition homed in the selected workspace, with its
    /// current portable settings (rev 1 `adopt`). No new identity, no copy and no file sync.
    func adopt(_ localId: String, model: AppModel) async throws {
        guard let boundary = model.selectedWorkspaceBoundary,
              let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == boundary }),
              let context = try await context(model, entry, token: generation) else { throw IdentityError.locked }
        _ = try await context.reconciler.adopt(localId: localId)
        refreshRequested = true
    }

    struct Context {
        let reconciler: AgentMachineReconciler
        let current: @MainActor () -> Bool
        let store: AgentWorkspaceTables
        let target: PersonalInboxTarget
        let typed: TypedInboxRuntime
        let ownerActor: String
        let bindingId: String
        let fingerprint: String
    }

    /// The owner-session reconciler for one workspace on the current account, after this machine's signed model report
    /// and its owner offer are current. Nil where this session is not the owner or this Mac is not enrolled there.
    private func context(_ model: AppModel, _ entry: EnabledWorkspaceEntry, token: UUID) async throws -> Context? {
        let scope = entry.boundary
        guard let descriptor = MacLocalAgentBridge.loadDescriptor(), let connection = model.connection,
              entry.connection.id == connection.id, let sync = model.sync, let manager = model.manager,
              entry.workspace.ownerNpub == scope.signerNpub, scope.signerNpub == connection.signerNpub,
              let runtime = entry.runtime, let typed = runtime.typedInbox, let service = entry.connection.towerNpub,
              let fingerprint = await AgentRoutineSetup.fingerprint() else { return nil }
        let account = model.agentAccount
        let current: @MainActor () -> Bool = { [weak self, weak model] in
            guard let self, let model else { return false }
            return self.generation == token && model.agentAccount == account && model.isUnlocked
                && entry.enabled && entry.runtime === runtime
        }
        let owner = scope.signerNpub
        let workspaceId = scope.workspaceId
        let reader = runtime.store.reader
        guard let ownerActor = try await reader.members(workspaceId: workspaceId)
            .first(where: { $0.npub == owner })?.actorId.lowercased() else { return nil }
        let store = try typed.agentWorkspaceTables(ownerActorId: ownerActor) {
            Set(try await reader.members(workspaceId: workspaceId).map(\.actorId))
        }
        guard let device = try await typed.routineDevices(.list).first(where: { $0.fingerprint == fingerprint && !$0.revoked }) else {
            notes[workspaceId] = "Enrol this Mac in Routines to host agents here."
            return nil
        }
        // Only the managed relay's public tariff list; the host decides what is usable here.
        let catalogue = (try? await ManagedRelayPayerClient.activeModels(origin: ManagedRelayPayerClient.origin)) ?? []
        let report = try await AgentRoutineSetup.reportModels(WorkspaceModelReport(
            origin: scope.origin, service: service, workspace: workspaceId, app: scope.appNpub, binding: device.id,
            manifest: AgentsSchema.digest, catalogue: catalogue))
        guard current(), let object = try JSONSerialization.jsonObject(with: report) as? [String: Any],
              let ids = object["model_ids"] as? [String], let reportedAt = object["models_reported_at"] as? String
        else { return nil }
        let workspace = entry.workspace
        let label = workspace.label
        let machine = MacAgentMachineHost(
            client: LocalAgentHostClient(descriptor: descriptor),
            home: try AgentHomeWorkspace(origin: scope.origin, workspaceId: workspaceId, appNpub: scope.appNpub),
            ownerNpub: owner, models: ids,
            membership: { npub in
                guard await current() else { throw IdentityError.locked }
                let target = try await sync.addLocalAgentMember(connection, workspace, agentNpub: npub)
                guard target.ownerNpub == owner, target.humanNpub == owner else { throw IdentityError.locked }
                try await manager.confirmAgentGroups(connection, workspace, npub: npub, encrypted: target.encrypted)
                return target.encrypted
            },
            members: { Set(try await reader.members(workspaceId: workspaceId).map(\.npub)) },
            sign: { template in
                guard await current() else { throw IdentityError.locked }
                try await sync.identity.requireSigner(npub: owner)
                return try await sync.identity.sign(template)
            })
        let approval = MacAgentApproval { [weak self] edition, settings in
            guard let self else { return nil }
            return await self.decision(edition, settings, workspace: label)
        }
        let reconciler = AgentMachineReconciler(workspaceId: workspaceId, ownerActorId: ownerActor, machineBindingId: device.id,
                                                store: store, host: machine, approval: approval)
        try await reconciler.syncOffer(label: device.name, offered: nil, modelIds: ids, modelsReportedAt: reportedAt)
        guard let sender = runtime.personalInbox else { return nil }
        return Context(reconciler: reconciler, current: current, store: store,
                       target: PersonalInboxTarget(entry: entry, runtime: runtime, sender: sender), typed: typed,
                       ownerActor: ownerActor, bindingId: device.id, fingerprint: fingerprint)
    }

    /// Phase 3 (machine rule 5): a verified consent, by the owner or a live delegate who did not write the edition, enables
    /// the approved schedule of the **current** assignment on this Mac instead of the local enable. The assignment is read
    /// through the existing execution checks; nothing is assigned, re-signed or relayed. Acts once per assignment.
    private func applyConsents(_ context: Context, _ model: AppModel) async {
        let target = context.target
        let scope = target.boundary
        guard let service = target.entry.connection.towerNpub,
              let consents = try? await context.store.consents().filter({ $0.pins.bindingId == context.bindingId }),
              !consents.isEmpty, let rows = try? await context.store.rows(),
              let library = try? await context.typed.routineLibrary(validate: MacRoutineExecution.validator) else { return }
        for version in Set(consents.map(\.pins.versionId)).sorted() {
            guard context.current(), let proposal = library.proposals[version], proposal.isCurrent,
                  proposal.payload["triggers"]?.values?.contains(where: { $0["kind"]?.text == "schedule" }) == true,
                  (try? RoutineTestInputs(payload: proposal.payload))?.names.isEmpty == true,
                  let key = try? AgentRoutineSetup.scheduleKey(origin: scope.origin, service: service, workspace: scope.workspaceId,
                      app: scope.appNpub, owner: scope.signerNpub, channel: proposal.channel, edition: proposal.version, digest: proposal.digest)
            else { continue }
            do {
                // Existing checks: current ledger head for exactly this edition, enrolled binding and authorised agents.
                let record = try await context.typed.routineExecution(proposal, assigning: false, validate: MacRoutineExecution.validator)
                guard let decision = record["decision"]?.text, let creator = record["creator"]?.text,
                      let binding = record["binding"], binding["binding_id"]?.text == context.bindingId,
                      binding["verified_fingerprint"]?.text == context.fingerprint else { continue }
                let marker = scope.id + "|" + decision
                guard !Self.acted.contains(marker) else { continue }
                let assignment = RoutineTriggerConsent.Assignment(current: true, pins: try .init(
                    channelId: proposal.channel, routineId: proposal.payload["routine_id"]?.text ?? "", versionId: proposal.version,
                    decisionId: decision, bindingId: context.bindingId, payloadSha256: proposal.digest), editionAuthorActorId: creator)
                guard RoutineTriggerConsent.enabling(consents, assignment: assignment, ownerActorId: context.ownerActor,
                                                     grants: rows.grants, members: rows.members) != nil, context.current() else { continue }
                if try await !AgentRoutineSetup.scheduleStatus(key).enabled {
                    _ = try await MacRoutineExecution.launch(proposal, target: target, model: model, inputs: Data("{}".utf8),
                                                             source: UUID().uuidString.lowercased(), scheduleKey: key)
                }
                Self.acted.insert(marker)
            } catch {
                // Kept pending: the local enable remains available and the next pass retries.
                continue
            }
        }
    }

    /// Assignments this Mac already acted on for a consent (per workspace and decision). Stopping the schedule locally
    /// afterwards is never undone by the same consent.
    private static var acted: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "agents.consents.acted") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "agents.consents.acted") }
    }

    private func decision(_ edition: AgentEdition, _ current: AgentPortableSettings?, workspace: String) -> Bool? {
        if let decided = decisions[edition.id] { return decided }
        let item = Pending(edition: edition, workspace: workspace, current: current)
        if !pending.contains(item) { pending.removeAll { $0.id == item.id }; pending.append(item) }
        return nil
    }
}

struct MacAgentApproval: AgentLocalApproval {
    let ask: @Sendable (AgentEdition, AgentPortableSettings?) async -> Bool?
    func decision(for edition: AgentEdition, current: AgentPortableSettings?) async -> Bool? { await ask(edition, current) }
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
            guard let agent = agents.first(where: { $0.id == entry.agentId }) else { return nil }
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
                        Group {
                            Text("Harness: \(s.harness.rawValue)" + (s.modelId.isEmpty ? " (default model)" : " · \(s.modelId)"))
                            Text("Internet: \(s.internet.rawValue)")
                            Text(s.folders.isEmpty ? "No extra folders" : "Folders: " + s.folders.map { "\($0.path) (\($0.mode == .readWrite ? "read and write" : "read only"))" }.joined(separator: ", "))
                            Text(s.instructors.isEmpty ? "Only you can instruct it" : "Also instructed by \(s.instructors.count) workspace member(s)")
                        }
                        .font(.amb(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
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
