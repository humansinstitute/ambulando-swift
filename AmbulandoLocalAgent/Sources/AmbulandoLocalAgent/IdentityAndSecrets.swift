import AmbulandoSyncCrypto
import enum AmbulandoSyncCrypto.NIP44
import enum AmbulandoSyncCrypto.SyncCipher
import Foundation
import P256K
import Security

public protocol LocalAgentSecretStore: Sendable {
    func read(service: String, account: String) throws -> Data?
    func insert(service: String, account: String, data: Data) throws
    func upsert(service: String, account: String, data: Data) throws
    func delete(service: String, account: String) throws
    /// Non-secret presence check for status reporting without decrypting secrets when supported.
    func hasSecret(service: String, account: String) -> Bool
}

public extension LocalAgentSecretStore {
    func hasSecret(service: String, account: String) -> Bool {
        ((try? read(service: service, account: account)) ?? nil) != nil
    }
}

/// Host-only macOS Keychain secret store. Never queries or touches human identity vault services.
public struct KeychainLocalAgentSecretStore: LocalAgentSecretStore {
    public static let identityService = "studio.otherstuff.ambulando.mac.agent-host.identity.v1"
    public static let providerService = "studio.otherstuff.ambulando.mac.agent-host.providers.v1"
    public static let controlTokenService = "studio.otherstuff.ambulando.mac.agent-host.ipc.v1"

    public init() {}

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data else {
            throw LocalAgentError.message("Keychain item unavailable (\(status)).")
        }
        return bytes
    }

    public func insert(service: String, account: String, data: Data) throws {
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw LocalAgentError.message("Could not insert Keychain item (\(status)); existing identity is never overwritten.")
        }
    }

    public func upsert(service: String, account: String, data: Data) throws {
        let query = baseQuery(service: service, account: account)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            try insert(service: service, account: account, data: data)
        } else if status != errSecSuccess {
            throw LocalAgentError.message("Could not update Keychain item (\(status)).")
        }
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LocalAgentError.message("Could not delete Keychain item (\(status)).")
        }
    }
}

/// Thread-safe in-memory secret store for automated tests and isolated fixtures.
public final class InMemorySecretStore: LocalAgentSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    let usesFakeCLI: Bool

    public init() { usesFakeCLI = false }
    init(usesFakeCLI: Bool) { self.usesFakeCLI = usesFakeCLI }

    private func key(_ service: String, _ account: String) -> String { "\(service)::\(account)" }

    public func read(service: String, account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storage[key(service, account)]
    }

    public func insert(service: String, account: String, data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        let k = key(service, account)
        guard storage[k] == nil else { throw LocalAgentError.message("Secret already exists for \(account).") }
        storage[k] = data
    }

    public func upsert(service: String, account: String, data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        storage[key(service, account)] = data
    }

    public func delete(service: String, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: key(service, account))
    }

    public func hasSecret(service: String, account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return storage[key(service, account)] != nil
    }
}

public enum SecretRedactor {
    public static func redact(_ text: String, extraSecrets: [String] = []) -> String {
        var out = text
        for secret in extraSecrets where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: "[redacted]")
        }
        let patterns = [
            "nsec1[0-9a-z]{20,}",
            "(sk-or-v1-|sk-or-|sk-|pk-|rk-|ghp_|gho_)[A-Za-z0-9_\\-]{8,}",
            "Bearer\\s+[A-Za-z0-9._\\-+/=]{12,}",
            "[A-Za-z0-9_\\-]{24,}\\.[A-Za-z0-9_\\-]{10,}\\.[A-Za-z0-9_\\-]{10,}",
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        return out
    }

    public static func maskAPIKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return "configured" }
        let prefix = trimmed.hasPrefix("sk-or-") ? "sk-or-…" : "…"
        return prefix + trimmed.suffix(4)
    }
}

/// Policy guarding every HTTP NIP-98 signature minted by the local agent host.
public struct AgentSigningPolicy: Sendable {
    public var allowedNStackOrigins: Set<String>
    public var allowedWorkspaces: Set<String>
    static func jobBridge(origin: String, workspace: String, allowedApps: [String] = ["*"], repairOnly: Bool = false) -> Self {
        var policy = Self(allowedNStackOrigins: [origin], allowedWorkspaces: [workspace])
        policy.allowsCLIReadRoutes = !repairOnly
        policy.allowsCLIRecordSync = !repairOnly
        policy.allowsV5WorkspaceRoutes = !repairOnly
        policy.allowedV5Apps = repairOnly ? [] : allowedApps
        policy.routineRepairOnly = repairOnly
        return policy
    }

    var routineApp: String?
    var allowsAgentSourceReads = false
    public var allowedRelayOrigin: String?
    /// Read-only navigation routes used by the standalone CLI through the host bridge.
    /// Off for the helper's own requests.
    public var allowsCLIReadRoutes = false
    /// Multi-app App Data v5 routes under `/api/v5/workspaces/{bound_workspace_id}/...` permitted for
    /// bridge sessions according to `allowedV5Apps` (`["*"]` or explicit app npubs). Off by default.
    public var allowsV5WorkspaceRoutes = false
    public var allowedV5Apps: [String] = []
    // Only set on a request-local copy after an authenticated message read.
    var documentRequest: DocumentUpdate?
    var verifiedAttachment: VerifiedAttachment?
    /// The standalone CLI's own NStack record-sync v2 cache client (register, page, ack, checkpoint, retire)
    /// through the host bridge. Off for the helper's own requests.
    public var allowsCLIRecordSync = false
    public var routineRepairOnly = false

    public init(allowedNStackOrigins: Set<String> = [], allowedWorkspaces: Set<String> = [], allowedRelayOrigin: String? = nil) {
        self.allowedNStackOrigins = allowedNStackOrigins
        self.allowedWorkspaces = allowedWorkspaces
        self.allowedRelayOrigin = allowedRelayOrigin
    }

