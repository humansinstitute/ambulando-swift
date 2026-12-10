import Foundation

/// What the workspace owner's app needs to enrol this Mac's local agent (identified only by its public key).
public struct LocalAgentWorkspaceTarget: Sendable, Equatable {
    public let origin: String
    public let workspaceId: String
    public let appNpub: String
    public let ownerNpub: String
    public let humanNpub: String
}

extension WorkspaceSync {
    /// Adds the Mac-hosted local agent's public key to the workspace as an `agent` member through the generic authority-change
    /// route (the same operation the Autopilot agent setup uses). It is a no-op when that key is already an agent member. Only
    /// the workspace owner may do this; any other signer is refused by the server and reported as `agent_workspace_membership_required`.
    public func addLocalAgentMember(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard NostrKeys.isValidNpub(agentNpub) else { throw FreshCoreError("local_agent_npub_invalid") }
        guard let services = api(origin: try TowerOrigin(connection.origin)).client.coreServices else { throw FreshCoreError("fresh_operation_unsupported") }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        let app = services.app
        try await app.requireBoundary()
        let directory = try await app.authority()
        let target = LocalAgentWorkspaceTarget(origin: app.boundary.origin, workspaceId: app.boundary.workspaceId, appNpub: app.boundary.appNpub,
                                               ownerNpub: workspace.ownerNpub ?? connection.signerNpub, humanNpub: app.boundary.signerNpub)
        let members = directory["members"]?.values ?? []
        if let existing = members.first(where: { $0["npub"]?.text == agentNpub }) {
            guard existing["kind"]?.text == "agent" else { throw FreshCoreError("local_agent_npub_is_not_an_agent_member") }
            return target
        }
        guard workspace.ownerNpub == app.boundary.signerNpub, let revision = directory["revision"] else { throw FreshCoreError("agent_workspace_membership_required", status: 403) }
        let mutation = CoreApplicationMutations.transactionId("local-agent-member:" + agentNpub, boundary: app.boundary)
        let body: CoreJSON = .object(["client_mutation_id": .string(mutation), "expected_revision": revision,
                                      "ops": .array([.object(["kind": .string("add_member"), "npub": .string(agentNpub), "actor_kind": .string("agent")])])])
        _ = try await app.backend.send(method: "POST", path: "/api/v5/workspaces/\(app.boundary.workspaceId)/authority-change", rawBody: try body.canonicalData())
        return target
    }
}
