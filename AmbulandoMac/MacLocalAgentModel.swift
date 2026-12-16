import AmbulandoCore
import Foundation

import AmbulandoLocalAgent

extension AppModel {
    /// Adds the Mac host agent's public key to the selected workspace; the human owner signs, the agent holds no human key.
    func addLocalAgentMember(agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        guard let sync, let connection, let workspace = selectedWorkspace, isUnlocked else { throw IdentityError.locked }
        return try await sync.addLocalAgentMember(connection, workspace, agentNpub: agentNpub)
    }

    func relayClient() async throws -> ManagedRelayPayerClient {
        guard let sync, let connection, isUnlocked else { throw IdentityError.locked }
        try await sync.identity.requireSigner(npub: connection.signerNpub)
        return ManagedRelayPayerClient(signer: sync.identity, expectedNpub: connection.signerNpub)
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
                       provider: ProviderConfiguration, term: SpendingTerm? = nil, approvedAt: Date = Date(),
                       challenge: ManagedChallenge? = nil) async throws -> ProviderConfiguration {
        let changed = LocalAgentError.message("Check the linked account, workspace and agent settings, then retry.")
        let origin = ManagedRelayPayerClient.origin
        guard provider.mode == .managedTinfoil, provider.tinfoilRelayOrigin == nil || provider.tinfoilRelayOrigin == origin,
              term != nil || provider.managedBoundary == nil || provider.managedBoundary == scope.id else { throw changed }
        if let b = challenge?.binding {
            guard b.origin == scope.origin, b.workspaceId == scope.workspaceId, b.appNpub == scope.appNpub,
                  b.agentNpub == npub, b.trustedAuthors.first == scope.signerNpub else { throw changed }
        }
        func verify() async throws {
            try await verifyAgent(client, npub: npub, scope: scope)
            let snapshot = try await client.state()
            guard snapshot.provider == provider, snapshot.health.agentNpub == npub else { throw changed }
            if (provider.managedBoundary == nil || provider.managedBoundary != scope.id), !snapshot.bindings.isEmpty {
                guard snapshot.bindings.contains(where: {
                    $0.enabled && $0.origin == scope.origin && $0.appNpub == scope.appNpub &&
                    $0.workspaceId == scope.workspaceId && $0.trustedAuthors.first == scope.signerNpub
                }) else { throw changed }
            }
            if let challenge {
                guard try await client.challenge() == challenge else { throw changed }
                if let original = challenge.binding,
                   !snapshot.bindings.contains(where: { $0.sameAuthority(as: original) }) { throw changed }
            }
            guard agentAccount != nil, selectedWorkspaceBoundary == scope, !Task.isCancelled else { throw changed }
        }
        try await verify()
        if term == nil {
            if provider.spendingRevoked == true { throw SpendingFailure.revoked }
            if provider.tinfoilGrantId == nil { throw SpendingFailure.off }
            if let until = provider.spendingUntil, until <= Date() { throw SpendingFailure.expired }
        }
        let payer = try await relayClient()
        func resolve(_ config: ProviderConfiguration, approving: Bool) async throws -> (RelayGrantRecord?, String) {
            let history = try await payer.grants(origin: origin)
            let account = try ManagedRelayAccount.parse(try await payer.account(origin: origin), payer: scope.signerNpub)
            let id = try RelayGrantRecord.resolve(history, account: account, payer: scope.signerNpub,
                                                  agent: npub, workspace: scope.workspaceId, config: config, approving: approving,
                                                  rolledBack: Self.rolledBackGrants(config, npub: npub, scope: scope))
            try await verify()
            return (id, account.accountId)
        }
        var next = provider
        if term != nil {
            next.tinfoilPayerAccountId = nil
            next.tinfoilGrantId = nil
            next.managedWorkspace = scope.workspaceId
        }
        let (existing, accountID) = try await resolve(next, approving: term != nil)
        next.tinfoilRelayOrigin = origin
        next.managedBoundary = scope.id
        next.managedWorkspace = scope.workspaceId
        next.tinfoilPayerAccountId = accountID
        if let existing {
            // Legacy approval is limited to this exact verified grant.
            if next.spendingTerm == nil, let expiry = existing.expiry {
                next.spendingUntil = min(next.spendingUntil ?? expiry, expiry)
            }
            return next
        }
        let now = Date()
        if let term {
            next.spendingTerm = term
            next.spendingUntil = term.deadline(from: approvedAt)
            next.spendingRevoked = false
            next.automaticGrant = false
        }
        let issued = UUID()
        let id = issued.uuidString.lowercased()
        let window = now.addingTimeInterval(7 * 86400)
        let expiry = min(window, next.spendingUntil ?? window)
        guard expiry > Date() else { throw changed }
        let body = try ManagedRelayGrant.requestBody(grantId: id, agentNpub: npub, workspaceId: scope.workspaceId,
                                                     expiresAt: expiry)
        do {
            let response = try await payer.createGrant(origin: origin, body: body)
            let grant = try JSONDecoder().decode(RelayGrantRecord.self, from: response)
            guard grant.grant_id == id, grant.agent_npub == npub, grant.account_id == accountID,
                  grant.payer_npub == scope.signerNpub, grant.workspace_id == scope.workspaceId,
                  grant.state == "active", grant.revoked_at == nil,
                  grant.expires_at == ISO8601DateFormatter().string(from: expiry) else { throw changed }
            next.tinfoilGrantId = id
            guard try await resolve(next, approving: false).0?.grant_id == id else { throw changed }
            return next
        } catch {
            do {
                try await payer.revokeGrant(origin: origin, id: issued)
                rememberRollback(id, previous: provider, npub: npub, scope: scope)
            } catch { throw LocalAgentError.message("Could not verify or withdraw the new grant. Review relay access before retrying.") }
            throw error
        }
    }

