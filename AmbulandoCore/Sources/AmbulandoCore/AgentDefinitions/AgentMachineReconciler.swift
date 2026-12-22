import Foundation

extension ChiefOfStaffAssignment {
    /// Use only after the canonical file, its provenance and channel ACL have been verified.
    func agentEditor(in workspace: String, members: [MemberRecord]) -> String? {
        guard workspaceId == workspace, let actor = assignedActorId, let npub = assignedNpub else { return nil }
        let matches = members.filter { $0.actorId.lowercased() == actor || $0.npub == npub }
        guard matches.count == 1, let member = matches.first, member.workspaceId == workspace,
              member.actorId.lowercased() == actor, member.npub == npub, member.kind?.lowercased() == "agent"
        else { return nil }
        return actor
    }
}

/// Storage 7 rows of one workspace as the owner reads them, plus live workspace membership and assignment.
public struct AgentWorkspaceRows: Sendable {
    static let retirementReason = "legacy_draft_retired"

    // A stale awaiting report can arrive after rejection. Only an exact owner retirement
    // survives that race. Any evidence of provisioning or another edition keeps the name reserved.
    private func legacyState(_ draft: AgentEdition, owner: String) -> Bool? {
        guard draft.kind == .create, draft.revisionNo == 1, draft.baseEditionId.isEmpty,
              draft.meta.ownerId == owner, draft.meta.creatorActorId != owner,
              editions.filter({ $0.agentId == draft.agentId }) == [draft] else { return nil }
        var retired = false
        for status in statuses where status.agentId == draft.agentId {
            guard status.meta?.ownerId == owner, status.meta?.creatorActorId == owner,
                  status.machineBindingId == draft.machineBindingId, status.requestedEditionId == draft.id,
                  status.requestedRevisionNo == draft.revisionNo, status.appliedEditionId.isEmpty,
                  status.appliedRevisionNo == 0, status.agentNpub.isEmpty else { return nil }
            if status.state == .awaitingLocalApproval { continue }
            guard status.state == .rejected, status.reason == Self.retirementReason else { return nil }
            retired = true
        }
        return retired
    }

    public func legacyDrafts(owner: String) -> [AgentEdition] {
        editions.filter { legacyState($0, owner: owner) == false }
    }

    func retired(_ draft: AgentEdition) -> Bool {
        legacyState(draft, owner: draft.meta.ownerId) == true
    }

    public func conflictsWithLegacyAgent(id: String, target: String, name: String) -> Bool {
        editions.contains { edition in
            edition.agentId == id || (edition.kind == .create && edition.machineBindingId == target &&
                edition.settings.name.caseInsensitiveCompare(name) == .orderedSame && !retired(edition))
        }
    }

    public var editions: [AgentEdition]
    public var grants: [AgentGrant]
    public var machines: [AgentMachineOffer]
    public var statuses: [AgentStatus]
    /// Resolved from the canonical assignment, never inferred from storage grants.
    public var chiefActorId: String?
    var agentEditors: Set<String> {
        guard let chiefActorId, members.contains(chiefActorId) else { return [] }
        return [chiefActorId]
    }
    public var members: Set<String>

    public init(editions: [AgentEdition] = [], grants: [AgentGrant] = [], machines: [AgentMachineOffer] = [],
                statuses: [AgentStatus] = [], members: Set<String> = [], chiefActorId: String? = nil) {
        self.editions = editions
        self.grants = grants
        self.machines = machines
        self.statuses = statuses
        self.members = members
        self.chiefActorId = chiefActorId
    }
}

/// App Data access for one workspace under the owner's own signature. The owner session never signs for anyone else.
public protocol AgentDefinitionStore: Sendable {
    func rows() async throws -> AgentWorkspaceRows
    func authorizationRows() async throws -> AgentWorkspaceRows
    func insertEdition(_ edition: AgentEdition) async throws
    func insertStatus(_ status: AgentStatus) async throws
    /// Inserts the owner's offer, or updates the existing row `existingId`.
    func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws
}

/// A local agent bound to a definition (`agent_id`), as reported by the Agents host.
public struct AgentHostBinding: Sendable, Equatable {
    public let localId: String
    public let definitionId: String
    public let homeWorkspaceId: String
    public let agentNpub: String
    public let templateVersion: String

    public init(localId: String, definitionId: String, homeWorkspaceId: String, agentNpub: String,
                templateVersion: String = AgentDefinitions.templateVersion) {
        self.localId = localId
        self.definitionId = definitionId
        self.homeWorkspaceId = homeWorkspaceId
        self.agentNpub = agentNpub
        self.templateVersion = templateVersion
    }
}

