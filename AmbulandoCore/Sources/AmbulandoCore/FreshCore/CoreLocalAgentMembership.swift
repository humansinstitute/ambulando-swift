import Foundation

/// What the workspace owner's app needs to enrol this Mac's local agent (identified only by its public key).
public struct LocalAgentWorkspaceTarget: Sendable, Equatable {
    public let origin: String
    public let workspaceId: String
    public let appNpub: String
    public let ownerNpub: String
    public let humanNpub: String
    public var encrypted = false
}

extension WorkspaceSync {
    /// Adds the Mac-hosted local agent's public key to the workspace as an `agent` member through the generic authority-change
    /// route (the same operation the Autopilot agent setup uses). It is a no-op when that key is already an agent member. Only
    /// the workspace owner may do this; any other signer is refused by the server and reported as `agent_workspace_membership_required`.
    public func addLocalAgentMember(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        try await identity.requireSigner(npub: connection.signerNpub)
        guard NostrKeys.isValidNpub(agentNpub) else { throw FreshCoreError("local_agent_npub_invalid") }
        let origin = try TowerOrigin(connection.origin)
        let client = api(origin: origin).client
        guard let services = client.coreServices else {
            if coreApplication != nil { throw FreshCoreError("native_request_boundary_mismatch") }
            return try await addTypedLocalAgentMember(connection, workspace, agentNpub: agentNpub, origin: origin)
        }
        try services.require(workspace: workspace.id, app: workspace.appNpub)
        let app = services.app
        try await app.requireBoundary()
        let directory = try await app.authority()
        let target = LocalAgentWorkspaceTarget(origin: app.boundary.origin, workspaceId: app.boundary.workspaceId, appNpub: app.boundary.appNpub,
                                               ownerNpub: workspace.ownerNpub ?? connection.signerNpub, humanNpub: app.boundary.signerNpub)
        let members = directory["members"]?.values ?? []
        if let existing = members.first(where: { $0["npub"]?.text == agentNpub }) {
            guard existing["kind"]?.text == "agent" || (existing["kind"]?.text == "human" && existing["role"]?.text == "agent") else { throw FreshCoreError("local_agent_npub_is_not_an_agent_member") }
            return target
        }
        guard workspace.ownerNpub == app.boundary.signerNpub, let revision = directory["revision"] else { throw FreshCoreError("agent_workspace_membership_required", status: 403) }
        let mutation = CoreApplicationMutations.transactionId("local-agent-member:" + agentNpub, boundary: app.boundary)
        let body: CoreJSON = .object(["client_mutation_id": .string(mutation), "expected_revision": revision,
                                      "ops": .array([.object(["kind": .string("add_member"), "npub": .string(agentNpub), "actor_kind": .string("agent")])])])
        _ = try await app.backend.send(method: "POST", path: "/api/v5/workspaces/\(app.boundary.workspaceId)/authority-change", rawBody: try body.canonicalData())
        return target
    }

    private func addTypedLocalAgentMember(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, agentNpub: String,
                                          origin: TowerOrigin) async throws -> LocalAgentWorkspaceTarget {
        if let boundary, try boundary != WorkspaceBoundary(connection: connection, workspace: workspace) {
            throw FreshCoreError("native_request_boundary_mismatch")
        }
        let signer = BoundSigner(inner: identity, expectedHex: NostrKeys.publicKeyHex(npub: connection.signerNpub) ?? "")
        let client = TowerClient(origin: origin, transport: transport, signer: signer)
        let path = try TowerAPI.base(workspace.id) + "/members"
        let directory = try await client.request(path: path, appNpub: workspace.appNpub)
        let payload = try JSONDecoder().decode(CoreJSON.self, from: directory)
        guard let members = payload["members"]?.values,
              payload["next_cursor"]?.text == nil, payload["has_more"] != .bool(true) else {
            throw TowerError.malformed("local agent member directory")
        }
        if let row = members.first(where: { $0["actor"]?["npub"]?.text == agentNpub }) {
            let kind = row["actor"]?["kind"]?.text
            guard kind == "agent" || (kind == "human" && row["membership"]?["role"]?.text == "agent") else { throw FreshCoreError("local_agent_npub_is_not_an_agent_member") }
        } else {
            guard workspace.ownerNpub == connection.signerNpub else {
                throw FreshCoreError("agent_workspace_membership_required", status: 403)
            }
            let body: CoreJSON = .object(["member_npub": .string(agentNpub), "role": .string("member"), "kind": .string("agent")])
            let result = try await client.request(method: "POST", path: path, appNpub: workspace.appNpub, jsonBody: body.canonicalData())
            let actor = try JSONDecoder().decode(CoreJSON.self, from: result)["actor"]
            guard actor?["npub"]?.text == agentNpub, actor?["kind"]?.text == "agent" else {
                throw TowerError.malformed("local agent membership")
            }
        }
        var encrypted = false
        do {
            if try await client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) != nil {
                encrypted = true
                try await SyncEncryptionAdmin.deliverKeys(client: client, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                         identity: identity, signerNpub: connection.signerNpub, recipient: agentNpub)
                let state = try await SyncEncryption.shared.refresh(client: client, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                                  identity: identity, signerNpub: connection.signerNpub, requireDeliveryReport: true)
                guard state.enabled, !state.membersMissingKey.contains(agentNpub) else { throw SyncEncryptionError.checking }
            }
        } catch {
            throw ManagementError.unexpected("Membership saved. Key delivery is unconfirmed. Unlock the owner account, let workspace sync finish and retry enrolment.")
        }
        return LocalAgentWorkspaceTarget(origin: origin.description, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                         ownerNpub: workspace.ownerNpub ?? connection.signerNpub, humanNpub: connection.signerNpub, encrypted: encrypted)
    }
}
