import Foundation

/// Editor side of remote agent configuration (storage 7, contract draft 5, selection draft 3): what an owner or an
/// explicitly delegated Chief of Staff sees and may save from this Mac for agents hosted on any enrolled machine. It
/// never applies anything; the machine's owner session re-checks every edition (`AgentMachineReconciler`).

/// An authorised edition that lost to a sibling on the same base: shown as superseded, never applied or retried.
public struct AgentEditionConflict: Sendable, Equatable, Hashable {
    public let id: String
    public let baseEditionId: String
    public let winnerId: String
}

/// `nextEdition`: base and revision of the next save, from the head of the valid chain only.
public struct AgentNextEdition: Sendable, Equatable {
    public let baseEditionId: String
    public let revisionNo: Int64
}

/// `requestedEdition` plus the sibling conflicts and next save the editor needs.
public struct AgentEditorChain: Sendable, Equatable {
    public let requested: AgentRequested
    public let head: AgentEdition?
    public let conflicts: [AgentEditionConflict]
    /// `requested.ignored` without the conflicts.
    public let ignored: [String]
    public var next: AgentNextEdition { AgentDefinitions.nextEdition(head: head) }
}

extension AgentDefinitions {
    public static func nextEdition(head: AgentEdition?) -> AgentNextEdition {
        head.map { AgentNextEdition(baseEditionId: $0.id, revisionNo: $0.revisionNo + 1) } ?? AgentNextEdition(baseEditionId: "", revisionNo: 1)
    }

    /// The chain with conflicts: an eligible child of a step on the path that lost to the chosen child.
    public static func editorChain(_ editions: [AgentEdition], ownerActorId: String, agentId: String,
                                   authority: (AgentEdition) -> AgentAuthority?, appliedEditionId: String = "") -> AgentEditorChain {
        let requested = requestedEdition(editions, ownerActorId: ownerActorId, agentId: agentId, authority: authority,
                                         appliedEditionId: appliedEditionId)
        let scoped = editions.filter { inOwnerScope($0.meta, ownerActorId: ownerActorId) && $0.agentId == agentId }
        let byId = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var trusted = Set<String>()
        var cursor = byId[appliedEditionId]
        while let a = cursor, !trusted.contains(a.id) { trusted.insert(a.id); cursor = byId[a.baseEditionId] }
        func allowed(_ e: AgentEdition) -> Bool {
            if trusted.contains(e.id) { return true }
            switch authority(e) {
            case .owner?: return true
            case .delegate?: return !ownerOnly.contains(e.kind)
            case nil: return false
            }
        }
        func follows(_ head: AgentEdition?, _ root: AgentEdition?, _ e: AgentEdition) -> Bool {
            guard e.revisionNo == (head.map { $0.revisionNo + 1 } ?? 1) else { return false }
            guard let head else { return roots.contains(e.kind) || e.kind == .backup }
            if head.kind == .backup { return e.kind == .backup || e.kind == .promote }
            guard let root else { return false }
            return e.kind == .edit && e.machineBindingId == root.machineBindingId && e.homeWorkspaceId == root.homeWorkspaceId
        }
        let path = requested.path.compactMap { byId[$0] }
        var conflicts: [AgentEditionConflict] = []
        var root: AgentEdition?
        for (i, winner) in path.enumerated() {
            let previous = i == 0 ? nil : path[i - 1]
            let earlier = Set(path[..<i].map(\.id))
            for e in scoped where e.id != winner.id && !earlier.contains(e.id) && e.baseEditionId == (previous?.id ?? "")
                && follows(previous, root, e) && allowed(e) {
                conflicts.append(AgentEditionConflict(id: e.id, baseEditionId: e.baseEditionId, winnerId: winner.id))
            }
            if roots.contains(winner.kind) { root = winner }
        }
        let lost = Set(conflicts.map(\.id))
        return AgentEditorChain(requested: requested, head: path.last, conflicts: conflicts,
                                ignored: requested.ignored.filter { !lost.contains($0) })
    }
}

