#if os(macOS)
import Foundation

/// Storage 7 rows of one standard workspace, read and written by the Mac owner session under the owner's own signature
/// (read profile 7). Rows that fail their closed schema are skipped, never repaired. Nothing here signs for anyone else.
public struct AgentWorkspaceTables: AgentDefinitionStore {
    let client: TowerClient
    let tables: TypedInboxTables
    let workspaceId: String
    let appNpub: String
    /// Current workspace members, read live from NStack (never the local replica): authority fails closed on error.
    let members: @Sendable () async throws -> [MemberRecord]

    static let read = ["agent_grants", "agent_machines", "agent_editions", "agent_status"]

    init(client: TowerClient, workspaceId: String, appNpub: String, members: (@Sendable () async throws -> [MemberRecord])? = nil) {
        self.client = client
        self.workspaceId = workspaceId.lowercased()
        self.appNpub = appNpub
        tables = TypedInboxTables(client: client, workspaceId: workspaceId, appNpub: appNpub, profileVersion: 7, allowed: AgentsSchema.tables)
        let (workspace, app) = (self.workspaceId, appNpub)
        self.members = members ?? {
            let live = try await TowerAPI(client: client).members(workspaceId: workspace, appNpub: app)
            guard live.allSatisfy({ $0.workspaceId == workspace }) else { throw FreshCoreError("members_unavailable") }
            return live
        }
    }

    /// Live member actor ids (lowercased), for `ownerDelegates`.
    public func memberActorIds() async throws -> Set<String> { Set(try await members().map { $0.actorId.lowercased() }) }

    /// Live member npubs, for instructors at apply time.
    public func memberNpubs() async throws -> Set<String> { Set(try await members().map(\.npub)) }

    /// Only what consent authority needs (owner grants and live members), so a failing edition, status or offer read never
    /// holds back trigger consents.
    public func delegation() async throws -> (grants: [AgentGrant], members: Set<String>) {
        try await client.withTypedScope {
            try await verify()
            let grants = try await tables.rows("agent_grants").compactMap { try? AgentGrant(row: $0) }
            return (grants, try await memberActorIds())
        }
    }

    /// Standard (non-E1, non-sync-encrypted) workspace with exactly the reviewed storage 7 installed and verified.
    func verify() async throws {
        let state = try await client.exchange(method: "GET", path: "/api/v4/flightdeck-pg/workspaces/\(workspaceId)/encryption/state",
                                              appNpub: nil, jsonBody: nil)
        guard state.status == 200, let info = try? CoreJSON.parse(state.body), info["workspace_id"]?.text == workspaceId,
              info["mode"]?.text == "standard" else { throw FreshCoreError("standard_workspace_required") }
        let response = try await client.exchange(method: "GET", path: tables.base + "/capabilities", appNpub: nil, jsonBody: nil,
                                                 appDataManifestVersion: "7")
        guard response.status == 200, let profile = AgentsSchema.profile,
              let caps = try? CoreJSON.parse(response.body), [AgentsSchema.storage, StepSchema.storage, RemoteReview.storage].contains(where: { caps.verifiesTypedProfile(profile, storage: $0, required: AgentsSchema.tables) })
        else { throw FreshCoreError("agents_profile_unavailable") }
    }

    var viewerNpub: String?

    private func currentChief(_ live: [MemberRecord]) async -> String? {
        guard let viewerNpub, live.contains(where: { $0.kind?.lowercased() == "agent" }),
              let ownerHint, let owner = live.first(where: { $0.actorId.lowercased() == ownerHint }),
              owner.workspaceId == workspaceId, NostrKeys.isValidNpub(owner.npub) else { return nil }
        let service = ChiefOfStaffService(api: TowerAPI(client: client), workspace: workspaceId,
                                          ownerNpub: owner.npub, appNpub: appNpub, viewerNpub: viewerNpub)
        guard case let .ready(_, _, _, assignment) = try? await service.readAssignment(verifyAcl: true) else { return nil }
        return assignment.agentEditor(in: workspaceId, members: live)
    }

    public func rows() async throws -> AgentWorkspaceRows {
        try await rows(strictHistory: false)
    }

    public func rows(strictHistory: Bool) async throws -> AgentWorkspaceRows {
        let live = try await members()
        let members = Set(live.map { $0.actorId.lowercased() })
        var rows = try await client.withTypedScope {
            try await verify()
            let editions = try await tables.rows("agent_editions")
            let statuses = try await tables.rows("agent_status")
            return AgentWorkspaceRows(editions: try editions.compactMap {
                                          if strictHistory { return try AgentEdition(row: $0) }
                                          return try? AgentEdition(row: $0)
                                      },
                                      grants: try await tables.rows("agent_grants").compactMap { try? AgentGrant(row: $0) },
                                      machines: try await tables.rows("agent_machines").compactMap { try? AgentMachineOffer(row: $0) },
                                      statuses: try statuses.compactMap {
                                          if strictHistory { return try AgentStatus(row: $0) }
                                          return try? AgentStatus(row: $0)
                                      },
                                      members: members)
        }
        rows.chiefActorId = await currentChief(live)
        return rows
    }

