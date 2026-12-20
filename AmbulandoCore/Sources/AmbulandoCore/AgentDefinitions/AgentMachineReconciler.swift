import Foundation

/// Rows of one channel of the home (or backup) workspace, read by the target machine's owner session.
public struct AgentChannelRows: Sendable {
    public var editions: [AgentEdition]
    public var delegations: [AgentDelegation]
    public var statuses: [AgentStatus]

    public init(editions: [AgentEdition], delegations: [AgentDelegation], statuses: [AgentStatus]) {
        self.editions = editions
        self.delegations = delegations
        self.statuses = statuses
    }
}

/// App Data access for one workspace channel, under the owner's own authority.
public protocol AgentDefinitionStore: Sendable {
    func rows(channelId: String) async throws -> AgentChannelRows
    func insertStatus(_ status: AgentStatus, channelId: String) async throws
}

/// A local agent bound to a definition (`agent_id`), as reported by the Agents host.
public struct AgentHostBinding: Sendable, Equatable {
    public let localId: String
    public let definitionId: String
    public let homeWorkspaceId: String
    public let agentNpub: String

    public init(localId: String, definitionId: String, homeWorkspaceId: String, agentNpub: String) {
        self.localId = localId
        self.definitionId = definitionId
        self.homeWorkspaceId = homeWorkspaceId
        self.agentNpub = agentNpub
    }
}

/// The Agents host on this machine, reached through the existing authenticated app↔helper control channel.
public protocol AgentMachineHost: Sendable {
    func bindings() async throws -> [AgentHostBinding]
    func usableModels() async throws -> Set<String>
    func availableHarnesses() async throws -> Set<AgentHarness>
    /// Portable view of the settings currently in effect for a local agent.
    func currentSettings(localId: String) async throws -> AgentPortableSettings
    /// Idempotent by definition: the existing local creation from the template, identity generated locally.
    func provision(_ edition: AgentEdition) async throws -> AgentHostBinding
    /// Existing owner enrolment in the home workspace (initial membership, subscription, owner first in trusted authors).
    func enrol(_ binding: AgentHostBinding, workspaceId: String) async throws
    /// Applies settings through the existing provider, folder, internet and trusted-author operations. On failure the
    /// implementation restores `previous` before throwing, so the working revision stays in effect.
    func apply(_ settings: AgentPortableSettings, previous: AgentPortableSettings?, to binding: AgentHostBinding, workspaceId: String) async throws
    /// Explicit owner promotion: the machine's home pointer moves to `workspaceId` (already enrolled).
    func promote(_ binding: AgentHostBinding, workspaceId: String) async throws -> AgentHostBinding
}

/// Local owner decisions for new agents on this machine. `nil` means not decided yet; nothing is created meanwhile.
public protocol AgentLocalApproval: Sendable {
    func decision(for edition: AgentEdition) async -> Bool?
}

/// Errors a host reports as a status reason. Anything else becomes `apply_failed`.
public struct AgentApplyFailure: Error, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// Runs on the target machine's Mac app while unlocked as the workspace owner. One pass per channel; safe to repeat.
public struct AgentMachineReconciler: Sendable {
    public let workspaceId: String
    public let ownerActorId: String
    public let machineBindingId: String
    let store: any AgentDefinitionStore
    let host: any AgentMachineHost
    let approval: any AgentLocalApproval

    public init(workspaceId: String, ownerActorId: String, machineBindingId: String, store: any AgentDefinitionStore,
                host: any AgentMachineHost, approval: any AgentLocalApproval) {
        self.workspaceId = workspaceId
        self.ownerActorId = ownerActorId
        self.machineBindingId = machineBindingId
        self.store = store
        self.host = host
        self.approval = approval
    }

    /// Returns the steps taken, for diagnostics and tests.
    @discardableResult
    public func reconcile(channelId: String) async throws -> [AgentMachineStep] {
        let rows = try await store.rows(channelId: channelId)
        let views = AgentDefinitions.resolve(editions: rows.editions, delegations: rows.delegations, statuses: rows.statuses,
                                             ownerActorId: ownerActorId, workspaceId: workspaceId)
        let bindings = try await host.bindings()
        let models = try await host.usableModels()
        let harnesses = try await host.availableHarnesses()
        var taken: [AgentMachineStep] = []
        for view in views {
            let bound = bindings.first { $0.definitionId == view.agentId }
            var local: AgentLocalState?
            if let bound {
                let mine = view.status.flatMap { $0.machineBindingId == machineBindingId && [.applied, .provisioned].contains($0.state) ? $0 : nil }
                local = AgentLocalState(homeWorkspaceId: bound.homeWorkspaceId, current: try await host.currentSettings(localId: bound.localId),
                                        appliedEditionId: mine?.appliedEditionId, appliedRevisionNo: mine?.appliedRevisionNo,
                                        agentNpub: bound.agentNpub)
            }
            let step = AgentDefinitions.nextStep(view, machineBindingId: machineBindingId, workspaceId: workspaceId, local: local,
                                                 usableModels: models, availableHarnesses: harnesses)
            taken.append(step)
            try await perform(step, view: view, bound: bound, local: local, channelId: channelId)
        }
        return taken
    }