/// One agent as the editor shows it.
public struct RemoteAgentView: Sendable, Equatable, Identifiable {
    public let agentId: String
    public let chain: AgentEditorChain
    /// Newest owner-written status (`currentStatus`), if any.
    public let status: AgentStatus?
    /// The edition the machine reports as applied, when it is readable here.
    public let applied: AgentEdition?
    public var id: String { agentId }

    public var requested: AgentEdition? { chain.requested.edition }
    public var head: AgentEdition? { chain.head }
    public var root: AgentEdition? { chain.requested.root }
    public var baseline: AgentEdition? { chain.requested.baseline }
    /// A passive snapshot of an agent homed elsewhere: never applied here unless the owner promotes it.
    public var isBackupOnly: Bool { root == nil && head?.kind == .backup }
    /// The settings to show and edit: what is requested, else the latest backup.
    public var current: AgentEdition? { requested ?? head }
    public var machineBindingId: String { current?.machineBindingId ?? "" }
    public var name: String { current?.settings.name ?? "Agent" }
    /// The requested revision differs from what the machine applied.
    public var pending: Bool { requested.map { $0.id != status?.appliedEditionId } ?? false }

    /// Requested beside applied, with the machine's state.
    public var statusLine: String {
        if isBackupOnly {
            return "Backup revision \(head?.revisionNo ?? 0) · may be stale"
        }
        guard let requested else { return "No settings" }
        let applied = (status?.appliedRevisionNo ?? 0) > 0 ? "applied \(status!.appliedRevisionNo)" : "not applied yet"
        let state: String
        switch status?.requestedEditionId == requested.id ? status?.state : nil {
        case .awaitingLocalApproval?: state = "waiting for approval on the machine"
        case .blocked?: state = "blocked: " + RemoteAgentEditor.reasonLabel(status?.reason ?? "")
        case .rejected?: state = "declined on the machine"
        case .applied?, .provisioned?: state = pending ? "pending" : "up to date"
        case nil: state = pending ? "pending" : "up to date"
        }
        return "Requested \(requested.revisionNo) · \(applied) · \(state)"
    }
}

/// A machine the editor may target: the owner's device directory, or the owner's offers for a delegate.
public struct RemoteAgentMachine: Sendable, Equatable, Identifiable {
    public let bindingId: String
    public let name: String
    /// Nil until the machine has reported its models.
    public let modelIds: [String]?
    public let revoked: Bool
    /// Offered by the owner for delegated drafting.
    public let offered: Bool
    /// The owner's offer row for this binding, written by the machine's owner session.
    public let offerRowId: String?
    public var id: String { bindingId }
}

/// Everything one workspace's editor shows, from the rows this signer can read.
public struct RemoteAgentEditorSnapshot: Sendable, Equatable {
    public let ownerActorId: String
    public let selfActorId: String
    public let isOwner: Bool
    /// Not the owner, yet rows in the owner's scope are visible: only an explicit owner grant allows that.
    public let selfIsDelegate: Bool
    public let agents: [RemoteAgentView]
    public let machines: [RemoteAgentMachine]
    /// Owner only: live delegations the owner made, by grantee actor id.
    public let grants: [AgentGrant]
    public let offers: [AgentMachineOffer]

    public var canEdit: Bool { isOwner || selfIsDelegate }
    public var editor: AgentAuthority? { isOwner ? .owner : (selfIsDelegate ? .delegate : nil) }
    public func agent(_ id: String) -> RemoteAgentView? { agents.first { $0.agentId == id } }

    /// Latest owner-written offer per binding.
    static func latestOffers(_ offers: [AgentMachineOffer], owner: String) -> [String: AgentMachineOffer] {
        var latest: [String: AgentMachineOffer] = [:]
        for m in offers.filter({ $0.meta != nil }).sorted(by: { AgentDefinitions.newest($0.meta!, $1.meta!) })
        where m.meta?.ownerId == owner && m.meta?.creatorActorId == owner && latest[m.bindingId] == nil { latest[m.bindingId] = m }
        return latest
    }