    /// Phase 3: trigger consents whose signed envelope verifies again here. Malformed or forged rows are skipped.
    public func consents() async throws -> [RoutineTriggerConsent] {
        try await client.withTypedScope {
            try await verify()
            return try await tables.rows("routine_trigger_consents").compactMap {
                try? RoutineTriggerConsent(row: $0, workspaceId: workspaceId, appNpub: appNpub)
            }
        }
    }

    static func data(_ fields: CoreJSON) -> CoreJSON {
        var f = fields.fields ?? [:]
        f["id"] = nil
        return .object(f)
    }

    /// Inserts one immutable row; a replay of the same row (lost answer) is accepted, anything else is not.
    func insert(_ table: String, id: String, fields: CoreJSON) async throws {
        try await client.withTypedScope {
            try await verify()
            let data = Self.data(fields)
            switch try await tables.write(TypedRowOp(table, id, "insert", "0", data), mutationId: id) {
            case .committed: return
            case let .conflict(_, current?) where data.fields?.allSatisfy({ current[$0.key] == $0.value }) == true: return
            case let .conflict(code, _): throw FreshCoreError("agent_write_conflict" + (code.map { ":" + $0 } ?? ""))
            case let .failed(status, code): throw TypedInboxTablesError(status: status, code: code)
            }
        }
    }

    public func insertEdition(_ edition: AgentEdition) async throws {
        try await insert("agent_editions", id: edition.id, fields: edition.rowFields)
    }

    public func retireLegacyDraft(_ draft: AgentEdition) async throws {
        let stale = FreshCoreError("legacy_draft_changed")
        guard let owner = ownerHint, owner == draft.meta.ownerId, draft.homeWorkspaceId == workspaceId,
              let viewerNpub, try await members().contains(where: {
                  $0.actorId.lowercased() == owner && $0.npub == viewerNpub && $0.workspaceId == workspaceId
              }) else { throw stale }
        let status = AgentStatus(agentId: draft.agentId, machineBindingId: draft.machineBindingId,
                                 requested: draft, applied: nil, state: .rejected,
                                 reason: AgentWorkspaceRows.retirementReason)
        let id = CoreCanonicalIds.deterministicNameUUID("legacy-retirement|\(workspaceId)|\(owner)|\(draft.id)")
        let fresh = try await legacyHistory()
        guard fresh.legacyDrafts(owner: owner).contains(draft) else { throw stale }
        try Task.checkCancellation()
        try await insert("agent_status", id: id, fields: status.rowFields(id: id, ownerId: owner))
        guard try await legacyHistory().retired(draft) else { throw stale }
    }

    // Never infer absence from a lossy decode when deciding whether an identity is unused.
    func legacyHistory() async throws -> AgentWorkspaceRows {
        try await client.withTypedScope {
            try await verify()
            return AgentWorkspaceRows(
                editions: try await tables.rows("agent_editions").map { try AgentEdition(row: $0) },
                statuses: try await tables.rows("agent_status").map { try AgentStatus(row: $0) })
        }
    }

    public func insertStatus(_ status: AgentStatus) async throws {
        guard let owner = ownerHint else { throw FreshCoreError("agent_owner_unknown") }
        let id = UUID().uuidString.lowercased()
        try await insert("agent_status", id: id, fields: status.rowFields(id: id, ownerId: owner))
    }

    /// The owner actor id the session writes under (set by the owner session before writing).
    var ownerHint: String?

    public func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws {
        guard let owner = ownerHint else { throw FreshCoreError("agent_owner_unknown") }
        guard let existingId else {
            let id = UUID().uuidString.lowercased()
            try await insert("agent_machines", id: id, fields: .object(["owner_id": .string(owner), "binding_id": .string(offer.bindingId),
                                                                         "payload": offer.payload]))
            return
        }
        try await client.withTypedScope {
            try await verify()
            guard let row = try await tables.read("agent_machines", existingId),
                  let version = row["row_version"]?.text ?? row["row_version"]?.number.map(String.init) else {
                throw FreshCoreError("agent_machine_missing")
            }
            switch try await tables.write(TypedRowOp("agent_machines", existingId, "update", version, .object(["payload": offer.payload])),
                                          mutationId: UUID().uuidString.lowercased()) {
            case .committed: return
            case let .conflict(code, _): throw FreshCoreError("agent_write_conflict" + (code.map { ":" + $0 } ?? ""))
            case let .failed(status, code): throw TypedInboxTablesError(status: status, code: code)
            }
        }
    }
}

extension TypedInboxRuntime {
    /// The storage 7 store of this workspace for the owner session. `ownerActorId` is the workspace owner, which is also
    /// this session's signer. Members are read live from NStack unless a test injects them.
    public func agentWorkspaceTables(ownerActorId: String, members: (@Sendable () async throws -> [MemberRecord])? = nil) throws -> AgentWorkspaceTables {
        var store = AgentWorkspaceTables(client: TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer),
                                         workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, members: members)
        store.viewerNpub = boundary.signerNpub
        store.ownerHint = ownerActorId.lowercased()
        return store
    }
}
#endif