    public static func normalizedOrigin(_ url: URL) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil,
              components.fragment == nil else {
            throw LocalAgentError.message("Invalid signing URL.")
        }
        let isLocalLoopback = (host == "127.0.0.1" || host == "localhost") && scheme == "http"
        guard scheme == "https" || isLocalLoopback else {
            throw LocalAgentError.message("Agent signer requires HTTPS (or loopback HTTP in test mode).")
        }
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// `payloadHash` is the NIP-98 payload digest that will be signed (nil when there is none); only the
    /// record-sync routes depend on it.
    public func verifyNStackRequest(url: URL, method: String, payloadHash: String? = nil) throws {
        let origin = try Self.normalizedOrigin(url)
        guard allowedNStackOrigins.contains(origin) else {
            throw LocalAgentError.message("Agent signer denied unapproved NStack origin: \(origin)")
        }
        let path = url.path
        guard !path.contains(".."), !path.contains("//") else {
            throw LocalAgentError.message("Agent signer denied malformed path.")
        }
        if routineRepairOnly {
            throw LocalAgentError.message("Agent signer denied signing during routine repair: \(method) \(path)")
        }
        if let documentRequest, allowedWorkspaces == [documentRequest.workspace],
           documentRequest.matches(url, method, payloadHash) { return }
        if method == "GET", path == "/api/v4/flightdeck-pg/workspaces" { return }
        if let app = routineApp, NostrKeys.isValidNpub(app), allowedWorkspaces.count == 1,
           let workspace = allowedWorkspaces.first, isLowercaseUUID(workspace),
           url.scheme == "https", url.query == nil, url.fragment == nil {
            let base = "/api/v5/workspaces/\(workspace)/apps/\(app)"
            if method == "GET" {
                if path == "/api/v4/flightdeck-pg/workspaces/\(workspace)/encryption/state" ||
                   path == base + "/capabilities" { return }
                for table in ["routines", "routine_versions", "routine_declarations"] {
                    let prefix = base + "/tables/\(table)/rows/"
                    if path.hasPrefix(prefix), isLowercaseUUID(String(path.dropFirst(prefix.count))) { return }
                }
            }
            if method == "POST", (path == base + "/batch" || path == base + "/tables/routine_step_data/query" || path == base + "/tables/routine_declarations/query") { return }
        }
        if allowsCLIReadRoutes, method == "GET", payloadHash == nil,
           let attachment = verifiedAttachment, allowedWorkspaces == [attachment.workspace],
           url.absoluteString == attachment.contentURL { return }
        let v5Prefix = "/api/v5/workspaces/"
        if allowsV5WorkspaceRoutes, path.hasPrefix(v5Prefix) {
            let rest = String(path.dropFirst(v5Prefix.count))
            guard let slash = rest.firstIndex(of: "/") else {
                throw LocalAgentError.message("Agent signer denied bare v5 workspace route.")
            }
            let workspaceId = String(rest[..<slash])
            guard isLowercaseUUID(workspaceId), allowedWorkspaces.contains(workspaceId) else {
                throw LocalAgentError.message("Agent signer denied unapproved workspace: \(workspaceId)")
            }
            let sub = String(rest[slash...])
            if method == "GET", sub == "/installations" || sub == "/capabilities" { return }
            if sub.hasPrefix("/apps/") {
                let afterApps = String(sub.dropFirst("/apps/".count))
                guard let appSlash = afterApps.firstIndex(of: "/") else {
                    throw LocalAgentError.message("Agent signer denied bare v5 app route.")
                }
                let appNpub = String(afterApps[..<appSlash])
                let appSub = String(afterApps[appSlash...])
                guard NostrKeys.isValidNpub(appNpub), appNpub == appNpub.lowercased(), appSub.count > 1 else {
                    throw LocalAgentError.message("Agent signer denied invalid v5 app path.")
                }
                guard allowedV5Apps.contains("*") || allowedV5Apps.contains(appNpub) else {
                    throw LocalAgentError.message("Agent signer denied v5 app outside allowed_apps: \(appNpub)")
                }
                return
            }
            throw LocalAgentError.message("Agent signer denied unapproved v5 workspace subpath: \(sub)")
        }
        let prefix = "/api/v4/flightdeck-pg/workspaces/"
        guard path.hasPrefix(prefix) else {
            throw LocalAgentError.message("Agent signer denied non-workspace NStack route: \(path)")
        }
        let rest = String(path.dropFirst(prefix.count))
        guard let slash = rest.firstIndex(of: "/") else {
            throw LocalAgentError.message("Agent signer denied bare workspace route.")
        }
        let workspaceId = String(rest[..<slash])
        guard isLowercaseUUID(workspaceId), allowedWorkspaces.contains(workspaceId) else {
            throw LocalAgentError.message("Agent signer denied unapproved workspace: \(workspaceId)")
        }
        let sub = String(rest[slash...])
        let allowed: Bool =
            (method == "GET" && (sub == "/me" || sub == "/members" || sub == "/events/stream")) ||
            (method == "POST" && Self.isDMChannelEnsure(sub)) ||
            (allowsAgentSourceReads && method == "GET" && (sub == "/sync-encryption" || sub == "/agent-activities" ||
             (sub.hasPrefix("/messages/") && isLowercaseUUID(String(sub.dropFirst("/messages/".count)))))) ||
            sub.hasPrefix("/agent-notifications") ||
            sub.hasPrefix("/channels/") ||
            sub.hasPrefix("/tasks/") ||
            Self.isAgentActivityWrite(method: method, sub: sub) ||
            (allowsCLIReadRoutes && method == "GET" && Self.isCLIReadRoute(sub)) ||
            (allowsCLIRecordSync && Self.isCLIRecordSync(method: method, sub: sub, url: url, payloadHash: payloadHash))
        guard allowed else {
            throw LocalAgentError.message("Agent signer denied unapproved workspace subpath: \(sub)")
        }
    }

    public func verifyManagedRelayRequest(url: URL, method: String) throws {
        guard let allowedRelayOrigin else {
            throw LocalAgentError.message("Managed Tinfoil relay origin is not configured.")
        }
        let origin = try Self.normalizedOrigin(url)
        guard origin == allowedRelayOrigin else {
            throw LocalAgentError.message("Agent signer denied unapproved relay origin: \(origin)")
        }
        let path = url.path
        guard !path.contains(".."), !path.contains("//") else {
            throw LocalAgentError.message("Agent signer denied malformed relay path.")
        }
        let permitted =
            (method == "GET" && (path == "/v1/relay/.well-known/tinfoil-attestation" ||
                                 path == "/v1/relay/router-attestation" ||
                                 path == "/v1/agent/status" ||
                                 path.hasPrefix("/v1/calls/"))) ||
            (method == "POST" && (path == "/v1/relay/v1/chat/completions" || path == "/v1/relay/v1/responses"))
        guard permitted else {
            throw LocalAgentError.message("Agent signer denied unapproved relay route: \(method) \(path)")
        }
    }
}

