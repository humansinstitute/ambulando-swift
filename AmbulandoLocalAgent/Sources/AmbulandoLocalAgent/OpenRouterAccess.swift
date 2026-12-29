import Foundation

struct RouterGrant: Codable, Sendable {
    let owner, origin, agent: String
    let revision: UInt64
    let token: String?
    var models: [String: Int]? = nil
}

/// One instance per host agent. Never copied into provider preferences or job state.
actor RouterAccess {
    private var revision: UInt64 = 0
    private var key: String?
    private var deadline = ContinuousClock.now

    func replace(_ token: String?, revision next: UInt64) throws -> Bool {
        guard next >= revision else { throw LocalAgentError.message("Stale OpenRouter revision.") }
        let changed = key != token || next != revision
        revision = next
        key = token
        deadline = .now + .seconds(45)
        return changed
    }

    func current() -> String? { .now < deadline ? key : nil }

    func invalidate(expiredOnly: Bool = false) -> Bool {
        guard key != nil, !expiredOnly || ContinuousClock.now >= deadline else { return false }
        key = nil
        return true
    }
}

public enum OpenRouterAPI {
    public static func failure(_ status: Int) -> String {
        switch status {
        case 401, 403: "Check your OpenRouter key and access permissions."
        case 402: "OpenRouter credit exhausted. Check your OpenRouter balance and key limit."
        case 400, 404, 503: "OpenRouter model unavailable or unsupported. Choose another model."
        case 429: "OpenRouter rate limit reached. Try again later."
        default: "OpenRouter request failed (HTTP \(status))."
        }
    }
}

public struct RouterModel: Decodable, Identifiable, Sendable {
    struct Architecture: Decodable {
        let input_modalities, output_modalities: [String]
    }
    struct Pricing: Decodable { let prompt, completion: String }
    public let id, name: String
    public let context_length: Int
    let billing_currency: String?
    let architecture: Architecture?
    let supported_parameters: [String]?
    let pricing: Pricing?

    public var vision: Bool { architecture?.input_modalities.contains("image") == true }
    public var compatible: Bool {
        id.contains("/") && context_length >= 8192 && architecture?.input_modalities.contains("text") == true &&
        architecture?.output_modalities == ["text"] && supported_parameters?.contains("tools") == true
    }
    public var details: String {
        func price(_ value: String?) -> String {
            guard let value, let number = Double(value), number >= 0, number.isFinite else { return "variable" }
            return (billing_currency == "BTC" ? "BTC " : "$") + String(format: "%.4g", number * 1_000_000)
        }
        return "\(context_length.formatted()) context · Tools" + (vision ? " · Vision" : "") +
            " · \(price(pricing?.prompt)) in / \(price(pricing?.completion)) out per 1M tokens"
    }

    public static func catalogue(_ data: Data) throws -> [Self] {
        struct Response: Decodable { let data: [RouterModel] }
        var seen = Set<String>()
        return try JSONDecoder().decode(Response.self, from: data).data.filter { $0.compatible && seen.insert($0.id).inserted }
    }
}

