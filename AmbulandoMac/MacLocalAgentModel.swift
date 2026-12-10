import AmbulandoCore
import Foundation

/// What the managed relay reports for the signed-in human's own account. Nothing here is invented: every field is read from
/// the relay's response, and a missing field stays nil.
struct ManagedRelayAccount: Equatable {
    var accountId: String?
    var availableDisplay: String?
    var availablePicoUSD: String?
    var topupOptionsUSDCents: [Int]
}

struct ManagedRelayGrant: Equatable {
    var grantId: String
    var accountId: String?
    var expiresAt: String?
}

extension AppModel {
    /// Adds the Mac host agent's public key to the selected workspace; the human owner signs, the agent holds no human key.
    func addLocalAgentMember(agentNpub: String) async throws -> LocalAgentWorkspaceTarget {
        guard let sync, let connection, let workspace = selectedWorkspace, isUnlocked else { throw IdentityError.locked }
        return try await sync.addLocalAgentMember(connection, workspace, agentNpub: agentNpub)
    }

    private func relayClient(_ origin: String) throws -> TowerClient {
        guard let sync, isUnlocked else { throw IdentityError.locked }
        return TowerClient(origin: try TowerOrigin(origin), transport: sync.transport, signer: sync.identity)
    }

    /// The human payer signs `GET /v1/account` (the relay opens their personal account on first use). Reads balance only.
    func managedRelayAccount(relayOrigin: String) async throws -> ManagedRelayAccount {
        let data = try await relayClient(relayOrigin).request(method: "GET", path: "/v1/account")
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TowerError.malformed("relay account") }
        let account = (object["account"] as? [String: Any]) ?? object
        let available = (account["available"] as? [String: Any]) ?? (object["available"] as? [String: Any])
        return ManagedRelayAccount(
            accountId: (account["account_id"] as? String) ?? (account["id"] as? String),
            availableDisplay: available?["display"] as? String,
            availablePicoUSD: available?["pico_usd"] as? String,
            topupOptionsUSDCents: (account["topup_options_usd_cents"] as? [Int]) ?? (object["topup_options_usd_cents"] as? [Int]) ?? [])
    }

    /// The human payer signs `POST /v1/grants` letting exactly this agent key spend from their account in the selected
    /// workspace, for a bounded period. No money moves: grants only authorise metered requests the relay admits against balance.
    func createManagedRelayGrant(relayOrigin: String, agentNpub: String, accountId: String?, days: Int) async throws -> ManagedRelayGrant {
        guard let workspace = selectedWorkspace else { throw IdentityError.locked }
        let grantId = UUID().uuidString.lowercased()
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(TimeInterval(days) * 86_400))
        var body: [String: Any] = ["grant_id": grantId, "agent_npub": agentNpub, "workspace_id": workspace.id, "expires_at": expires]
        if let accountId { body["account_id"] = accountId }
        let data = try await relayClient(relayOrigin).request(method: "POST", path: "/v1/grants", jsonBody: JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let grant = (object["grant"] as? [String: Any]) ?? object
        return ManagedRelayGrant(grantId: (grant["grant_id"] as? String) ?? grantId, accountId: (grant["account_id"] as? String) ?? accountId,
                                 expiresAt: grant["expires_at"] as? String ?? expires)
    }
}