    private func perform(_ step: AgentMachineStep, view: AgentDefinitionView, bound: AgentHostBinding?,
                         local: AgentLocalState?, channelId: String) async throws {
        switch step {
        case .none:
            return
        case let .block(edition, reason):
            try await report(view, edition, state: .blocked, reason: reason, local: local, npub: bound?.agentNpub, channelId: channelId)
        case let .awaitLocalApproval(edition):
            switch await approval.decision(for: edition) {
            case nil:
                try await report(view, edition, state: .awaitingLocalApproval, reason: "", local: nil, npub: nil, channelId: channelId)
            case false?:
                try await report(view, edition, state: .rejected, reason: "rejected_locally", local: nil, npub: nil, channelId: channelId)
            case true?:
                let binding: AgentHostBinding
                do {
                    binding = try await host.provision(edition)
                    try await host.enrol(binding, workspaceId: workspaceId)
                    try await host.apply(edition.settings, previous: nil, to: binding, workspaceId: workspaceId)
                } catch {
                    try await report(view, edition, state: .blocked, reason: Self.reason(error), local: nil,
                                     npub: nil, channelId: channelId)
                    return
                }
                try await report(view, edition, state: .provisioned, reason: "", applied: edition, npub: binding.agentNpub, channelId: channelId)
            }
        case let .apply(edition):
            guard let bound else { return }
            do {
                // Nothing applied yet from this machine: an interrupted provision or an adopted existing agent. Enrolment is
                // idempotent, so finish it before applying.
                if local?.appliedEditionId == nil { try await host.enrol(bound, workspaceId: workspaceId) }
                try await host.apply(edition.settings, previous: local?.current, to: bound, workspaceId: workspaceId)
            } catch {
                try await report(view, edition, state: .blocked, reason: Self.reason(error), local: local, npub: bound.agentNpub, channelId: channelId)
                return
            }
            try await report(view, edition, state: .applied, reason: "", applied: edition, npub: bound.agentNpub, channelId: channelId)
        case let .promote(edition):
            guard let bound else { return }
            do {
                let promoted = try await host.promote(bound, workspaceId: workspaceId)
                try await host.apply(edition.settings, previous: local?.current, to: promoted, workspaceId: workspaceId)
            } catch {
                try await report(view, edition, state: .blocked, reason: Self.reason(error), local: local, npub: bound.agentNpub, channelId: channelId)
                return
            }
            try await report(view, edition, state: .applied, reason: "", applied: edition, npub: bound.agentNpub, channelId: channelId)
        }
    }

    static func reason(_ error: Error) -> String {
        (error as? AgentApplyFailure)?.reason ?? "apply_failed"
    }

    private func report(_ view: AgentDefinitionView, _ edition: AgentEdition, state: AgentStatus.State, reason: String,
                        local: AgentLocalState?, npub: String?, channelId: String) async throws {
        let applied = local.flatMap { l in l.appliedEditionId.map { ($0, l.appliedRevisionNo ?? 0) } }
        try await write(view, edition, state: state, reason: reason, appliedId: applied?.0, appliedNo: applied?.1, npub: npub, channelId: channelId)
    }

    private func report(_ view: AgentDefinitionView, _ edition: AgentEdition, state: AgentStatus.State, reason: String,
                        applied: AgentEdition, npub: String, channelId: String) async throws {
        try await write(view, edition, state: state, reason: reason, appliedId: applied.id, appliedNo: applied.revisionNo, npub: npub, channelId: channelId)
    }

    private func write(_ view: AgentDefinitionView, _ edition: AgentEdition, state: AgentStatus.State, reason: String,
                       appliedId: String?, appliedNo: Int64?, npub: String?, channelId: String) async throws {
        let status = try AgentStatus(agentId: view.agentId, machineBindingId: machineBindingId, requestedEditionId: edition.id,
                                     requestedRevisionNo: edition.revisionNo, appliedEditionId: appliedId, appliedRevisionNo: appliedNo,
                                     state: state, reason: String(reason.prefix(500)), agentNpub: npub)
        if let previous = view.status, previous.sameOutcome(status) { return }
        try await store.insertStatus(status, channelId: channelId)
    }
}