    /// `devices`: the owner's device directory (empty for a delegate, who cannot list it).
    public static func project(_ rows: AgentWorkspaceRows, ownerActorId: String, selfActorId: String,
                               devices: [(id: String, name: String, revoked: Bool, modelIds: [String]?)]) -> RemoteAgentEditorSnapshot {
        let owner = ownerActorId.lowercased(), me = selfActorId.lowercased()
        let isOwner = !owner.isEmpty && owner == me
        let scopedEditions = rows.editions.filter { AgentDefinitions.inOwnerScope($0.meta, ownerActorId: owner) }
        let scopedOffers = rows.machines.filter { $0.meta.map { AgentDefinitions.inOwnerScope($0, ownerActorId: owner) } ?? false }
        let selfIsDelegate = !isOwner && !me.isEmpty && rows.members.contains(me) && !(scopedEditions.isEmpty && scopedOffers.isEmpty)
        // A delegate cannot read grants: it trusts the owner and itself; the machine applies the full rule.
        let delegates = isOwner ? AgentDefinitions.ownerDelegates(rows.grants, ownerActorId: owner, members: rows.members)
            : (selfIsDelegate ? [me] : [])
        let authority: (AgentEdition) -> AgentAuthority? = {
            AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: owner, delegates: delegates)
        }
        let byId = Dictionary(scopedEditions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let agents = Set(scopedEditions.map(\.agentId)).sorted().compactMap { agentId -> RemoteAgentView? in
            let status = AgentDefinitions.currentStatus(rows.statuses, ownerActorId: owner, agentId: agentId)
            let chain = AgentDefinitions.editorChain(rows.editions, ownerActorId: owner, agentId: agentId, authority: authority,
                                                     appliedEditionId: status?.appliedEditionId ?? "")
            guard chain.head != nil else { return nil }
            return RemoteAgentView(agentId: agentId, chain: chain, status: status, applied: status.flatMap { byId[$0.appliedEditionId] })
        }.sorted { ($0.name.lowercased(), $0.agentId) < ($1.name.lowercased(), $1.agentId) }
        let offers = latestOffers(rows.machines, owner: owner)
        let machines: [RemoteAgentMachine]
        if isOwner {
            machines = devices.map { d in
                let offer = offers[d.id]
                return RemoteAgentMachine(bindingId: d.id, name: d.name, modelIds: d.modelIds, revoked: d.revoked,
                                          offered: offer?.offered ?? false, offerRowId: offer?.meta?.id)
            }.sorted { ($0.name, $0.bindingId) < ($1.name, $1.bindingId) }
        } else {
            // Every owner offer, so edits on a withdrawn machine can still be checked; only offered ones take new agents.
            machines = offers.values.map {
                RemoteAgentMachine(bindingId: $0.bindingId, name: $0.label, modelIds: $0.modelsReportedAt.isEmpty ? nil : $0.modelIds,
                                   revoked: false, offered: $0.offered, offerRowId: $0.meta?.id)
            }.sorted { ($0.name, $0.bindingId) < ($1.name, $1.bindingId) }
        }
        let grants = isOwner ? rows.grants.filter { $0.meta.creatorActorId == owner && $0.canRead && $0.canWrite } : []
        return RemoteAgentEditorSnapshot(ownerActorId: owner, selfActorId: me, isOwner: isOwner, selfIsDelegate: selfIsDelegate,
                                         agents: agents, machines: machines, grants: grants, offers: Array(offers.values))
    }
}

/// The create/edit form. `modelId` nil: not chosen yet; `""`: the harness CLI default.
public struct RemoteAgentDraft: Sendable, Equatable {
    public var name = ""
    public var machineId: String?
    public var harness: AgentHarness = .claudeCode
    public var modelId: String?
    public var instructors: [String] = []
    public var internet: AgentInternetMode = .off
    public var folders: [AgentFolder] = []
    public var templateVersion = AgentDefinitions.templateVersion