/// Owns the local agent's dedicated Nostr signing identity. Secret scalar is zeroed immediately after each sign.
public final class LocalAgentIdentity: Sendable {
    public let npub: String
    public let publicKeyHex: String
    private let secretStore: LocalAgentSecretStore
    private let service: String
    private let account: String

    private init(publicKeyHex: String, secretStore: LocalAgentSecretStore, service: String, account: String) {
        self.publicKeyHex = publicKeyHex
        self.npub = NostrKeys.npub(publicKeyHex: publicKeyHex)!
        self.secretStore = secretStore
        self.service = service
        self.account = account
    }

    public static func loadOrCreate(
        existingNpub: String? = nil,
        importNsec: String? = nil,
        secretStore: LocalAgentSecretStore = KeychainLocalAgentSecretStore(),
        service: String = KeychainLocalAgentSecretStore.identityService,
        account: String = "agent-primary"
    ) throws -> LocalAgentIdentity {
        if let existingNpub {
            guard let hex = NostrKeys.publicKeyHex(npub: existingNpub) else {
                throw LocalAgentError.message("Invalid saved agent identity. Existing data preserved.")
            }
            if let existingScalar = try secretStore.read(service: service, account: account) {
                var scalar = existingScalar
                defer { scalar.resetBytes(in: 0..<scalar.count) }
                let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
                guard Data(key.xonly.bytes).hexString == hex else {
                    throw LocalAgentError.message("Stored agent key does not match persisted agent npub.")
                }
                return LocalAgentIdentity(publicKeyHex: hex, secretStore: secretStore, service: service, account: account)
            }
            throw LocalAgentError.message("Saved agent signing key unavailable. Unlock the original helper Keychain and retry.")
        } else if importNsec == nil, let existingScalar = try secretStore.read(service: service, account: account) {
            // Recover existing Keychain identity when local SQLite starts fresh (never overwrite an existing identity).
            var scalar = existingScalar
            defer { scalar.resetBytes(in: 0..<scalar.count) }
            let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
            let pubHex = Data(key.xonly.bytes).hexString
            return LocalAgentIdentity(publicKeyHex: pubHex, secretStore: secretStore, service: service, account: account)
        }
        var scalar: Data
        if let importNsec {
            guard let decoded = NostrKeys.secretKey(nsec: importNsec) else {
                throw LocalAgentError.message("Invalid agent nsec.")
            }
            scalar = decoded
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
                throw LocalAgentError.message("Secure random generator unavailable.")
            }
            scalar = Data(bytes)
            _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        defer { scalar.resetBytes(in: 0..<scalar.count) }
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
        let pubHex = Data(key.xonly.bytes).hexString
        try secretStore.insert(service: service, account: account, data: scalar)
        return LocalAgentIdentity(publicKeyHex: pubHex, secretStore: secretStore, service: service, account: account)
    }

    private func withSecretScalar<T>(_ body: (Data) throws -> T) throws -> T {
        guard var scalar = try secretStore.read(service: service, account: account) else {
            throw LocalAgentError.message("Agent signing key is unavailable in host Keychain.")
        }
        defer { scalar.resetBytes(in: 0..<scalar.count) }
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
        guard Data(key.xonly.bytes).hexString == publicKeyHex else {
            throw LocalAgentError.message("Agent Keychain identity mismatch.")
        }
        return try body(scalar)
    }