/// The Agents host on this machine, reached through the existing authenticated app↔helper control channel.
public protocol AgentMachineHost: Sendable {
    func bindings() async throws -> [AgentHostBinding]
    /// Harness-qualified identifiers this machine can use now (the same list it reports to NStack).
    func usableModels() async throws -> [String]
    /// Portable view of the settings currently in effect for a local agent.
    func currentSettings(localId: String) async throws -> AgentPortableSettings
    /// Idempotent by definition: the existing local creation from the template; identity generated locally.
    func provision(_ edition: AgentEdition) async throws -> AgentHostBinding
    /// Existing owner enrolment in the home workspace (membership, subscription, owner first in trusted authors).
    func enrol(_ binding: AgentHostBinding, workspaceId: String) async throws
    /// Applies settings through the existing provider, folder, internet and trusted-author operations. On failure the
    /// implementation restores `previous` before throwing, so the working revision stays in effect.
    func apply(_ settings: AgentPortableSettings, previous: AgentPortableSettings?, to binding: AgentHostBinding, workspaceId: String) async throws
    /// Explicit owner promotion: the local home moves to `workspaceId` (already enrolled there).
    func promote(_ binding: AgentHostBinding, workspaceId: String) async throws -> AgentHostBinding
    /// Binds an agent the machine already hosts to `definitionId`, persisted before anything is written remotely.
    func adopt(localId: String, definitionId: String, workspaceId: String) async throws -> AgentHostBinding
}

/// Local owner decisions on this machine for creation and promotion. `nil` means not decided yet; nothing changes meanwhile.
public protocol AgentLocalApproval: Sendable {
    func decision(for edition: AgentEdition, current: AgentPortableSettings?) async -> Bool?
}

/// Errors a host reports as a status reason. Anything else becomes `apply_failed`.
public struct AgentApplyFailure: Error, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// The owner session on the target Mac (unlocked as the workspace owner). Applies machine rules 1–4 and 6 of the
/// storage 7 contract for this machine's binding in one workspace. Safe to repeat; writes only changed outcomes.
public struct AgentMachineReconciler: Sendable {
    public enum Step: Equatable, Sendable {
        case skipped, current, waiting, rejected, blocked(String), provisioned, applied, adopted
    }

    public let workspaceId: String
    public let ownerActorId: String
    public let machineBindingId: String
    let store: any AgentDefinitionStore
    let host: any AgentMachineHost
    let approval: any AgentLocalApproval
    let signedManagement: Bool

    public init(workspaceId: String, ownerActorId: String, machineBindingId: String, store: any AgentDefinitionStore,
                host: any AgentMachineHost, approval: any AgentLocalApproval, signedManagement: Bool = false) {
        self.workspaceId = workspaceId.lowercased()
        self.ownerActorId = ownerActorId.lowercased()
        self.machineBindingId = machineBindingId.lowercased()
        self.store = store
        self.host = host
        self.signedManagement = signedManagement
        self.approval = approval
    }

    struct Pass {
        let rows: AgentWorkspaceRows
        let authority: (AgentEdition) -> AgentAuthority?
        let offered: Set<String>
        let bindings: [AgentHostBinding]
        let models: [String]
    }