    public init() {}

    public init(editing view: RemoteAgentView) {
        let s = view.current?.settings
        name = s?.name ?? ""
        machineId = view.current?.machineBindingId
        harness = s?.harness ?? .claudeCode
        modelId = s?.modelId
        instructors = s?.instructors ?? []
        internet = s?.internet ?? .off
        folders = s?.folders ?? []
        templateVersion = view.current?.templateVersion ?? AgentDefinitions.templateVersion
    }

    /// Semantic copy: the same portable settings for a new agent on another machine; the machine makes a fresh identity.
    public static func copy(of view: RemoteAgentView) -> RemoteAgentDraft {
        var draft = RemoteAgentDraft(editing: view)
        draft.name = String(("Copy of " + draft.name).prefix(80)).trimmingCharacters(in: .whitespaces)
        draft.machineId = nil
        draft.modelId = nil
        draft.templateVersion = AgentDefinitions.templateVersion
        return draft
    }

    public func machine(_ machines: [RemoteAgentMachine]) -> RemoteAgentMachine? { machines.first { $0.bindingId == machineId } }

    /// Only what the machine reported as usable now, never a built-in list.
    public func modelChoices(_ machines: [RemoteAgentMachine]) -> [(modelId: String, label: String)] {
        AgentDefinitions.modelChoices(machine(machines)?.modelIds ?? [], harness: harness)
    }

    public func modelNote(_ machines: [RemoteAgentMachine]) -> String? {
        guard let m = machine(machines) else { return "Choose a machine first." }
        if m.modelIds == nil { return "\(m.name) hasn't reported its models yet. Open Ambulando Agents on it." }
        if modelChoices(machines).isEmpty { return "\(m.name) reports no usable model for \(RemoteAgentEditor.label(harness)). Install or sign in to it there." }
        return nil
    }

    public func settings() throws -> AgentPortableSettings {
        try AgentPortableSettings(name: name.trimmingCharacters(in: .whitespacesAndNewlines), harness: harness, modelId: modelId ?? "",
                                  instructors: instructors, internet: internet, folders: folders)
    }

    /// Why Save is unavailable, or nil. Editing keeps an unchanged model the machine no longer lists. A delegate's edit
    /// may not widen folders, internet or instructors beyond the baseline.
    public func problem(_ machines: [RemoteAgentMachine], editing: RemoteAgentView?, delegate: Bool) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Name the agent." }
        if trimmed.count > 80 { return "Use at most 80 characters for the name." }
        let m = machine(machines)
        if editing == nil && m == nil { return "Choose a machine." }
        if m?.revoked == true { return "That machine is no longer enrolled." }
        guard let modelId else { return modelNote(machines) ?? "Choose a model." }
        let base = editing?.current?.settings
        let unchanged = base != nil && base?.harness == harness && base?.modelId == modelId
        if !unchanged && !AgentDefinitions.modelUsable(m?.modelIds ?? [], harness: harness, modelId: modelId) {
            return "Choose a model this machine reports."
        }
        guard let settings = try? settings() else { return "Check the settings: names, instructors and folders must be valid and distinct." }
        if delegate, let editing, editing.baseline.map({ settings.expandsAccess(from: $0.settings) }) ?? true {
            return "Only the workspace owner can add folders, internet access or instructors."
        }
        return nil
    }

    /// What an owner's save approves beyond the baseline (for example a delegate's pending widening).
    public func widening(from baseline: AgentPortableSettings?) -> [String] {
        guard let baseline, let s = try? settings() else { return [] }
        var result: [String] = []
        if s.internet.rank > baseline.internet.rank { result.append("internet access") }
        let known = Dictionary(baseline.folders.map { ($0.path, $0.mode) }, uniquingKeysWith: { a, _ in a })
        if s.folders.contains(where: { known[$0.path] == nil || (known[$0.path] == .readOnly && $0.mode == .readWrite) }) { result.append("folders") }
        if s.instructors.contains(where: { !baseline.instructors.contains($0) }) { result.append("instructors") }
        return result
    }
}

