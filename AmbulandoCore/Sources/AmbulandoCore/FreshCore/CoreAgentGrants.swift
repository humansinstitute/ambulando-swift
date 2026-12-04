import Foundation

struct CoreAgentGrants: Sendable {
    let services: CoreNativeServices
    func set(roster: String, enabled: Bool, expected: Int64, mutation: String, knownGrantee: String? = nil) async throws -> CoreJSON {
        let app = services.app, operations = CoreNativeOperations(app: services.app, store: services.store)
        guard expected >= 0 else { throw FreshCoreError("invalid_producer_grant_version") }
        let logical: CoreJSON = .object(["roster": .string(roster), "enabled": .bool(enabled), "expected": .integer(expected), "grantee": knownGrantee.map(CoreJSON.string) ?? .null])
        let result = try await operations.mutations.transact(intentId: mutation, input: logical) {
            let directory = try await app.authority(), recipient = try app.actor(directory)
            let row = try await app.read(table: "workspace_agents", key: roster)
            let grantee: String
            if enabled { grantee = try await CoreAgents(services: services).binding(row, graph: app.graph(), authority: directory).runtimeActor }
            else if let knownGrantee { grantee = try CoreValidation.uuid(knownGrantee) }
            else {
                guard let actor = directory["members"]?.values?.first(where: { $0["npub"] == row.row["agent_npub"] })?["actor_id"]?.text else { throw FreshCoreError("agent_workspace_membership_required") }; grantee = actor
            }
            guard !enabled || grantee != recipient else { throw FreshCoreError("self_producer_grant_forbidden", status: 400) }
            let rows = try await app.queryRows(table: "notification_producer_grants", column: "grantee_actor_id", equals: .string(grantee))
            guard rows.count <= 1, (rows.first?.row["row_version"]?.text ?? "0") == String(expected) else { throw FreshCoreError("producer_grant_conflict", status: 409) }
            if let existing = rows.first { return [.object(["kind": .string("row_update"), "table": .string("notification_producer_grants"), "key": .string(existing.id), "expected_row_version": .string(String(expected)), "data": .object(["can_read": .bool(enabled), "can_write": .bool(enabled)])])] }
            let id = CoreCanonicalIds.notificationName("ambulando:fresh-notification:grant:\(app.boundary.workspaceId):\(recipient):\(grantee)")
            return [try operations.insert("notification_producer_grants", id: id, data: ["grantee_actor_id": .string(grantee), "can_read": .bool(enabled), "can_write": .bool(enabled)])]
        }
        if enabled { try await CoreNotifications(services: services).initialize() }
        guard let row = result["results"]?.values?.first(where: { $0["table"]?.text == "notification_producer_grants" })?["row"] else { throw FreshCoreError("producer_grant_unconfirmed") }
        return row
    }
}

extension WorkspaceSync {
    public func setFreshInboxProducer(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, agent: WorkspaceAgentRecord, enabled: Bool) async throws {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard agent.workspaceId == workspace.id, let services = api(origin: try TowerOrigin(connection.origin)).client.coreServices else { throw FreshCoreError("native_request_boundary_mismatch") }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        let fields = try CoreJSON.parse(agent.raw)
        guard let expected = fields["inbox_grant_row_version"]?.number else { throw FreshCoreError("producer_grant_review_required") }
        let mutation = UUID().uuidString.lowercased()
        _ = try await engine.perform("core-producer-grant:" + agent.id, priority: .user) {
            try await CoreAgentGrants(services: services).set(roster: agent.id, enabled: enabled, expected: expected, mutation: mutation, knownGrantee: fields["inbox_grantee_actor_id"]?.text)
        }
        await refreshAgents(connection, workspace, channelIds: [], force: true)
    }
}
