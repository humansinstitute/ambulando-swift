import AmbulandoCore
import Foundation

import AmbulandoLocalAgent

extension AppModel {
    /// Adds the Mac host agent's public key to the selected workspace; the human owner signs, the agent holds no human key.
    func addLocalAgentMember(agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        guard let sync, let connection, let workspace = selectedWorkspace, isUnlocked else { throw IdentityError.locked }
        return try await sync.addLocalAgentMember(connection, workspace, agentNpub: agentNpub)
    }

    private func relayClient() async throws -> ManagedRelayPayerClient {
        guard let sync, let connection, isUnlocked else { throw IdentityError.locked }
        try await sync.identity.requireSigner(npub: connection.signerNpub)
        return ManagedRelayPayerClient(signer: sync.identity, expectedNpub: connection.signerNpub)
    }

    /// The human payer signs `GET /v1/account` (the relay opens their personal account on first use). Reads balance only.
    func managedRelayAccount(relayOrigin: String) async throws -> ManagedRelayAccount {
        try ManagedRelayAccount.parse(try await relayClient().account(origin: relayOrigin))
    }

    /// The human payer signs `POST /v1/grants` letting exactly this agent key spend from their own account in the selected
    /// workspace, for a bounded period. No money moves: a grant only authorises requests the relay admits against balance.
    func createManagedRelayGrant(relayOrigin: String, agentNpub: String, days: Int) async throws -> ManagedRelayGrant {
        guard let workspace = selectedWorkspace else { throw IdentityError.locked }
        let body = try ManagedRelayGrant.requestBody(grantId: UUID().uuidString.lowercased(), agentNpub: agentNpub, workspaceId: workspace.id,
                                                     expiresAt: Date().addingTimeInterval(TimeInterval(days) * 86_400))
        return try ManagedRelayGrant.parse(try await relayClient().createGrant(origin: relayOrigin, body: body))
    }
}