public enum RemoteAgentEditor {
    public static func label(_ harness: AgentHarness) -> String {
        switch harness {
        case .pi: "Pi"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .antigravity: "Antigravity"
        }
    }

    public static func label(_ internet: AgentInternetMode) -> String {
        switch internet {
        case .off: "Off"
        case .hours24: "24 hours"
        case .days7: "7 days"
        case .always: "Always"
        }
    }

    public static func reasonLabel(_ code: String) -> String {
        switch code {
        case "not_authorised", "unauthorised": "not authorised"
        case "not_member": "you're not a member of this workspace"
        case "owner_only", "owner_required": "only the workspace owner can do that"
        case "owner_approval_required": "wider access needs the workspace owner"
        case "conflict": "someone else saved first; reopen to edit the current revision"
        case "binding_changed": "the machine can't change"
        case "binding_not_offered": "the owner doesn't offer that machine"
        case "machine_unknown": "machine not found"
        case "machine_revoked": "that machine is no longer enrolled"
        case "model_unavailable": "the machine doesn't report that model"
        case "harness_unavailable": "the harness isn't installed on the machine"
        case "spending_approval_required": "spending needs approval on the machine"
        case "invalid_backup": "a backup can't replace a live agent here"
        case "agent_not_on_machine": "the agent isn't hosted from this workspace"
        case "not_applicable": "a backup is never applied"
        case "unknown_local_agent": "the machine doesn't host that agent"
        case "instructor_not_member": "an instructor isn't a workspace member"
        case "": "unknown reason"
        default: code.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// `AgentWriteRules`: checks every edition before it is sent, against freshly read rows. It narrows, never widens,
    /// what NStack and the machine's owner session enforce again.
    public static func writeProblem(_ edition: AgentEdition, view: RemoteAgentView?, snapshot: RemoteAgentEditorSnapshot) -> String? {
        guard let editor = snapshot.editor else { return "not_authorised" }
        guard edition.meta.ownerId == snapshot.ownerActorId else { return "not_authorised" }
        if edition.kind == .adopt { return "owner_only" }
        if edition.kind == .promote && editor != .owner { return "owner_only" }
        let head = view?.head
        let next = AgentDefinitions.nextEdition(head: head)
        guard edition.baseEditionId == next.baseEditionId, edition.revisionNo == next.revisionNo else { return "conflict" }
        let machine = snapshot.machines.first { $0.bindingId == edition.machineBindingId }
        switch edition.kind {
        case .create:
            if head != nil { return "conflict" }
            if editor == .delegate && machine?.offered != true { return "binding_not_offered" }
        case .edit:
            guard let root = view?.root, head?.kind != .backup else { return "agent_not_on_machine" }
            if edition.machineBindingId != root.machineBindingId || edition.homeWorkspaceId != root.homeWorkspaceId { return "binding_changed" }
        case .backup:
            return head == nil || head?.kind == .backup ? nil : "invalid_backup"
        case .promote:
            if let head, head.kind != .backup { return "conflict" }
            guard let machine else { return "machine_unknown" }
            return machine.revoked ? "machine_revoked" : nil
        case .adopt:
            return "owner_only"
        }
        guard let machine else { return editor == .delegate ? "binding_not_offered" : "machine_unknown" }
        if machine.revoked { return "machine_revoked" }
        let base = head?.settings
        if base == nil || base?.harness != edition.settings.harness || base?.modelId != edition.settings.modelId,
           !AgentDefinitions.modelUsable(machine.modelIds ?? [], harness: edition.settings.harness, modelId: edition.settings.modelId) {
            return "model_unavailable"
        }
        if editor == .delegate, edition.kind == .edit,
           view?.baseline.map({ edition.settings.expandsAccess(from: $0.settings) }) ?? true { return "owner_approval_required" }
        return nil
    }

    static func meta(_ snapshot: RemoteAgentEditorSnapshot) -> AgentRowMeta {
        AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: snapshot.ownerActorId, creatorActorId: snapshot.selfActorId, createdAt: "")
    }

    /// A new agent (`create`, revision 1) homed in `workspaceId` on the chosen machine; `agentId` is fresh.
    public static func createEdition(_ settings: AgentPortableSettings, machineBindingId: String, workspaceId: String,
                                     snapshot: RemoteAgentEditorSnapshot, agentId: String = UUID().uuidString.lowercased()) throws -> AgentEdition {
        try AgentEdition(meta: meta(snapshot), agentId: agentId, revisionNo: 1, kind: .create, baseEditionId: "",
                         homeWorkspaceId: workspaceId.lowercased(), machineBindingId: machineBindingId, settings: settings)
    }

    /// The next revision of `view`, keeping its root's machine and home.
    public static func editEdition(_ settings: AgentPortableSettings, view: RemoteAgentView, snapshot: RemoteAgentEditorSnapshot) throws -> AgentEdition {
        guard let root = view.root, let current = view.current else { throw FreshCoreError("agent_not_on_machine") }
        let next = view.chain.next
        return try AgentEdition(meta: meta(snapshot), agentId: view.agentId, revisionNo: next.revisionNo, kind: .edit,
                                baseEditionId: next.baseEditionId, homeWorkspaceId: root.homeWorkspaceId,
                                machineBindingId: root.machineBindingId, settings: settings, templateVersion: current.templateVersion)
    }

    /// A passive snapshot of `source` (another workspace) stored in the target, as the next backup there. It keeps the
    /// source's home and machine and carries the applied settings when they are readable, else the requested ones.
    public static func backupEdition(of source: RemoteAgentView, target: RemoteAgentView?, targetSnapshot: RemoteAgentEditorSnapshot) throws -> AgentEdition {
        guard let root = source.root, let settings = (source.applied ?? source.requested) else { throw FreshCoreError("agent_not_on_machine") }
        let next = AgentDefinitions.nextEdition(head: target?.head)
        return try AgentEdition(meta: meta(targetSnapshot), agentId: source.agentId, revisionNo: next.revisionNo, kind: .backup,
                                baseEditionId: next.baseEditionId, homeWorkspaceId: root.homeWorkspaceId,
                                machineBindingId: settings.machineBindingId, settings: settings.settings,
                                templateVersion: settings.templateVersion)
    }

    /// Owner only: make this workspace the home of a backed-up agent, on the machine's binding here. The machine previews
    /// its own applied settings and switches only after its local owner approves.
    public static func promoteEdition(_ view: RemoteAgentView, machineBindingId: String, workspaceId: String,
                                      snapshot: RemoteAgentEditorSnapshot) throws -> AgentEdition {
        guard let head = view.head, head.kind == .backup else { throw FreshCoreError("invalid_backup") }
        let next = view.chain.next
        return try AgentEdition(meta: meta(snapshot), agentId: view.agentId, revisionNo: next.revisionNo, kind: .promote,
                                baseEditionId: next.baseEditionId, homeWorkspaceId: workspaceId.lowercased(),
                                machineBindingId: machineBindingId, settings: head.settings, templateVersion: head.templateVersion)
    }
}

/// Reads and writes for the editor in one workspace. Implemented over App Data on macOS; replaced by a fake in tests.
public protocol RemoteAgentEditorStore: Sendable {
    func rows() async throws -> AgentWorkspaceRows
    func insertEdition(_ edition: AgentEdition) async throws
    func insertGrant(granteeId: String) async throws
    func deleteGrant(rowId: String) async throws
    func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws
}

/// One workspace's editor session. Every save re-reads the rows, rebuilds the edition from the current head and checks it
/// before inserting, so a stale form never overwrites a newer revision.
public struct RemoteAgentEditorService: Sendable {
    public let workspaceId: String
    public let ownerActorId: String
    public let selfActorId: String
    let store: any RemoteAgentEditorStore
    let devices: @Sendable () async throws -> [(id: String, name: String, revoked: Bool, modelIds: [String]?)]

