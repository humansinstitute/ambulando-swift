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

    func verifyAgent(_ client: LocalAgentHostClient, npub: String, scope: WorkspaceBoundary, link: Bool = false) async throws {
        guard let sync, agentAccount != nil, selectedWorkspaceBoundary == scope,
              let owner = AmbulandoCore.NostrKeys.publicKeyHex(npub: scope.signerNpub),
              let agent = AmbulandoCore.NostrKeys.publicKeyHex(npub: npub) else { throw IdentityError.locked }
        try await sync.identity.requireSigner(npub: scope.signerNpub)
        guard selectedWorkspaceBoundary == scope, agentAccount != nil,
              try await client.accountSettings(owner: owner, origin: scope.origin, agent: agent, link: link) != nil else {
            throw LocalAgentError.message("Link this agent to your account first.")
        }
    }

    func managedAccess(_ client: LocalAgentHostClient, npub: String, scope: WorkspaceBoundary,
                       provider: ProviderConfiguration, days: Int? = nil,
                       challenge: ManagedChallenge? = nil) async throws -> ProviderConfiguration {
        let changed = LocalAgentError.message("Check the linked account, workspace and agent settings, then retry.")
        let origin = ManagedRelayPayerClient.origin
        guard provider.mode == .managedTinfoil, provider.tinfoilRelayOrigin == nil || provider.tinfoilRelayOrigin == origin,
              provider.managedBoundary == nil || provider.managedBoundary == scope.id else { throw changed }
        if let b = challenge?.binding {
            guard b.origin == scope.origin, b.workspaceId == scope.workspaceId, b.appNpub == scope.appNpub,
                  b.agentNpub == npub, b.trustedAuthors.first == scope.signerNpub else { throw changed }
        }
        func verify() async throws {
            try await verifyAgent(client, npub: npub, scope: scope)
            let snapshot = try await client.state()
            guard snapshot.provider == provider, snapshot.health.agentNpub == npub else { throw changed }
            if provider.managedBoundary == nil, !snapshot.bindings.isEmpty {
                guard snapshot.bindings.contains(where: {
                    $0.enabled && $0.origin == scope.origin && $0.appNpub == scope.appNpub &&
                    $0.workspaceId == scope.workspaceId && $0.trustedAuthors.first == scope.signerNpub
                }) else { throw changed }
            }
            if let challenge, try await client.challenge() != challenge { throw changed }
            guard agentAccount != nil, selectedWorkspaceBoundary == scope, !Task.isCancelled else { throw changed }
        }
        try await verify()
        let payer = try await relayClient()
        func resolve(_ config: ProviderConfiguration, approving: Bool) async throws -> (String?, String) {
            let history = try await payer.grants(origin: origin)
            let account = try ManagedRelayAccount.parse(try await payer.account(origin: origin), payer: scope.signerNpub)
            let id = try RelayGrantRecord.resolve(history, account: account, payer: scope.signerNpub,
                                                  agent: npub, workspace: scope.workspaceId, config: config, approving: approving)
            try await verify()
            return (id, account.accountId)
        }
        let (existing, accountID) = try await resolve(provider, approving: days != nil)
        var next = provider
        next.tinfoilRelayOrigin = origin
        next.managedBoundary = scope.id
        next.managedWorkspace = scope.workspaceId
        next.tinfoilPayerAccountId = accountID
        if let existing {
            if next.tinfoilGrantId != existing { next.automaticGrant = true }
            next.tinfoilGrantId = existing
            return next
        }
        let issued = UUID()
        let id = issued.uuidString.lowercased()
        let expiry = Date().addingTimeInterval(Double(days ?? 7) * 86400)
        let body = try ManagedRelayGrant.requestBody(grantId: id, agentNpub: npub, workspaceId: scope.workspaceId,
                                                     expiresAt: expiry)
        let response = try await payer.createGrant(origin: origin, body: body)
        do {
            let grant = try JSONDecoder().decode(RelayGrantRecord.self, from: response)
            guard grant.grant_id == id, grant.agent_npub == npub, grant.account_id == accountID,
                  grant.payer_npub == scope.signerNpub, grant.workspace_id == scope.workspaceId,
                  grant.state == "active", grant.revoked_at == nil,
                  grant.expires_at == ISO8601DateFormatter().string(from: expiry) else { throw changed }
            next.tinfoilGrantId = id
            next.automaticGrant = days == nil
            guard try await resolve(next, approving: false).0 == id else { throw changed }
            return next
        } catch {
            do { try await payer.revokeGrant(origin: origin, id: issued) }
            catch { throw LocalAgentError.message("Could not verify or withdraw the new grant. Review relay access before retrying.") }
            throw error
        }
    }
}