    public static func randomNonceHex() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, 16, &bytes) == errSecSuccess else {
            throw LocalAgentError.message("Secure random generator unavailable.")
        }
        return Data(bytes).hexString
    }

    /// Strict NIP-98 authorization header for NStack routes (includes unique nonce required by agent_notifications.v1).
    public func nstackAuthorization(
        url: URL,
        method: String,
        body: Data?,
        policy: AgentSigningPolicy,
        includeNonce: Bool = true
    ) throws -> String {
        try nstackAuthorization(url: url, method: method, payloadHash: body.flatMap { $0.isEmpty ? nil : SHA256Hex.of($0) },
                                policy: policy, includeNonce: includeNonce)
    }

    /// Same policy-checked NIP-98 header when only the body digest is known (host launch bridge).
    public func nstackAuthorization(
        url: URL,
        method: String,
        payloadHash: String?,
        policy: AgentSigningPolicy,
        includeNonce: Bool = true,
        createdAt: Int64? = nil
    ) throws -> String {
        let upper = method.uppercased()
        try policy.verifyNStackRequest(url: url, method: upper, payloadHash: payloadHash)
        var tags: [[String]] = [["u", url.absoluteString], ["method", upper]]
        if includeNonce {
            tags.append(["nonce", try Self.randomNonceHex()])
        }
        if let payloadHash {
            guard payloadHash.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                throw LocalAgentError.message("Invalid payload digest.")
            }
            tags.append(["payload", payloadHash])
        }
        let event = try withSecretScalar { scalar in
            try NostrSerialization.sign(template: NostrEventTemplate(kind: 27235, tags: tags, content: "",
                                                                     createdAt: createdAt ?? Int64(Date().timeIntervalSince1970)),
                                        secretScalar: scalar)
        }
        let encoded = try JSONEncoder().encode(event)
        return "Nostr " + encoded.base64EncodedString()
    }

    /// Exact NIP-98 authorization header for managed Tinfoil relay routes (`ai-service-v1.md` §2, frozen at `93a2951`).
    /// Includes a unique random `nonce` tag so same-second retries never collide on event id replay caches.
    public func managedRelayAuthorization(
        url: URL,
        method: String,
        ciphertextBody: Data?,
        policy: AgentSigningPolicy
    ) throws -> String {
        let upper = method.uppercased()
        try policy.verifyManagedRelayRequest(url: url, method: upper)
        var tags: [[String]] = [["u", url.absoluteString], ["method", upper], ["nonce", try Self.randomNonceHex()]]
        if let ciphertextBody, !ciphertextBody.isEmpty {
            tags.append(["payload", SHA256Hex.of(ciphertextBody)])
        }
        let event = try withSecretScalar { scalar in
            try NostrSerialization.sign(template: NostrEventTemplate(kind: 27235, tags: tags, content: ""), secretScalar: scalar)
        }
        let encoded = try JSONEncoder().encode(event)
        return "Nostr " + encoded.base64EncodedString()
    }

    func authorizeAvatar(npub: String, hash: String) throws -> NostrEvent {
        guard npub == self.npub, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LocalAgentError.message("Invalid avatar authorization.")
        }
        let now = Int64(Date().timeIntervalSince1970)
        let tags = [["t", "upload"], ["x", hash], ["server", "blossom.primal.net"], ["expiration", String(now + 120)]]
        return try withSecretScalar { scalar in
            try NostrSerialization.sign(template: .init(kind: 24242, tags: tags,
                content: "Upload this public agent avatar to Primal", createdAt: now), secretScalar: scalar)
        }
    }

    func signPublicNote(content: String) throws -> NostrEvent {
        try withSecretScalar { scalar in
            try NostrSerialization.sign(template: .init(kind: 1, tags: [], content: content,
                createdAt: Int64(Date().timeIntervalSince1970)), secretScalar: scalar)
        }
    }

    func managementReceipt(_ profile: ManagementProfile) throws -> NostrEvent {
        guard profile.target.agent == publicKeyHex, profile.status != "pending" else { throw ManagementProfile.Failure.invalid }
        return try withSecretScalar { scalar in
            try NostrSerialization.sign(template: .init(kind: ManagementProfile.kind, tags: ManagementProfile.tags,
                                                        content: profile.content()), secretScalar: scalar)
        }
    }

    func signProfile(content: String, createdAt: Int64) throws -> NostrEvent {
        try withSecretScalar { scalar in
            try NostrSerialization.sign(template: .init(kind: 0, tags: [], content: content, createdAt: createdAt), secretScalar: scalar)
        }
    }

    /// Exact kind 33358 message instruction event requested through the CLI host bridge.
    /// Content is the body byte-for-byte. Tags follow the shared order with optional fields omitted.
    public func messageInstructionEvent(body: String, workspaceId: String, channelId: String, threadId: String?,
                                        messageId: String?, revision: Int?, mentionsHash: String?,
                                        createdAt: Int64) throws -> NostrEvent {
        guard isLowercaseUUID(workspaceId), isLowercaseUUID(channelId),
              [threadId, messageId].allSatisfy({ $0.map(isLowercaseUUID) ?? true }),
              revision.map({ $0 >= 0 }) ?? true,
              mentionsHash.map({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }) ?? true,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf8.count <= 64_000 else {
            throw LocalAgentError.message("Chat instruction signer denied route or body.")
        }
        var tags: [[String]] = [
            ["protocol", "flightdeck_pg_message_instruction"],
            ["body_sha256", SHA256Hex.of(body)],
            ["workspace_id", workspaceId],
            ["channel_id", channelId],
        ]
        if let threadId { tags.append(["thread_id", threadId]) }
        if let messageId { tags.append(["message_id", messageId]) }
        if let revision { tags.append(["revision", String(revision)]) }
        if let mentionsHash { tags.append(["mentions_sha256", mentionsHash]) }
        return try withSecretScalar { scalar in
            try NostrSerialization.sign(template: NostrEventTemplate(kind: 33358, tags: tags, content: body, createdAt: createdAt),
                                        secretScalar: scalar)
        }
    }

    public static let devicePrimaryAccount = "device-primary"

    /// Loads or creates the hosting device's persistent Nostr secp256k1 identity (`device-primary`).
    /// Never shares or touches the human owner's vault; fails closed if a pinned `existingNpub` key is missing.
    public static func loadOrCreateDeviceIdentity(
        existingNpub: String? = nil,
        secretStore: LocalAgentSecretStore = KeychainLocalAgentSecretStore()
    ) throws -> LocalAgentIdentity {
        try loadOrCreate(
            existingNpub: existingNpub,
            secretStore: secretStore,
            service: KeychainLocalAgentSecretStore.identityService,
            account: devicePrimaryAccount
        )
    }

    /// Strict direct NIP-98 authorization for `/api/v5/agent-control` (used by `device_npub`).
    public func controlPlaneAuthorization(
        url: URL,
        method: String,
        body: Data?,
        allowedOrigins: Set<String>
    ) throws -> String {
        let origin = try AgentSigningPolicy.normalizedOrigin(url)
        guard allowedOrigins.contains(origin) else {
            throw LocalAgentError.message("Control plane signer denied unapproved origin: \(origin)")
        }
        let path = url.path
        guard !path.contains(".."), !path.contains("//"),
              path == "/api/v5/agent-control" || path.hasPrefix("/api/v5/agent-control/") else {
            throw LocalAgentError.message("Control plane signer denied non-control-plane path: \(path)")
        }
        let upper = method.uppercased()
        var tags: [[String]] = [
            ["u", url.absoluteString],
            ["method", upper],
            ["nonce", try Self.randomNonceHex()],
        ]
        if let body {
            tags.append(["payload", SHA256Hex.of(body)])
        } else if ["POST", "PUT", "PATCH"].contains(upper) {
            tags.append(["payload", SHA256Hex.of(Data())])
        }
        let event = try withSecretScalar { scalar in
            try NostrSerialization.sign(template: NostrEventTemplate(kind: 27235, tags: tags, content: ""), secretScalar: scalar)
        }
        let encoded = try JSONEncoder().encode(event)
        return "Nostr " + encoded.base64EncodedString()
    }

    /// Unwraps `K(epoch)` for `nstack-agent-cp-v1` using the device's own secret key (zeroed immediately after).
    public func unwrapControlPlaneKey(
        _ wrapped: String,
        ownerNpub: String,
        epoch: Int,
        wrapperNpub: String
    ) throws -> Data {
        try withSecretScalar { scalar in
            try AgentControlCrypto.unwrapKey(
                wrapped,
                ownerNpub: ownerNpub,
                epoch: epoch,
                wrapperNpub: wrapperNpub,
                recipientSecret: scalar
            )
        }
    }

    /// Signs a kind `33362` proof event over an encrypted control-plane slot envelope.
    public func signControlPlaneSlotProof(
        envelope: AgentControlEnvelope,
        ownerNpub: String,
        slot: AgentControlSlot,
        subjectId: String,
        rev: Int64,
        deviceNpub: String? = nil,
        desiredMode: AgentControlDesiredProofMode? = nil
    ) throws -> AgentControlProofEvent {
        try withSecretScalar { scalar in
            try AgentControlCrypto.signSlotProof(
                envelope: envelope,
                ownerNpub: ownerNpub,
                slot: slot,
                subjectId: subjectId,
                rev: rev,
                deviceNpub: deviceNpub,
                desiredMode: desiredMode,
                secretScalar: scalar
            )
        }
    }

    func openWorkspaceKey(_ wrapped: String, wrapper: String, workspace: String, epoch: Int) throws -> Data {
        guard let peer = NostrKeys.publicKeyHex(npub: wrapper) else { throw LocalAgentError.message("Invalid workspace key sender.") }
        return try withSecretScalar { scalar in
            let key = try NIP44.conversationKey(secret: scalar, peer: peer)
            let text = try NIP44.decryptStrict(wrapped, key: key)
            return try SyncCipher.parseWrapPlaintext(text, workspaceId: workspace, epoch: epoch)
        }
    }

    /// Canonical SHA-256 hex of structured message mentions matching NStack `canonicalMentionsSha256`.
    static func canonicalMentionsSha256(_ mentions: [[String: String]]) -> String {
        var seen: [String: (type: String, npub: String)] = [:]
        for entry in mentions {
            let type = (entry["type"] ?? "").lowercased()
            let npub = (entry["npub"] ?? "").lowercased()
            guard !type.isEmpty, !npub.isEmpty else { continue }
            seen["\(npub)\u{0000}\(type)"] = (type, npub)
        }
        let sorted = seen.values.sorted {
            $0.npub == $1.npub ? $0.type < $1.type : $0.npub < $1.npub
        }
        // Exact JSON key order `{"type":...,"npub":...}` to match NStack's `JSON.stringify([{type, npub}])`.
        let encoded = "[" + sorted.map { item in
            let typeJSON = (try? routineJSON(item.type)) ?? "\"\""
            let npubJSON = (try? routineJSON(item.npub)) ?? "\"\""
            return "{\"type\":\(typeJSON),\"npub\":\(npubJSON)}"
        }.joined(separator: ",") + "]"
        return SHA256Hex.of(encoded)
    }

    /// Route-bound kind 33358 chat instruction signature for same-thread replies and structured mentions.
    public func chatInstructionSignature(
        body: String,
        workspaceId: String,
        channelId: String,
        threadId: String?,
        mentions: [[String: String]] = []
    ) throws -> [String: Any] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLowercaseUUID(workspaceId), isLowercaseUUID(channelId),
              threadId == nil || isLowercaseUUID(threadId!),
              !trimmed.isEmpty, trimmed.utf8.count <= 64_000 else {
            throw LocalAgentError.message("Chat instruction signer denied route or body.")
        }
        let hash = SHA256Hex.of(trimmed)
        var tags: [[String]] = [
            ["protocol", "flightdeck_pg_message_instruction"],
            ["body_sha256", hash],
            ["workspace_id", workspaceId],
            ["channel_id", channelId],
        ]
        if let threadId { tags.append(["thread_id", threadId]) }
        if !mentions.isEmpty {
            tags.append(["mentions_sha256", Self.canonicalMentionsSha256(mentions)])
        }
        let event = try withSecretScalar { scalar in
            try NostrSerialization.sign(template: NostrEventTemplate(kind: 33358, tags: tags, content: trimmed), secretScalar: scalar)
        }
        return [
            "version": 1,
            "protocol": "flightdeck_pg_message_instruction",
            "kind": 33358,
            "signer_npub": npub,
            "body_sha256": hash,
            "nostr_event": event.jsonObject,
        ]
    }
}


