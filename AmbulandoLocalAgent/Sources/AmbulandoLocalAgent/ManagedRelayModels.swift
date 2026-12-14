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

    public static func parse(_ data: Data) throws -> ManagedRelayAccount {
        struct Money: Decodable { let pico_usd: String; let display: String }
        struct Admission: Decodable { let state: String; let minimum: Money? }
        struct Body: Decodable {
            let account_id: String
            let available: Money
            let unlimited: Bool?
            let admission: Admission
            let topup_options_usd_cents: [Int]?
        }
        let body: Body
        do { body = try JSONDecoder().decode(Body.self, from: data) }
        catch { throw LocalAgentError.message("The relay's account response did not match the v1 contract (\(error.localizedDescription)).") }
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
