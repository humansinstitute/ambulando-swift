import Foundation

/// The human payer's own account as `GET /v1/account` reports it (ambulando-web `docs/contracts/ai-service-v1.md` §6, top-level
/// fields). Every field comes from the response; nothing is defaulted to look healthy.
public struct ManagedRelayAccount: Sendable, Equatable {
    public var accountId: String
    public var availableDisplay: String
    public var unlimited = false
    public var availablePicoUSD: String
    public var admissionState: String
    public var minimumDisplay: String?
    public var topupOptionsUSDCents: [Int]

    public static func parse(_ data: Data, payer: String? = nil) throws -> ManagedRelayAccount {
        struct Money: Decodable { let pico_usd: String; let display: String }
        struct Admission: Decodable { let state: String; let minimum: Money? }
        struct Body: Decodable {
            let account_id: String
            struct Owner: Decodable { let kind: String; let npub: String? }
            let owner: Owner?
            let version: Int?
            let available: Money
            let unlimited: Bool?
            let admission: Admission
            let topup_options_usd_cents: [Int]?
        }
        let body: Body
        do { body = try JSONDecoder().decode(Body.self, from: data) }
        catch { throw LocalAgentError.message("The relay's account response did not match the v1 contract (\(error.localizedDescription)).") }
        if let payer {
            guard body.version == 1, body.owner?.kind == "person", body.owner?.npub == payer else {
                throw LocalAgentError.message("The relay did not confirm your personal payer account.")
            }
        }
        return ManagedRelayAccount(accountId: body.account_id, availableDisplay: body.available.display, unlimited: body.unlimited == true, availablePicoUSD: body.available.pico_usd,
                                   admissionState: body.admission.state, minimumDisplay: body.admission.minimum?.display,
                                   topupOptionsUSDCents: body.topup_options_usd_cents ?? [])
    }
}

/// A payer grant as `POST /v1/grants` returns it (§3): the terms the relay stored.
public struct ManagedRelayGrant: Sendable, Equatable {
    public var grantId: String
    public var accountId: String
    public var agentNpub: String
    public var expiresAt: String?
    public var state: String?

    public static func parse(_ data: Data) throws -> ManagedRelayGrant {
        struct Body: Decodable {
            let grant_id: String
            let account_id: String
            let agent_npub: String
            let expires_at: String?
            let state: String?
        }
        do {
            let body = try JSONDecoder().decode(Body.self, from: data)
            return ManagedRelayGrant(grantId: body.grant_id, accountId: body.account_id, agentNpub: body.agent_npub, expiresAt: body.expires_at, state: body.state)
        } catch { throw LocalAgentError.message("The relay's grant response did not match the v1 contract (\(error.localizedDescription)).") }
    }

    /// The request body the payer signs. `account_id` is omitted so the relay uses the payer's own personal account.
    public static func requestBody(grantId: String, agentNpub: String, workspaceId: String?, expiresAt: Date) throws -> Data {
        var body: [String: Any] = ["grant_id": grantId, "agent_npub": agentNpub, "expires_at": ISO8601DateFormatter().string(from: expiresAt)]
        if let workspaceId { body["workspace_id"] = workspaceId }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
}

/// A wake notification carries no authority. The app reads the actual challenge over scoped host IPC.
public struct ManagedChallenge: Codable, Equatable, Sendable {
    public static let wake = Notification.Name("ai.ambulando.managed-access")
    public let nonce: UUID
    public let agent: String
    public let binding: WorkspaceEnrollmentBinding?
    public let provider: ProviderConfiguration
}

struct ManagedAnswer: Codable {
    let nonce: UUID
    let provider: ProviderConfiguration?
    let failure: String?
}

public struct RelayGrantRecord: Decodable, Sendable {
    public let grant_id, account_id, payer_npub, agent_npub, state: String
    public let workspace_id, expires_at, revoked_at: String?

    public static func resolve(_ data: Data, account: ManagedRelayAccount, payer: String, agent: String,
                               workspace: String, config: ProviderConfiguration, approving: Bool = false) throws -> String? {
        struct List: Decodable { let version: Int; let grants: [RelayGrantRecord] }
        let list = try JSONDecoder().decode(List.self, from: data)
        let invalid = LocalAgentError.message("Cannot verify grant history for this account and workspace. Check managed access.")
        guard list.version == 1, list.grants.count < 200,
              UUID(uuidString: account.accountId) != nil,
              config.managedWorkspace == nil || config.managedWorkspace == workspace,
              config.tinfoilPayerAccountId == nil || config.tinfoilPayerAccountId == account.accountId,
              list.grants.allSatisfy({ $0.account_id == account.accountId }) else { throw invalid }
        let rows = list.grants.filter { $0.agent_npub == agent }
        guard rows.allSatisfy({ $0.payer_npub == payer && $0.workspace_id == workspace &&
            UUID(uuidString: $0.grant_id) != nil && ["active", "expired", "revoked"].contains($0.state) }) else { throw invalid }
        if let id = config.tinfoilGrantId, !rows.contains(where: { $0.grant_id == id }) { throw invalid }
        guard account.admissionState == "ok" else {
            throw LocalAgentError.message("Relay admission denied. Check your balance and account.")
        }
        // The follow-up read must also be complete after adding a row.
        if approving {
            guard list.grants.count < 199 else { throw invalid }
            return nil
        }
        if rows.contains(where: { $0.state == "revoked" || $0.revoked_at != nil }) {
            guard config.automaticGrant == false, let id = config.tinfoilGrantId,
                  rows.first?.grant_id == id, rows.first?.state == "active", rows.first?.revoked_at == nil else {
                throw LocalAgentError.message("Managed access was revoked. Explicit approval is required.")
            }
        }
        let active = rows.filter { $0.state == "active" }
        if config.automaticGrant == false, let id = config.tinfoilGrantId,
           active.contains(where: { $0.grant_id == id }) { return id }
        if !account.unlimited {
            throw LocalAgentError.message("Prepaid access requires explicit spending approval in Model access.")
        }
        guard active.count <= 1, !active.isEmpty || list.grants.count < 199,
              rows.allSatisfy({ $0.state != "expired" || $0.expires_at != nil }) else { throw invalid }
        return active.first?.grant_id
    }
}