extension AgentSigningPolicy {
    /// GET-only workspace routes for scope, thread, message, document and file reads.
    /// Every identifier must be a lowercase UUID.
    static func isCLIReadRoute(_ sub: String) -> Bool {
        let parts = sub.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[0].isEmpty else { return false }
        switch parts.count {
        case 2: return parts[1] == "scopes"
        case 3: return ["threads", "messages", "docs", "files"].contains(parts[1]) && isLowercaseUUID(parts[2])
        case 4:
            guard isLowercaseUUID(parts[2]) else { return false }
            switch parts[1] {
            case "scopes": return ["channels", "tasks"].contains(parts[3])
            case "docs": return ["body", "comments"].contains(parts[3])
            case "files": return parts[3] == "object"
            default: return false
            }
        default: return false
        }
    }

    static let emptyBodySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// Exactly the CLI's Tower record-sync protocol v2 calls (`core/remote-sync.mjs`), each with
    /// `protocol_version=2` and nothing broader:
    /// - `GET /record-sync?protocol_version=2&client_id={uuid}[&cursor={uuid}][&limit=1…200]` (page)
    /// - `POST /record-sync/clients/{uuid}` with an empty body (register)
    /// - `GET /record-sync/clients/{uuid}` with no body (checkpoint read)
    /// - `POST /record-sync/clients/{uuid}/ack` with a body (acknowledge)
    /// - `DELETE /record-sync/clients/{uuid}` with no body (retire)
    /// Priority, repair, repair-manifest, context, adoption, large-record chunks and protocol v1 stay denied.
    static func isCLIRecordSync(method: String, sub: String, url: URL, payloadHash: String?) -> Bool {
        let parts = sub.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[0].isEmpty, parts[1] == "record-sync",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedPath == components.path, !components.path.hasSuffix("/"),
              let query = cliQuery(url) else { return false }
        switch parts.count {
        case 2:
            guard method == "GET", payloadHash == nil,
                  Set(query.keys).isSubset(of: ["protocol_version", "client_id", "cursor", "limit"]),
                  query["protocol_version"] == "2", let client = query["client_id"], isRecordClientId(client)
            else { return false }
            if let cursor = query["cursor"], !isLowercaseUUID(cursor) { return false }
            if let limit = query["limit"] {
                guard limit.wholeMatch(of: /[1-9][0-9]{0,2}/) != nil, let value = Int(limit), value <= 200 else { return false }
            }
            return true
        case 4, 5:
            guard parts[2] == "clients", isRecordClientId(parts[3]),
                  query.count == 1, query["protocol_version"] == "2" else { return false }
            if parts.count == 5 { return parts[4] == "ack" && method == "POST" && payloadHash != nil }
            switch method {
            case "POST": return payloadHash == emptyBodySHA256
            case "GET", "DELETE": return payloadHash == nil
            default: return false
            }
        default: return false
        }
    }