    public init(workspaceId: String, ownerActorId: String, selfActorId: String, store: any RemoteAgentEditorStore,
                devices: @escaping @Sendable () async throws -> [(id: String, name: String, revoked: Bool, modelIds: [String]?)]) {
        self.workspaceId = workspaceId.lowercased()
        self.ownerActorId = ownerActorId.lowercased()
        self.selfActorId = selfActorId.lowercased()
        self.store = store
        self.devices = devices
    }

    public var isOwner: Bool { ownerActorId == selfActorId }

    public func load() async throws -> RemoteAgentEditorSnapshot {
        let rows = try await store.rows()
        // Only the owner may list the device directory; a delegate sees the owner's offers.
        let devices = isOwner ? try await devices() : []
        return RemoteAgentEditorSnapshot.project(rows, ownerActorId: ownerActorId, selfActorId: selfActorId, devices: devices)
    }

    func checked(_ edition: AgentEdition, _ view: RemoteAgentView?, _ snapshot: RemoteAgentEditorSnapshot) async throws -> AgentEdition {
        if let problem = RemoteAgentEditor.writeProblem(edition, view: view, snapshot: snapshot) { throw FreshCoreError(problem) }
        try await store.insertEdition(edition)
        return edition
    }

    /// Create a new agent on a machine (also the semantic copy: a fresh `agent_id`, so a fresh identity on the machine).
    @discardableResult
    public func create(_ settings: AgentPortableSettings, machineBindingId: String) async throws -> AgentEdition {
        let snapshot = try await load()
        let edition = try RemoteAgentEditor.createEdition(settings, machineBindingId: machineBindingId, workspaceId: workspaceId, snapshot: snapshot)
        return try await checked(edition, nil, snapshot)
    }

