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

public enum SpendingFailure: String, LocalizedError, Sendable {
    case off, revoked, expired
    case insufficientCredit = "insufficient_credit"

    public var errorDescription: String? {
        switch self {
        case .off: "Spending is off. Approve spending in Model access."
        case .revoked: "Spending revoked. Approve spending again to resume."
        case .expired: "Spending expired. Renew to resume."
        case .insufficientCredit: "Insufficient credit. Check your personal balance."
        }
    }
}

public struct RelayGrantRecord: Decodable, Sendable {
    public let grant_id, account_id, payer_npub, agent_npub, state: String
    public let workspace_id, expires_at, revoked_at: String?

    public static func resolve(_ data: Data, account: ManagedRelayAccount, payer: String, agent: String,
                               workspace: String, config: ProviderConfiguration, approving: Bool = false,
                               rolledBack: Set<String> = [], now: Date = Date()) throws -> RelayGrantRecord? {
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
        func checkCredit() throws {
            guard account.admissionState == "ok" else {
                throw SpendingFailure.insufficientCredit
            }
        }
        if approving {
            guard list.grants.count < 199 else { throw invalid }
            try checkCredit()
            return nil
        }
        let revoked = SpendingFailure.revoked
        let expired = SpendingFailure.expired
        guard config.spendingRevoked != true else { throw revoked }
        guard let id = config.tinfoilGrantId else {
            throw SpendingFailure.off
        }
        guard config.tinfoilPayerAccountId == account.accountId,
              rows.filter({ $0.grant_id == id }).count == 1,
              let row = rows.first(where: { $0.grant_id == id }) else { throw invalid }
        guard row.state != "revoked", row.revoked_at == nil,
              !rows.prefix(while: { $0.grant_id != id }).contains(where: {
                  !rolledBack.contains($0.grant_id) && ($0.state == "revoked" || $0.revoked_at != nil)
              })
        else { throw revoked }
        guard let end = row.expiry else { throw invalid }
        if let term = config.spendingTerm {
            guard config.automaticGrant == false,
                  (term == .forever) == (config.spendingUntil == nil) else { throw invalid }
        }
        if let until = config.spendingUntil, until <= now { throw expired }
        if config.automaticGrant == true && !account.unlimited {
            throw LocalAgentError.message("Approve spending before using prepaid credit.")
        }
        if row.state == "expired" || end <= now {
            // Only explicit, still-current local terms allow a new bounded relay grant.
            guard config.automaticGrant == false, config.spendingTerm != nil,
                  config.permitsSpending(at: now), end <= now, list.grants.count < 199 else { throw expired }
            try checkCredit()
            return nil
        }
        try checkCredit()
        return row
    }

    public var expiry: Date? {
        guard let expires_at else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: expires_at) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: expires_at)
    }
}

/// Only a confirmed host commit can retire a previous grant. An IPC error can
/// also mean a lost acknowledgement, so read back before compensating.
@MainActor
public enum ManagedGrantReplacement {
    public static func commit(previous: ProviderConfiguration, candidate: ProviderConfiguration,
                              save: () async throws -> Void,
                              read: () async throws -> ProviderConfiguration,
                              rollback: () async throws -> Void,
                              retire: () async throws -> Void) async throws {
        let replacing = candidate.tinfoilGrantId != nil && candidate.tinfoilGrantId != previous.tinfoilGrantId
        do {
            try await save()
        } catch {
            guard replacing else { throw error }
            let live = try await read()
            if live.tinfoilGrantId != candidate.tinfoilGrantId {
                try await rollback()
                throw error
            }
            // The IPC and SQLite ISO-8601 encoders persist whole seconds.
            var persisted = candidate
            persisted.spendingUntil = candidate.spendingUntil.map {
                Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down))
            }
            guard live == persisted || live == candidate else { throw error }
        }
        if replacing, previous.tinfoilGrantId != nil,
           previous.managedBoundary == candidate.managedBoundary,
           previous.tinfoilPayerAccountId == candidate.tinfoilPayerAccountId {
            try await retire()
        }
    }
}