    /// Query items as a map, or nil when any name repeats, is empty or anything needs percent-decoding.
    static func cliQuery(_ url: URL) -> [String: String]? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var map: [String: String] = [:]
        for item in components.percentEncodedQueryItems ?? [] {
            guard !item.name.isEmpty, map[item.name] == nil, let value = item.value,
                  !item.name.contains("%"), !value.contains("%"), !value.contains("+") else { return nil }
            map[item.name] = value
        }
        return map
    }

    /// Tower record client ids are canonical lowercase UUIDs other than the nil UUID.
    static func isRecordClientId(_ value: String) -> Bool {
        isLowercaseUUID(value) && value != "00000000-0000-0000-0000-000000000000"
    }

    /// Exact idempotent 1:1 DM channel route: `POST /scopes/{uuid}/channels`.
    static func isDMChannelEnsure(_ sub: String) -> Bool {
        let parts = sub.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 4 && parts[0].isEmpty && parts[1] == "scopes" && isLowercaseUUID(parts[2]) && parts[3] == "channels"
    }

    /// Exactly the two Tower agent-activity producer routes: `PUT /agent-activities/{uuid}` and `POST /agent-activities/{uuid}/lease`.
    static func isAgentActivityWrite(method: String, sub: String) -> Bool {
        let parts = sub.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "agent-activities", isLowercaseUUID(parts[2]) else { return false }
        if parts.count == 3 { return method.uppercased() == "PUT" }
        return parts.count == 4 && parts[3] == "lease" && method.uppercased() == "POST"
    }
}

extension LocalAgentIdentity {
    func ledgerRequest(_ action: LedgerQuery, scope: RoutineAuthority,
                       binding: WorkspaceEnrollmentBinding) throws -> URLRequest {
        guard npub == scope.executor, binding.enabled, binding.agentNpub == npub,
              binding.origin == scope.origin, binding.appNpub == scope.app, binding.workspaceId == scope.workspace
        else { throw RoutineError.unsupportedAuthority }
        let (url, data) = try action.request(scope)
        let tags = [["u", url.absoluteString], ["method", "POST"], ["payload", SHA256Hex.of(data)],
                    ["nonce", try Self.randomNonceHex()]]
        let event = try withSecretScalar {
            try NostrSerialization.sign(template: .init(kind: 27235, tags: tags, content: ""), secretScalar: $0)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(), forHTTPHeaderField: "Authorization")
        return request
    }

    func authorizeRoutine<Store: InstallationProver>(_ consent: RoutineConsent, head: RoutineAuthority.Head,
        inline: Data?, installation: Store, currentConsent: () throws -> RoutineConsent?,
        currentHead: () throws -> RoutineAuthority.Head) throws -> RoutineAuthorization {
        guard npub == consent.scope.executor else { throw RoutineError.unsupportedAuthority }
        return try RoutineAuthentication(scope: consent.scope, head: head).authorize(
            consent.operation, occurrence: consent.occurrence, requested: consent.scope, inline: inline,
            installation: installation, executor: { template in
                try withSecretScalar { try NostrSerialization.sign(template: template, secretScalar: $0) }
            }, consent: currentConsent, currentHead: currentHead)
    }
}

extension LocalAgentIdentity {
    func assetRequest(_ action: RoutineAction, scope: RoutineAuthority,
                      binding: WorkspaceEnrollmentBinding) throws -> URLRequest {
        guard action.kind != .trigger_routine, isLowercaseUUID(action.target), isLowercaseUUID(scope.workspace),
              scope.executor == npub, binding.agentNpub == npub, binding.enabled, binding.origin == scope.origin,
              binding.workspaceId == scope.workspace, binding.appNpub == scope.app,
              let origin = URL(string: scope.origin), origin.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(origin) == scope.origin else { throw RoutineError.unsupportedAuthority }
        let path = action.kind == .document ? "docs/\(action.target)/body" : "files/\(action.target)/object"
        let url = origin.appendingPathComponent("api/v4/flightdeck-pg/workspaces/\(scope.workspace)/" + path)
        let tags = [["u", url.absoluteString], ["method", "GET"], ["nonce", try Self.randomNonceHex()]]
        let event = try withSecretScalar {
            try NostrSerialization.sign(template: .init(kind: 27235, tags: tags, content: ""), secretScalar: $0)
        }
        var request = URLRequest(url: url)
        request.setValue("Nostr " + (try JSONEncoder().encode(event)).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue(scope.app, forHTTPHeaderField: "x-flightdeck-pg-app-npub")
        return request
    }
}

// The installation has a separate workspace device principal. The host exposes only
// typed enrollment and execution operations, never a generic signing RPC.
struct RoutineMachine: InstallationProver, Sendable {
    static let suite = "nostr-v1"
    private let identity: LocalAgentIdentity
    var publicKey: String { identity.publicKeyHex }
    var fingerprint: String { SHA256Hex.of(Data(hexString: publicKey)!) }

    private static let account = "routine-installation-v1"
    private static let pin = "routine-installation-npub-v1"

    // Only a missing scalar is recoverable here. Never erase a mismatched
    // or unreadable key. The authenticated desktop verifies revocation first.
    static func enrolledFingerprint(in store: LocalAgentSecretStore) throws -> String? {
        let service = KeychainLocalAgentSecretStore.identityService
        guard let saved = try store.read(service: service, account: pin),
              let key = NostrKeys.publicKeyHex(npub: String(decoding: saved, as: UTF8.self)),
              let bytes = Data(hexString: key) else { return nil }
        return SHA256Hex.of(bytes)
    }

    static func missingFingerprint(in store: LocalAgentSecretStore) throws -> String? {
        let service = KeychainLocalAgentSecretStore.identityService
        guard let saved = try store.read(service: service, account: pin),
              let key = NostrKeys.publicKeyHex(npub: String(decoding: saved, as: UTF8.self)),
              let bytes = Data(hexString: key),
              try store.read(service: service, account: account) == nil else { return nil }
        return SHA256Hex.of(bytes)
    }