    // Newer revocations normally invalidate older approvals. Remember only our
    // own confirmed compensation for this exact predecessor across app restarts.
    private static func rollbackKey(_ config: ProviderConfiguration, npub: String, scope: WorkspaceBoundary) -> String? {
        guard let prior = config.tinfoilGrantId, let account = config.tinfoilPayerAccountId else { return nil }
        return "managed.rollback." + WorkspaceBoundary.digest([scope.id, npub, account, prior])
    }

    static func rolledBackGrants(_ config: ProviderConfiguration, npub: String, scope: WorkspaceBoundary) -> Set<String> {
        guard let key = rollbackKey(config, npub: npub, scope: scope) else { return [] }
        return Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    private func rememberRollback(_ id: String, previous: ProviderConfiguration, npub: String, scope: WorkspaceBoundary) {
        guard let key = Self.rollbackKey(previous, npub: npub, scope: scope) else { return }
        let ids = Self.rolledBackGrants(previous, npub: npub, scope: scope)
        UserDefaults.standard.set(Array(ids.union([id])), forKey: key)
    }

    func commitManaged(_ client: LocalAgentHostClient, previous: ProviderConfiguration, next: ProviderConfiguration,
                       npub: String, scope: WorkspaceBoundary, save: () async throws -> Void) async throws {
        try await ManagedGrantReplacement.commit(previous: previous, candidate: next, save: save, read: {
            try await client.state().provider
        }, rollback: {
            try await self.withdraw(next, npub: npub, scope: scope, requireActive: true)
            if let id = next.tinfoilGrantId { self.rememberRollback(id, previous: previous, npub: npub, scope: scope) }
        }, retire: {
            do { try await self.withdraw(previous, npub: npub, scope: scope) }
            catch { throw LocalAgentError.message("New approval saved. Could not confirm withdrawal of the previous grant. Review relay access.") }
        })
    }

    func withdraw(_ config: ProviderConfiguration, npub: String, scope: WorkspaceBoundary, requireActive: Bool = false) async throws {
        guard let value = config.tinfoilGrantId, let id = UUID(uuidString: value) else { return }
        let payer = try await relayClient()
        let origin = ManagedRelayPayerClient.origin
        let account = try ManagedRelayAccount.parse(try await payer.account(origin: origin), payer: scope.signerNpub)
        struct History: Decodable { let version: Int; let grants: [RelayGrantRecord] }
        let list = try JSONDecoder().decode(History.self, from: try await payer.grants(origin: origin))
        guard selectedWorkspaceBoundary == scope, list.version == 1,
              let row = list.grants.first(where: { $0.grant_id == value }),
              row.agent_npub == npub, row.payer_npub == scope.signerNpub,
              row.workspace_id == scope.workspaceId, row.account_id == account.accountId,
              config.tinfoilPayerAccountId == account.accountId else { throw IdentityError.locked }
        if row.state == "active", row.revoked_at == nil {
            try await payer.revokeGrant(origin: origin, id: id)
        } else if requireActive { throw IdentityError.locked }
    }

    func updateSpending(_ client: LocalAgentHostClient, state: LocalAgentStateSnapshot,
                        scope: WorkspaceBoundary, term: SpendingTerm?, remote: AccountAgent.SpendingRequest? = nil) async throws {
        let config = state.provider
        let npub = state.health.agentNpub
        let start = remote.map { Date(timeIntervalSince1970: Double($0.createdAt)) } ?? Date()
        var next = config
        if let term {
            next = try await managedAccess(client, npub: npub, scope: scope, provider: config,
                                           term: term, approvedAt: start)
        } else {
            try await verifyAgent(client, npub: npub, scope: scope)
            next.spendingRevoked = true
        }
        next.spendingGeneration = UUID()
        next.spendingReceipt = remote?.request
        if let remote { next.spendingRevision = UInt64(remote.revision) }
        try await commitManaged(client, previous: config, next: next, npub: npub, scope: scope) {
            guard selectedWorkspaceBoundary == scope, !Task.isCancelled,
                  remote == nil || Date().timeIntervalSince(start) < 180 else { throw IdentityError.locked }
            try await client.replaceProvider(next, expected: config, bindings: state.bindings)
        }
        if term == nil { try await withdraw(config, npub: npub, scope: scope) }
    }
}