    /// Save `settings` as the next revision. `expectedHeadId` is the head the person edited; if another save landed
    /// since, nothing is written and `conflict` is thrown so they review the current revision first.
    @discardableResult
    public func edit(_ agentId: String, settings: AgentPortableSettings, expectedHeadId: String) async throws -> AgentEdition {
        let snapshot = try await load()
        guard let view = snapshot.agent(agentId) else { throw FreshCoreError("agent_not_on_machine") }
        guard view.head?.id == expectedHeadId else { throw FreshCoreError("conflict") }
        return try await checked(try RemoteAgentEditor.editEdition(settings, view: view, snapshot: snapshot), view, snapshot)
    }

    /// Store or refresh a passive backup of `source` (read in its home) here.
    @discardableResult
    public func backup(_ source: RemoteAgentView) async throws -> AgentEdition {
        let snapshot = try await load()
        let target = snapshot.agent(source.agentId)
        return try await checked(try RemoteAgentEditor.backupEdition(of: source, target: target, targetSnapshot: snapshot), target, snapshot)
    }

    /// Owner only: make this workspace the agent's home on `machineBindingId`.
    @discardableResult
    public func promote(_ agentId: String, machineBindingId: String) async throws -> AgentEdition {
        let snapshot = try await load()
        guard let view = snapshot.agent(agentId) else { throw FreshCoreError("invalid_backup") }
        let edition = try RemoteAgentEditor.promoteEdition(view, machineBindingId: machineBindingId, workspaceId: workspaceId, snapshot: snapshot)
        return try await checked(edition, view, snapshot)
    }