    static func replaceMissing(in store: LocalAgentSecretStore, revoked: String) throws -> RoutineMachine {
        guard try missingFingerprint(in: store) == revoked else { throw RoutineError.unsupportedAuthority }
        try store.delete(service: KeychainLocalAgentSecretStore.identityService, account: pin)
        return try RoutineMachine(store: store)
    }

    init(store: LocalAgentSecretStore) throws {
        // Adopt the original build 318 key in place. Once pinned, a missing
        // or replaced scalar must never silently create a new installation.
        let service = KeychainLocalAgentSecretStore.identityService
        let pin = Self.pin
        let saved = try store.read(service: service, account: pin)
        identity = try LocalAgentIdentity.loadOrCreate(
            existingNpub: saved.map { String(decoding: $0, as: UTF8.self) },
            secretStore: store, account: Self.account)
        let expected = Data(identity.npub.utf8)
        if saved == nil { try store.insert(service: service, account: pin, data: expected) }
        guard try store.read(service: service, account: pin) == expected else {
            throw RoutineError.unsupportedAuthority
        }
    }

    func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void) throws -> Data {
        // A Nostr installation must never sign a legacy DER challenge.
        throw RoutineError.unsupportedAuthority
    }

    func manualReceipt(_ content: String) throws -> Data {
        guard (content.hasPrefix("ambulando.manual.v1/") || content.hasPrefix("ambulando.start.v2/")),
              content.utf8.count < 160 else {
            throw RoutineError.unsupportedAuthority
        }
        return try JSONEncoder().encode(identity.signMachineProof(content, timestamp: Int64(Date().timeIntervalSince1970)))
    }

    func signStartReceipt(_ content: String) throws -> NostrEvent {
        guard content.hasPrefix("ambulando.start.v2/"), content.utf8.count < 160 else {
            throw RoutineError.unsupportedAuthority
        }
        return try identity.signMachineProof(content, timestamp: Int64(Date().timeIntervalSince1970))
    }

    /// Headless NIP-44 decryption of `sealed_inputs` encrypted by `senderPublicKeyHex` to `RoutineMachine.publicKey`.
    func openSealedInputs(_ box: String, senderPublicKeyHex: String) throws -> Data {
        guard NIP44.isHexPublicKey(senderPublicKeyHex) else { throw RoutineError.unsupportedAuthority }
        return try identity.openNIP44(box, peerPublicKeyHex: senderPublicKeyHex)
    }

    /// Headless NIP-44 encryption of `sealed_answer` from `RoutineMachine` to `recipientNpub`.
    func sealAnswer(_ plaintext: Data, recipientNpub: String) throws -> String {
        guard let peer = NostrKeys.publicKeyHex(npub: recipientNpub), NIP44.isHexPublicKey(peer) else {
            throw RoutineError.unsupportedAuthority
        }
        return try identity.sealNIP44(plaintext, peerPublicKeyHex: peer)
    }

    func proof(service: String, workspace: String, app: String, signer: String,
               intent: [String: String], timestamp: Int64) throws -> RoutineObject {
        guard ["enroll", "claim", "complete"].contains(intent["action"]),
              [service, app, signer].allSatisfy(NostrKeys.isValidNpub),
              signer != identity.npub, isLowercaseUUID(workspace) else { throw RoutineError.unsupportedAuthority }
        return try signedProof(service: service, workspace: workspace, app: app, signer: signer,
                               intent: intent, timestamp: timestamp)
    }

    private func signedProof(service: String, workspace: String, app: String, signer: String,
                             intent: RoutineObject, timestamp: Int64, wrapper: Bool = false) throws -> RoutineObject {
        let canonical: [Any] = [wrapper ? "nstack.device.v1" : "nstack.execution.v1", service, workspace, app, signer, intent]
        let content = SHA256Hex.of(Data(try routineJSON(canonical).utf8))
        let event = try identity.signMachineProof(content, timestamp: timestamp)
        guard event.pubkey == publicKey, NostrSerialization.verify(event),
              let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? RoutineObject
        else { throw RoutineError.unsupportedAuthority }
        return object
    }

    func enroll(_ request: RoutineEnrollment) throws -> Data {
        guard request.fingerprint == fingerprint, isLowercaseUUID(request.channel),
              isLowercaseUUID(request.actor) else { throw RoutineError.unsupportedAuthority }
        let intent = ["action": "enroll", "channel_id": request.channel, "executor_id": request.actor,
                      "device_suite": Self.suite, "public_key": publicKey, "verified_fingerprint": fingerprint]
        let event = try proof(service: request.service, workspace: request.workspace, app: request.app,
            signer: request.signer, intent: intent, timestamp: Int64(Date().timeIntervalSince1970))
        return try JSONSerialization.data(withJSONObject: ["intent": intent, "proof": event], options: .sortedKeys)
    }
}

extension LocalAgentIdentity {
    fileprivate func signMachineProof(_ content: String, timestamp: Int64) throws -> NostrEvent {
        try withSecretScalar {
            try NostrSerialization.sign(template: .init(kind: 27236, tags: [], content: content, createdAt: timestamp),
                                        secretScalar: $0)
        }
    }

    fileprivate func openNIP44(_ payload: String, peerPublicKeyHex: String) throws -> Data {
        try withSecretScalar { scalar in
            let key = try NIP44.conversationKey(secret: scalar, peer: peerPublicKeyHex)
            let text = try NIP44.decryptStrict(payload, key: key)
            return Data(text.utf8)
        }
    }

    fileprivate func sealNIP44(_ plaintext: Data, peerPublicKeyHex: String) throws -> String {
        try withSecretScalar { scalar in
            let key = try NIP44.conversationKey(secret: scalar, peer: peerPublicKeyHex)
            return try NIP44.encryptStrict(String(decoding: plaintext, as: UTF8.self), key: key)
        }
    }
}

public struct WorkspaceDeviceEnrollment: Codable, Sendable {
    let service, workspace, app, signer, name, fingerprint, nonce: String

    public init(service: String, workspace: String, app: String, signer: String, name: String, fingerprint: String, nonce: String) {
        self.service = service
        self.workspace = workspace
        self.app = app
        self.signer = signer
        self.name = name
        self.fingerprint = fingerprint
        self.nonce = nonce
    }
}