public actor RouterDirectory {
    public static let shared = RouterDirectory()
    private let cache = URL.cachesDirectory.appendingPathComponent("openrouter-models-v1.json")
    private var models = [RouterModel]()
    private var refreshed: Date?
    private var pending: Task<Data, Error>?

    public func cached() -> [RouterModel] {
        if models.isEmpty, let data = try? Data(contentsOf: cache) {
            models = (try? RouterModel.catalogue(data)) ?? []
        }
        return models
    }

    public func refresh(force: Bool) async throws -> [RouterModel] {
        if !force, let refreshed, refreshed.timeIntervalSinceNow > -3600 { return models }
        let task = pending ?? Task { try await Self.get("models", token: nil) }
        pending = task
        defer { pending = nil }
        let data = try await task.value
        let result = try RouterModel.catalogue(data)
        guard !result.isEmpty else { throw URLError(.cannotParseResponse) }
        models = result
        refreshed = Date()
        try? data.write(to: cache, options: .atomic)
        return result
    }

    public static func validate(_ key: String) async throws {
        guard key.hasPrefix("sk-or-"), (16...512).contains(key.utf8.count),
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw LocalAgentError.message("Check the OpenRouter key format.") }
        let data = try await get("key", token: key)
        struct Response: Decodable {
            struct Info: Decodable { let usage: Double; let limit_remaining: Double? }
            let data: Info
        }
        let info = try JSONDecoder().decode(Response.self, from: data).data
        if let available = info.limit_remaining, available <= 0 { throw LocalAgentError.message(OpenRouterAPI.failure(402)) }
    }

    public static func numesModels(_ key: String) async throws -> [RouterModel] {
        guard (16...512).contains(key.utf8.count), !key.hasPrefix("sk-or-"),
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw LocalAgentError.message("Check the Numes key format.") }
        let data = try await get("models", token: key, numes: true)
        let models = try RouterModel.catalogue(data)
        guard !models.isEmpty else { throw LocalAgentError.message("No compatible Numes models available.") }
        return models
    }

    private static func get(_ path: String, token: String?, numes: Bool = false) async throws -> Data {
        let base = numes ? "https://api.numes.ai/api/v1/" : "https://openrouter.ai/api/v1/"
        var request = URLRequest(url: URL(string: base + path)!)
        request.timeoutInterval = 15
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request, delegate: RelayNoRedirect())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw LocalAgentError.message(OpenRouterAPI.failure(http.statusCode).replacingOccurrences(of: "OpenRouter", with: numes ? "Numes" : "OpenRouter")) }
        return data
    }
}

/// An override is local to this signed-in owner, server, agent and provider.
/// The helper still receives only short-lived leases from an unlocked app.
public struct RouterOverrideSlot: Sendable {
    private let service = "studio.otherstuff.ambulando.mac.router-override.v1"
    public let account: String
    private let store: any LocalAgentSecretStore

    public init(origin: String, owner: String, agent: String, numes: Bool,
                store: any LocalAgentSecretStore = KeychainLocalAgentSecretStore()) {
        self.store = store
        account = [origin, owner, agent, numes ? "numes" : "router"]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    public struct Value: Codable, Sendable {
        public let token: String
        public let models: [String: Int]
    }

    public func read() throws -> Value? {
        guard let bytes = try store.read(service: service, account: account) else { return nil }
        return try JSONDecoder().decode(Value.self, from: bytes)
    }

    public func save(_ token: String, models: [String: Int]) throws {
        try store.upsert(service: service, account: account,
                         data: JSONEncoder().encode(Value(token: token, models: models)))
    }

    public func clear() throws { try store.delete(service: service, account: account) }

    @MainActor public func commit(_ token: String?, models: [String: Int],
                                  acknowledge: () async throws -> Void,
                                  rollback: () async throws -> Void) async throws {
        do {
            try await acknowledge()
            if let token { try save(token, models: models) }
            else { try clear() }
        } catch {
            do { try await rollback() }
            catch { throw RecoveryError.rollback }
            throw error
        }
    }

    public enum RecoveryError: LocalizedError {
        case rollback, cleanup, restore
        public var errorDescription: String? {
            switch self {
            case .rollback: "Helper rollback failed. Reconnect and verify the effective key before running this agent."
            case .cleanup: "Override cleanup failed. Unlock Keychain and retry deletion."
            case .restore: "Could not restore all overrides. Unlock Keychain and re-enter the affected keys."
            }
        }
    }

    @MainActor public static func deleteAgent(origin: String, owner: String, agent: String,
        store: any LocalAgentSecretStore = KeychainLocalAgentSecretStore(),
        remove: () async throws -> Void) async throws {
        let slots = [false, true].map { Self(origin: origin, owner: owner, agent: agent, numes: $0, store: store) }
        let backup: [Value?]
        do { backup = try slots.map { try $0.read() } }
        catch { throw RecoveryError.cleanup }
        do {
            do { for slot in slots { try slot.clear() } }
            catch { throw RecoveryError.cleanup }
            try await remove()
        } catch {
            var failed = false
            for (slot, value) in zip(slots, backup) {
                guard let value else { continue }
                do { try slot.save(value.token, models: value.models) }
                catch { failed = true }
            }
            if failed { throw RecoveryError.restore }
            throw error
        }
    }
}