    /// Owner only: an explicit read-and-write delegation to a current member, or its removal.
    public func setDelegate(_ granteeId: String, enabled: Bool) async throws {
        guard isOwner else { throw FreshCoreError("owner_only") }
        let grantee = granteeId.lowercased()
        let rows = try await store.rows()
        guard grantee != ownerActorId, rows.members.contains(grantee) else { throw FreshCoreError("not_member") }
        let existing = rows.grants.filter { $0.granteeId == grantee && $0.meta.creatorActorId == ownerActorId }
        if enabled {
            if existing.contains(where: { $0.canRead && $0.canWrite }) { return }
            try await store.insertGrant(granteeId: grantee)
        } else {
            for grant in existing { try await store.deleteGrant(rowId: grant.meta.id) }
        }
    }

    /// Owner only: offer (or withdraw) an enrolled machine for delegated drafting. Only the machine's existing offer row
    /// changes; its signed model list stays as the machine reported it.
    public func setOffered(_ bindingId: String, offered: Bool) async throws {
        let snapshot = try await load()
        guard snapshot.isOwner else { throw FreshCoreError("owner_only") }
        guard let current = snapshot.offers.first(where: { $0.bindingId == bindingId }), let rowId = current.meta?.id else {
            throw FreshCoreError("machine_not_reported")
        }
        if current.offered == offered { return }
        let next = try AgentMachineOffer(bindingId: current.bindingId, label: current.label, offered: offered,
                                         modelIds: current.modelIds, modelsReportedAt: current.modelsReportedAt)
        try await store.saveMachine(next, existingId: rowId)
    }
}

#if os(macOS)
extension TypedInboxRuntime {
    /// The storage 7 tables as the editor reads and writes them under this session's own signature. The only place the
    /// editor builds them, so a change in how members are read (local directory or live from NStack) stays here.
    public func remoteAgentEditorTables(ownerActorId: String) throws -> AgentWorkspaceTables {
        // Members are read live from NStack (fail closed), the same as the owner session on the host.
        try agentWorkspaceTables(ownerActorId: ownerActorId)
    }
}

extension AgentWorkspaceTables: RemoteAgentEditorStore {
    public func insertGrant(granteeId: String) async throws {
        let id = UUID().uuidString.lowercased()
        try await insert("agent_grants", id: id, fields: .object(["grantee_id": .string(granteeId.lowercased()),
                                                                   "can_read": .bool(true), "can_write": .bool(true)]))
    }

    public func deleteGrant(rowId: String) async throws {
        try await client.withTypedScope {
            try await verify()
            guard let row = try await tables.read("agent_grants", rowId) else { return }
            guard let version = row["row_version"]?.text ?? row["row_version"]?.number.map(String.init) else {
                throw FreshCoreError("agent_grant_invalid")
            }
            switch try await tables.write(TypedRowOp("agent_grants", rowId, "delete", version), mutationId: UUID().uuidString.lowercased()) {
            case .committed: return
            case let .conflict(code, _): throw FreshCoreError("agent_write_conflict" + (code.map { ":" + $0 } ?? ""))
            case let .failed(status, code): throw TypedInboxTablesError(status: status, code: code)
            }
        }
    }

    /// Phase 3, requester side: signs and stores a consent for exactly this assignment, unless an equal consent by the
    /// same author already exists (checked before signing). Returns whether a new consent was written.
    @discardableResult
    public func writeConsent(_ pins: RoutineTriggerConsent.Pins, ownerActorId: String, selfActorId: String,
                             sign: @Sendable (NostrEventTemplate) async throws -> NostrEvent) async throws -> Bool {
        let owner = ownerActorId.lowercased(), me = selfActorId.lowercased()
        if try await consents().contains(where: { $0.pins == pins && $0.meta.ownerId == owner && $0.meta.creatorActorId == me }) {
            return false
        }
        let recordId = UUID().uuidString.lowercased()
        let template = RoutineTriggerConsent.template(workspaceId: workspaceId, appNpub: appNpub, recordId: recordId, ownerId: owner, pins: pins)
        let proof = try await sign(template)
        try await insert("routine_trigger_consents", id: recordId,
                         fields: try RoutineTriggerConsent.rowFields(recordId: recordId, ownerId: owner, pins: pins, proof: proof))
        return true
    }
}
#endif