extension RoutineMachine {
    func enrollWorkspace(_ request: WorkspaceDeviceEnrollment) throws -> Data {
        guard request.fingerprint == fingerprint, !request.name.isEmpty, request.name.utf16.count <= 80,
              request.nonce.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              request.name == request.name.trimmingCharacters(in: .whitespacesAndNewlines),
              request.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RoutineError.unsupportedAuthority
        }
        let intent = ["action": "enroll", "name": request.name, "public_key": publicKey, "nonce": request.nonce,
                      "verified_fingerprint": fingerprint, "device_suite": Self.suite]
        let proof = try proof(service: request.service, workspace: request.workspace, app: request.app,
                              signer: request.signer, intent: intent, timestamp: Int64(Date().timeIntervalSince1970))
        return Data(try routineJSON(["intent": intent, "proof": proof]).utf8)
    }

    private func checkDevice(_ scope: RoutineAuthority) throws {
        guard scope.workspaceDevice == true, scope.suite == Self.suite, scope.installation == publicKey,
              scope.fingerprint == fingerprint, identity.npub != scope.owner, identity.npub != scope.executor,
              [scope.service, scope.app, scope.owner, scope.executor].allSatisfy(NostrKeys.isValidNpub),
              [scope.workspace, scope.channel, scope.binding].allSatisfy(isLowercaseUUID)
        else { throw RoutineError.unsupportedAuthority }
    }

    func transitionProof(scope: RoutineAuthority, intent: [String: String], timestamp: Int64) throws -> RoutineObject {
        try checkDevice(scope)
        try scope.checkPins(intent)
        guard ["claim", "complete"].contains(intent["action"]) else { throw RoutineError.unsupportedAuthority }
        return try signedProof(service: scope.service, workspace: scope.workspace, app: scope.app,
                               signer: identity.npub, intent: intent, timestamp: timestamp)
    }

    private static let readableRoutineTables: Set<String> = ["routines"]

    enum Operation {
        case discover
        case query(LedgerQuery)
        case transition(RoutineAuthorization)
        case input(RoutineAction)
        case tableRow(table: String, id: String)
    }

    func workspaceRequest(origin: String, service: String, workspace: String, app: String,
                          binding: String, path: String, body: RoutineObject,
                          manifest: String = RoutineTool.digest) throws -> URLRequest {
        guard let originURL = URL(string: origin), originURL.scheme == "https",
              try AgentSigningPolicy.normalizedOrigin(originURL) == origin,
              [service, app].allSatisfy(NostrKeys.isValidNpub),
              [workspace, binding].allSatisfy(isLowercaseUUID), RoutineTool.acceptedDigests.contains(manifest)
        else { throw RoutineError.unsupportedAuthority }
        let base = originURL.appendingPathComponent("api/v5/workspaces/\(workspace)/apps/\(app)/execution")
        let nonce = try LocalAgentIdentity.randomNonceHex() + LocalAgentIdentity.randomNonceHex()
        let intent: RoutineObject = ["binding_id": binding, "path": path, "body": body,
                                     "manifest_sha256": manifest, "nonce": nonce]
        let proof = try signedProof(service: service, workspace: workspace, app: app,
                                    signer: identity.npub, intent: intent, timestamp: Int64(Date().timeIntervalSince1970), wrapper: true)
        var request = URLRequest(url: base.appendingPathComponent("device"))
        request.httpMethod = "POST"
        request.httpBody = Data(try routineJSON(["intent": intent, "proof": proof]).utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func request(_ operation: Operation, scope: RoutineAuthority, manifest: String = RoutineTool.digest) throws -> URLRequest {
        try checkDevice(scope)
        let (base, _) = try LedgerQuery.inspect.request(scope)
        let path: String
        let body: RoutineObject
        switch operation {
        case .discover:
            path = "discover"
            body = [:]
        case .query(let query):
            let (url, data) = try query.request(scope)
            if url == base {
                path = "execution"
            } else {
                path = "execution/admission"
            }
            guard let fields = try JSONSerialization.jsonObject(with: data) as? RoutineObject
            else { throw RoutineError.unsupportedAuthority }
            body = fields
        case .transition(let auth):
            guard auth.authorization.isEmpty, auth.url == base,
                  let fields = try JSONSerialization.jsonObject(with: auth.body) as? RoutineObject,
                  let intent = fields["intent"] as? RoutineObject,
                  ["claim", "complete"].contains(intent["action"] as? String)
            else { throw RoutineError.unsupportedAuthority }
            try scope.checkPins(intent)
            path = "execution"
            body = fields
        case .input(let action):
            guard action.kind != .trigger_routine, isLowercaseUUID(action.target), action.revision > 0
            else { throw RoutineError.unsupportedAuthority }
            path = action.kind == .document ? "doc" : "file"
            body = ["channel_id": scope.channel, "id": action.target, "revision": String(action.revision)]
        case let .tableRow(table, id):
            guard Self.readableRoutineTables.contains(table), isLowercaseUUID(id)
            else { throw RoutineError.unsupportedAuthority }
            path = "tables/\(table)/rows/\(id)"
            body = [:]
        }
        return try workspaceRequest(origin: scope.origin, service: scope.service, workspace: scope.workspace,
                                    app: scope.app, binding: scope.binding, path: path, body: body, manifest: manifest)
    }
}

/// Tower accepts a device request only when it names the workspace's latest approved manifest, and a device key cannot read
/// capabilities to learn it. The host names the digest that last worked for that workspace and, on the neutral 404, tries the
/// other reviewed digest once. A denied attempt has no effect (the profile check runs before anything else), and every attempt
/// is signed afresh with its own nonce.
enum DeviceManifest {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: String] = [:]

    static func key(origin: String, workspace: String, app: String) -> String { origin + "|" + workspace + "|" + app }

    static func order(_ key: String, preferring hint: String? = nil) -> [String] {
        let known = lock.withLock { last[key] }
        let first = [known, hint, RoutineTool.digest].compactMap { $0 }.first { RoutineTool.acceptedDigests.contains($0) }!
        return [first] + RoutineTool.acceptedDigests.subtracting([first]).sorted()
    }

    static func remember(_ key: String, _ manifest: String) { lock.withLock { last[key] = manifest } }
    static func reset() { lock.withLock { last = [:] } }
}
