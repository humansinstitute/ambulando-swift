#if os(macOS)
import Foundation

/// Storage 7 rows of one standard workspace, read and written by the Mac owner session under the owner's own signature
/// (read profile 7). Rows that fail their closed schema are skipped, never repaired. Nothing here signs for anyone else.
public struct AgentWorkspaceTables: AgentDefinitionStore {
    let client: TowerClient
    let tables: TypedInboxTables
    let workspaceId: String
    let appNpub: String
    let members: @Sendable () async throws -> Set<String>

    static let read = ["agent_grants", "agent_machines", "agent_editions", "agent_status"]

    init(client: TowerClient, workspaceId: String, appNpub: String, members: @escaping @Sendable () async throws -> Set<String>) {
        self.client = client
        self.workspaceId = workspaceId.lowercased()
        self.appNpub = appNpub
        tables = TypedInboxTables(client: client, workspaceId: workspaceId, appNpub: appNpub, profileVersion: 7, allowed: AgentsSchema.tables)
        self.members = members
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
              (try? CoreJSON.parse(response.body))?.verifiesTypedProfile(profile, storage: AgentsSchema.storage, required: AgentsSchema.tables) == true
        else { throw FreshCoreError("agents_profile_unavailable") }
    }

    public func rows() async throws -> AgentWorkspaceRows {
        try await client.withTypedScope {
            try await verify()
            let members = try await members()
            return AgentWorkspaceRows(editions: try await tables.rows("agent_editions").compactMap { try? AgentEdition(row: $0) },
                                      grants: try await tables.rows("agent_grants").compactMap { try? AgentGrant(row: $0) },
                                      machines: try await tables.rows("agent_machines").compactMap { try? AgentMachineOffer(row: $0) },
                                      statuses: try await tables.rows("agent_status").compactMap { try? AgentStatus(row: $0) },
                                      members: Set(members.map { $0.lowercased() }))
        }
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
    /// this session's signer; `members` returns the current member actor ids from the local directory.
    public func agentWorkspaceTables(ownerActorId: String, members: @escaping @Sendable () async throws -> Set<String>) throws -> AgentWorkspaceTables {
        var store = AgentWorkspaceTables(client: TowerClient(origin: try TowerOrigin(boundary.origin), transport: transport, signer: signer),
                                         workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, members: members)
        store.ownerHint = ownerActorId.lowercased()
        return store
    }
}
#endif