    func pass() async throws -> Pass {
        let rows = try await store.authorizationRows()
        let delegates = rows.agentEditors
        let owner = ownerActorId
        return Pass(rows: rows,
                    authority: { AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: owner, delegates: delegates) },
                    offered: AgentDefinitions.offeredBindings(rows.machines, ownerActorId: owner),
                    bindings: try await host.bindings(), models: try await host.usableModels())
    }

    /// One pass over every agent with owner-scoped editions. Returns the step per agent id.
    @discardableResult
    public func reconcile() async throws -> [String: Step] {
        let pass = try await pass()
        var steps: [String: Step] = [:]
        let agents = Set(pass.rows.editions.filter { AgentDefinitions.inOwnerScope($0.meta, ownerActorId: ownerActorId) }.map(\.agentId))
        for agentId in agents.sorted() { steps[agentId] = try await reconcile(agentId, pass) }
        return steps
    }

    func reconcile(_ agentId: String, _ pass: Pass) async throws -> Step {
        let status = AgentDefinitions.currentStatus(pass.rows.statuses, ownerActorId: ownerActorId, agentId: agentId)
        let appliedId = status.flatMap { $0.machineBindingId == machineBindingId ? $0.appliedEditionId : nil } ?? ""
        let requested = AgentDefinitions.requestedEdition(pass.rows.editions, ownerActorId: ownerActorId, agentId: agentId,
                                                          authority: pass.authority, appliedEditionId: appliedId)
        guard let edition = requested.edition, edition.machineBindingId == machineBindingId else { return .skipped }
        if pass.rows.retired(edition) { return .rejected }
        let applied = pass.rows.editions.first { $0.id == appliedId }
        let bound = pass.bindings.first { $0.definitionId == agentId }
        // Once an agent's home moved elsewhere, this workspace's editions are passive here (only a promote acts).
        if let bound, bound.homeWorkspaceId != workspaceId, edition.kind != .promote { return .skipped }
        if edition.id == appliedId { return .current }

        func report(_ state: AgentStatus.State, _ reason: String = "", applied now: AgentEdition? = nil, npub: String? = nil) async throws {
            let next = AgentStatus(agentId: agentId, machineBindingId: machineBindingId, requested: edition, applied: now ?? applied,
                                   state: state, reason: reason, agentNpub: npub ?? bound?.agentNpub ?? status?.agentNpub ?? "")
            if let status, status.sameOutcome(next) { return }
            try await store.insertStatus(next)
        }
        // A local Decline is recorded in the owner-written status and holds for this exact edition, also after a restart or on
        // a Mac that lost its local decision: the owner is never asked again for the same request.
        let declined = status.map { $0.machineBindingId == machineBindingId && $0.requestedEditionId == edition.id
            && $0.state == .rejected && $0.reason == Self.rejectedLocally } ?? false
        if declined { return .rejected }
        // Approval or work on another agent can outlive the assignment or machine offer.
        func stillAuthorized() async throws -> Bool {
            guard pass.authority(edition) == .delegate else { return true }
            let fresh = try await store.authorizationRows()
            guard fresh.agentEditors.contains(edition.meta.creatorActorId) else { return false }
            return edition.kind != .create || AgentDefinitions.offeredBindings(fresh.machines, ownerActorId: ownerActorId)
                .contains(machineBindingId)
        }
        func ask(_ current: AgentPortableSettings?) async -> Bool? { await approval.decision(for: edition, current: current) }
        func block(_ reason: String) async throws -> Step {
            try await report(.blocked, reason)
            return .blocked(reason)
        }

        if let reason = AgentDefinitions.admission(edition, authority: pass.authority(edition), offeredBindings: pass.offered,
                                                   knownLocalAgent: bound != nil, baseline: requested.baseline) {
            return reason == "not_applicable" ? .skipped : try await block(reason)
        }
        // A private management signature is required for changes to an installed home.
        // Creation retains its existing approval and interrupted-provision recovery.
        if signedManagement && (edition.kind == .edit || edition.kind == .promote) {
            return try await block("signed_management_required")
        }
        if edition.kind == .create, requested.root?.homeWorkspaceId != workspaceId { return try await block("home_mismatch") }
        if edition.kind == .adopt {
            guard let bound else { return try await block("unknown_local_agent") }
            try await report(.applied, applied: edition, npub: bound.agentNpub)
            return .adopted
        }
        let harness = edition.settings.harness.rawValue
        guard pass.models.contains(where: { $0 == harness || $0.hasPrefix(harness + "/") }) else { return try await block("harness_unavailable") }
        guard AgentDefinitions.modelUsable(pass.models, harness: edition.settings.harness, modelId: edition.settings.modelId) else {
            return try await block("model_unavailable")
        }

        switch edition.kind {
        case .create where bound == nil:
            switch await ask(nil) {
            case nil:
                try await report(.awaitingLocalApproval)
                return .waiting
            case false?:
                try await report(.rejected, Self.rejectedLocally)
                return .rejected
            case true?:
                do {
                    guard try await stillAuthorized() else { return .skipped }
                    let made = try await host.provision(edition)
                    try await host.enrol(made, workspaceId: workspaceId)
                    try await host.apply(edition.settings, previous: nil, to: made, workspaceId: workspaceId)
                    try await verify(edition, made)
                    try await report(.provisioned, applied: edition, npub: made.agentNpub)
                    return .provisioned
                } catch { return try await block(Self.reason(error)) }
            }
        case .create, .edit:
            guard let bound else { return try await block("agent_not_on_machine") }
            do {
                let current = try await host.currentSettings(localId: bound.localId)
                guard try await stillAuthorized() else { return .skipped }
                // A create applied by no earlier pass (interrupted provision): finish the idempotent enrolment first.
                if applied == nil { try await host.enrol(bound, workspaceId: workspaceId) }
                try await host.apply(edition.settings, previous: current, to: bound, workspaceId: workspaceId)
                try await verify(edition, bound)
            } catch { return try await block(Self.reason(error)) }
            try await report(edition.kind == .create ? .provisioned : .applied, applied: edition)
            return edition.kind == .create ? .provisioned : .applied
        case .promote:
            guard let bound else { return try await block("agent_not_on_machine") }
            let current: AgentPortableSettings
            do { current = try await host.currentSettings(localId: bound.localId) } catch { return try await block(Self.reason(error)) }
            switch await ask(current) {
            case nil:
                try await report(.awaitingLocalApproval)
                return .waiting
            case false?:
                try await report(.rejected, Self.rejectedLocally)
                return .rejected
            case true?:
                do {
                    let moved = try await host.promote(bound, workspaceId: workspaceId)
                    try await host.apply(edition.settings, previous: current, to: moved, workspaceId: workspaceId)
                    try await verify(edition, moved)
                    try await report(.applied, applied: edition, npub: moved.agentNpub)
                    return .applied
                } catch { return try await block(Self.reason(error)) }
            }
        case .adopt, .backup:
            return .skipped
        }
    }

    static let rejectedLocally = "rejected_locally"

    /// What is reported as applied is what the machine now runs: the settings read back must have the same effect as the
    /// edition the owner saw in the approval preview, or the edition is not marked applied (`applied_mismatch`).
    func verify(_ edition: AgentEdition, _ binding: AgentHostBinding) async throws {
        guard try await host.currentSettings(localId: binding.localId).sameEffect(edition.settings) else {
            throw AgentApplyFailure("applied_mismatch")
        }
    }

    /// Row 18 preview: the portable settings this machine runs for a local agent now (no files, keys or secrets), and its
    /// current home. Recovery promotes exactly these.
    public func machineSettings(localId: String) async throws -> (settings: AgentPortableSettings, binding: AgentHostBinding) {
        guard let bound = try await host.bindings().first(where: { $0.localId == localId }) else {
            throw AgentApplyFailure("unknown_local_agent")
        }
        return (try await host.currentSettings(localId: localId), bound)
    }

    /// Row 18 recovery, owner session on the machine that hosts the agent: make this workspace its home from the machine's
    /// current portable settings, with or without a passive backup here. The promote continues this workspace's valid
    /// chain (after a backup, or revision 1 with no base) on this machine's binding here. `preview` is what the owner
    /// confirmed; if the machine's settings changed since, nothing is written (`settings_changed`). The local decision is
    /// the caller's; the next pass applies it through the same promote and read-back as any other.
    @discardableResult
    public func promoteFromMachine(localId: String, preview: AgentPortableSettings) async throws -> AgentEdition {
        let (settings, bound) = try await machineSettings(localId: localId)
        guard bound.homeWorkspaceId != workspaceId else { throw AgentApplyFailure("already_home") }
        guard settings.sameEffect(preview) else { throw AgentApplyFailure("settings_changed") }
        let rows = try await store.authorizationRows()
        let delegates = rows.agentEditors
        let owner = ownerActorId
        let requested = AgentDefinitions.requestedEdition(rows.editions, ownerActorId: owner, agentId: bound.definitionId, authority: {
            AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: owner, delegates: delegates)
        })
        if let edition = requested.edition {
            // A retry after a lost answer finds its own promote; any other root here is a different request.
            if edition.kind == .promote, edition.meta.creatorActorId == owner, edition.machineBindingId == machineBindingId,
               edition.settings.sameEffect(settings) { return edition }
            throw AgentApplyFailure("home_conflict")
        }
        let next = requested.next
        let edition = try AgentEdition(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: owner, creatorActorId: owner, createdAt: ""),
                                       agentId: bound.definitionId, revisionNo: next.revisionNo, kind: .promote,
                                       baseEditionId: next.baseEditionId, homeWorkspaceId: workspaceId, machineBindingId: machineBindingId,
                                       settings: settings, templateVersion: bound.templateVersion)
        try await store.insertEdition(edition)
        return edition
    }

    static func reason(_ error: Error) -> String { (error as? AgentApplyFailure)?.reason ?? "apply_failed" }

    /// Migration: an agent this machine already hosts joins remote configuration with no new identity, enrolment,
    /// `AGENTS.md` or file sync. The local binding is persisted first, so a retry reuses the same `agent_id` and its
    /// earlier adopt edition. Owner session only.
    @discardableResult
    public func adopt(localId: String) async throws -> AgentEdition {
        let existing = try await host.bindings().first { $0.localId == localId }
        if let existing, existing.homeWorkspaceId != workspaceId { throw AgentApplyFailure("home_elsewhere") }
        let bound: AgentHostBinding
        if let existing { bound = existing }
        else { bound = try await host.adopt(localId: localId, definitionId: UUID().uuidString.lowercased(), workspaceId: workspaceId) }
        let rows = try await store.authorizationRows()
        let mine = rows.editions.filter {
            $0.agentId == bound.definitionId && $0.kind == .adopt && $0.revisionNo == 1 && $0.baseEditionId.isEmpty
                && $0.meta.ownerId == ownerActorId && $0.meta.creatorActorId == ownerActorId
        }.sorted { $0.meta.createdAt != $1.meta.createdAt ? $0.meta.createdAt < $1.meta.createdAt : $0.id < $1.id }
        let edition: AgentEdition
        if let earlier = mine.first {
            edition = earlier
        } else {
            edition = try AgentEdition(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: ownerActorId, creatorActorId: ownerActorId, createdAt: ""),
                                       agentId: bound.definitionId, revisionNo: 1, kind: .adopt, baseEditionId: "",
                                       homeWorkspaceId: workspaceId, machineBindingId: machineBindingId,
                                       settings: try await host.currentSettings(localId: localId), templateVersion: bound.templateVersion)
            try await store.insertEdition(edition)
        }
        let status = AgentStatus(agentId: bound.definitionId, machineBindingId: machineBindingId, requested: edition, applied: edition,
                                 state: .applied, agentNpub: bound.agentNpub)
        let previous = AgentDefinitions.currentStatus(rows.statuses, ownerActorId: ownerActorId, agentId: bound.definitionId)
        if !(previous?.sameOutcome(status) ?? false) { try await store.insertStatus(status) }
        return edition
    }

    /// The newest offer the owner wrote for this binding, if any.
    public func currentOffer() async throws -> AgentMachineOffer? {
        try await store.rows().machines.filter { $0.bindingId == machineBindingId && $0.meta?.ownerId == ownerActorId
            && $0.meta?.creatorActorId == ownerActorId }.sorted { AgentDefinitions.newest($0.meta!, $1.meta!) }.first
    }

    /// Owner choice on this machine: offer (or withdraw) this binding for delegated drafting (D1). Keeps the reported model
    /// list; needs the machine's own offer row first (written by `syncOffer` after its signed model report).
    public func setOffered(_ offered: Bool) async throws {
        guard let current = try await currentOffer() else { throw AgentApplyFailure("machine_not_reported") }
        if current.offered == offered { return }
        try await store.saveMachine(try AgentMachineOffer(bindingId: current.bindingId, label: current.label, offered: offered,
                                                          modelIds: current.modelIds, modelsReportedAt: current.modelsReportedAt),
                                    existingId: current.meta?.id)
    }

    /// Machine rule 6: keeps this binding's owner offer in step with the machine's signed `model_ids`, writing only on change.
    /// `offered` nil keeps the owner's earlier choice (default: not offered).
    public func syncOffer(label: String, offered: Bool?, modelIds: [String], modelsReportedAt: String) async throws {
        let current = try await currentOffer()
        let next = try AgentMachineOffer(bindingId: machineBindingId, label: label, offered: offered ?? current?.offered ?? false,
                                         modelIds: modelIds, modelsReportedAt: modelsReportedAt)
        if let current, current.samePayload(next) {
            // Republish the signed timestamp at the model report cadence, even with unchanged models.
            func date(_ value: String) -> Date? {
                let parser = ISO8601DateFormatter()
                if let date = parser.date(from: value) { return date }
                parser.formatOptions.insert(.withFractionalSeconds)
                return parser.date(from: value)
            }
            guard let fresh = date(modelsReportedAt),
                  date(current.modelsReportedAt).map({ fresh.timeIntervalSince($0) >= 600 }) ?? true else { return }
        }
        try await store.saveMachine(next, existingId: current?.meta?.id)
    }
}

extension AgentDefinitionStore {
    public func authorizationRows() async throws -> AgentWorkspaceRows { try await rows() }
}
