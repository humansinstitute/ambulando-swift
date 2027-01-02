import Darwin
import Foundation

public func canonicalFilesystemPath(_ path: String) -> String {
    guard let ptr = Darwin.realpath(path, nil) else {
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
    defer { free(ptr) }
    return String(cString: ptr)
}

public enum DesiredAgentState: String, Codable, Sendable, Equatable {
    case enabled
    case stopped
}

public enum ConnectionLifecycleState: String, Codable, Sendable, Equatable {
    case stopped
    case connecting
    case connected
    case reconnecting
    case offline
    case error
}

public enum FolderAccessMode: String, Codable, Sendable, Equatable {
    case readWrite = "read_write"
    case readOnly = "read_only"
}

public struct FolderGrant: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var path: String
    public var canonicalPath: String
    public var mode: FolderAccessMode
    public var grantedAt: Date

    public init(id: String = UUID().uuidString.lowercased(), path: String, mode: FolderAccessMode = .readWrite, grantedAt: Date = Date()) {
        self.id = id
        self.path = path
        self.canonicalPath = canonicalFilesystemPath(path)
        self.mode = mode
        self.grantedAt = grantedAt
    }
}

public enum InternetPermissionMode: String, Codable, Sendable, Equatable {
    case off
    case always
    case hours24 = "24h"
    case days7 = "7d"
}

public struct InternetPermissionGrant: Codable, Sendable, Equatable {
    public var mode: InternetPermissionMode
    public var grantedAt: Date?
    public var expiresAt: Date?
    public var revokedAt: Date?
    public var revision: Int

    public init(mode: InternetPermissionMode = .off, grantedAt: Date? = nil, expiresAt: Date? = nil, revokedAt: Date? = nil, revision: Int = 1) {
        self.mode = mode
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.revision = revision
    }

    public static func granted(_ mode: InternetPermissionMode, now: Date = Date(), previousRevision: Int = 0) -> InternetPermissionGrant {
        switch mode {
        case .off:
            return InternetPermissionGrant(mode: .off, grantedAt: nil, expiresAt: nil, revokedAt: now, revision: previousRevision + 1)
        case .always:
            return InternetPermissionGrant(mode: .always, grantedAt: now, expiresAt: nil, revokedAt: nil, revision: previousRevision + 1)
        case .hours24:
            return InternetPermissionGrant(mode: .hours24, grantedAt: now, expiresAt: now.addingTimeInterval(24 * 3600), revokedAt: nil, revision: previousRevision + 1)
        case .days7:
            return InternetPermissionGrant(mode: .days7, grantedAt: now, expiresAt: now.addingTimeInterval(7 * 24 * 3600), revokedAt: nil, revision: previousRevision + 1)
        }
    }

    public func revoked(now: Date = Date()) -> InternetPermissionGrant {
        InternetPermissionGrant(mode: .off, grantedAt: grantedAt, expiresAt: now, revokedAt: now, revision: revision + 1)
    }

    public func isCurrentlyAllowed(now: Date = Date()) -> Bool {
        if revokedAt != nil { return false }
        switch mode {
        case .off:
            return false
        case .always:
            return true
        case .hours24, .days7:
            guard let expiresAt else { return false }
            return now < expiresAt
        }
    }
}

public enum ProviderMode: String, Codable, Sendable, Equatable {
    case byoNumes = "byo_numes"
    case byoOpenRouter = "byo_openrouter"
    case byoCLISDK = "byo_cli_sdk"
    case managedTinfoil = "managed_tinfoil"

    public var usesRouter: Bool { self == .byoOpenRouter || self == .byoNumes }

    public var requiresAmbulandoBillingAccount: Bool {
        self == .managedTinfoil
    }
}

public enum BYOCLIKind: String, CaseIterable, Codable, Sendable, Equatable {
    case claudeCode = "claude_code"
    case codex = "codex"
    case openCode = "opencode"
    case antigravity

    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .openCode: "OpenCode"
        case .antigravity: "Antigravity"
        }
    }

    public var localStatePaths: [String] {
        switch self {
        case .codex: [".codex"]
        case .claudeCode: [".claude", ".claude.json"]
        case .openCode: [".config/opencode", ".local/share/opencode", ".local/state/opencode", ".cache/opencode"]
        case .antigravity: [".gemini/antigravity-cli"]
        }
    }

    var binary: String {
        switch self {
        case .claudeCode: "claude"
        case .antigravity: "agy"
        default: rawValue
        }
    }
}

public struct ProviderConfiguration: Codable, Sendable, Equatable {
    public static let managedDefault = Self(mode: .managedTinfoil, modelId: "gpt-oss-120b",
                                            tinfoilRelayOrigin: "https://ambulando-ai.a.otherstuff.ai")

    public var mode: ProviderMode
    public var modelId: String
    // Optional for configurations saved before the provider picker remembered separate models.
    private var previousTinfoilModel: String?
    private var previousNumesModel: String?
    private var previousOpenRouterModel: String?
    public var routerContext: Int?

    public func switching(to target: ProviderMode) -> Self {
        guard target != mode else { return self }
        var next = self
        if mode == .managedTinfoil { next.previousTinfoilModel = modelId }
        if mode == .byoOpenRouter { next.previousOpenRouterModel = modelId }
        if mode == .byoNumes { next.previousNumesModel = modelId }
        next.routerContext = nil
        next.mode = target
        switch target {
        case .managedTinfoil:
            next.modelId = next.previousTinfoilModel ?? Self.managedDefault.modelId
            next.tinfoilRelayOrigin = Self.managedDefault.tinfoilRelayOrigin
        case .byoNumes: next.modelId = next.previousNumesModel ?? ""
        case .byoOpenRouter: next.modelId = next.previousOpenRouterModel ?? Self().modelId
        case .byoCLISDK: break
        }
        return next
    }

    public var openRouterBaseURL: String
    public var cliKind: BYOCLIKind?
    public var cliExecutablePath: String?
    public var tinfoilRelayOrigin: String?
    public var managedWorkspace: String?
    public var managedBoundary: String?
    public var spendingGeneration: UUID?
    public var spendingRevision: UInt64?
    public var spendingReceipt: String?
    public var spendingTerm: SpendingTerm?
    public var spendingUntil: Date?
    public var spendingRevoked: Bool?
    public var automaticGrant: Bool?
    public var tinfoilGrantId: String?
    public var tinfoilPayerAccountId: String?
    // Missing on legacy agents. An explicit opt-out must survive reload.
    private var approveAll: Bool?
    public var defaultApproveAll: Bool {
        get { approveAll == true }
        set { approveAll = newValue }
    }

    func implicitAntigravityApproval(jobKind: String, remote: Bool, trustedTrigger: Bool) -> Bool {
        cliKind == .antigravity && approveAll == nil && jobKind == "chat"
            && !remote && unrestrictedLocalExecution && trustedTrigger
    }
    // Legacy unrestrictedLocalExecution was an implicit default, never consent.
    private var explicitUnrestrictedLocalAccess: Bool?
    public var unrestrictedLocalExecution: Bool {
        get { explicitUnrestrictedLocalAccess == true }
        set { explicitUnrestrictedLocalAccess = newValue ? true : nil }
    }
    // Optional storage keeps older local configurations decodable.
    private var configuredManagedCallLimit: Int?
    public static let defaultManagedCalls = 256
    public static let managedCallPresets = [64, 128, defaultManagedCalls, 512, 1024]
    // Largest integer that survives the JavaScript worker's JSON boundary.
    private static let maximumManagedCalls = 9_007_199_254_740_991
    public static func parseManagedCalls(_ text: String) -> Int? {
        guard text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(text), (1...maximumManagedCalls).contains(value) else { return nil }
        return value
    }

    public var managedCallLimit: Int {
        get { min(Self.maximumManagedCalls, max(1, configuredManagedCallLimit ?? Self.defaultManagedCalls)) }
        set { configuredManagedCallLimit = min(Self.maximumManagedCalls, max(1, newValue)) }
    }

    public init(
        mode: ProviderMode = .byoOpenRouter,
        modelId: String = "deepseek/deepseek-chat",
        openRouterBaseURL: String = "https://openrouter.ai/api/v1",
        cliKind: BYOCLIKind? = nil,
        cliExecutablePath: String? = nil,
        tinfoilRelayOrigin: String? = nil,
        tinfoilGrantId: String? = nil,
        tinfoilPayerAccountId: String? = nil,
        unrestrictedLocalExecution: Bool = false
    ) {
        self.mode = mode
        self.modelId = modelId
        self.openRouterBaseURL = openRouterBaseURL
        self.cliKind = cliKind
        self.cliExecutablePath = cliExecutablePath
        self.tinfoilRelayOrigin = tinfoilRelayOrigin
        self.tinfoilGrantId = tinfoilGrantId
        self.tinfoilPayerAccountId = tinfoilPayerAccountId
        self.unrestrictedLocalExecution = unrestrictedLocalExecution
    }
}

public struct WorkspaceEnrollmentBinding: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var origin: String
    public var workspaceId: String
    /// Legacy optional default Ambulando app npub (empty when unbound for multi-app enrolments).
    public var appNpub: String
    public var agentNpub: String
    public var consumerId: String
    public var subscriptionId: String?
    public var trustedAuthors: [String]
    public var allowedApps: [String]
    public var authorNonce: String?
    public var defaultAppNpub: String? { appNpub.isEmpty ? nil : appNpub }

    public func sameAuthority(as other: Self) -> Bool {
        var copy = self
        copy.cursor = other.cursor
        return copy == other
    }

    public var cursor: String?
    public var cursorGap: String?
    public var enabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, origin, workspaceId, appNpub, agentNpub, consumerId, subscriptionId
        case trustedAuthors, allowedApps, authorNonce, cursor, cursorGap, enabled
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        origin: String,
        workspaceId: String,
        appNpub: String = "",
        agentNpub: String,
        consumerId: String = "ambulando-mac-\(UUID().uuidString.lowercased())",
        subscriptionId: String? = nil,
        trustedAuthors: [String] = [],
        allowedApps: [String] = ["*"],
        cursor: String? = nil,
        cursorGap: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.origin = origin.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.workspaceId = workspaceId
        self.appNpub = appNpub
        self.agentNpub = agentNpub
        self.consumerId = consumerId
        self.subscriptionId = subscriptionId
        self.trustedAuthors = trustedAuthors
        self.allowedApps = allowedApps
        self.cursor = cursor
        self.cursorGap = cursorGap
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        origin = try c.decode(String.self, forKey: .origin)
        workspaceId = try c.decode(String.self, forKey: .workspaceId)
        appNpub = try c.decodeIfPresent(String.self, forKey: .appNpub) ?? ""
        agentNpub = try c.decode(String.self, forKey: .agentNpub)
        consumerId = try c.decode(String.self, forKey: .consumerId)
        subscriptionId = try c.decodeIfPresent(String.self, forKey: .subscriptionId)
        trustedAuthors = try c.decodeIfPresent([String].self, forKey: .trustedAuthors) ?? []
        allowedApps = try c.decodeIfPresent([String].self, forKey: .allowedApps) ?? ["*"]
        authorNonce = try c.decodeIfPresent(String.self, forKey: .authorNonce)
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        cursorGap = try c.decodeIfPresent(String.self, forKey: .cursorGap)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

extension LocalAgentJob {
    /// The helper returns newest first. Hide a previous result while the local request is in flight.
    public static func latestActivity(_ recent: [Self], submitting: Bool) -> Self? {
        submitting ? nil : recent.first
    }
}

public struct LocalAgentJob: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var bindingId: String
    public var kind: String
    public var prompt: String
    public var status: String
    public var result: String
    public var transcript: String
    public var errorCode: String?
    public var createdAt: Double
    public var updatedAt: Double
}

public struct LocalAgentOutboxItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var bindingId: String
    public var jobId: String
    public var targetKind: String
    public var channelId: String?
    public var threadId: String?
    public var taskId: String?
    public var originNotificationId: String?
    public var body: String
    public var status: String
    public var attempts: Int
    public var lastError: String?
}

public struct SideEffectJournalEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var jobId: String
    public var bindingId: String
    public var operationKey: String
    public var digest: String
    public var status: String
    public var result: String
}

public struct LocalAgentLogEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int64
    public var level: String
    public var category: String
    public var message: String
    public var createdAt: Double
}

public struct AgentHealthSnapshot: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    /// The helper bundle's `CFBundleVersion` (the Ambulando build it shipped in). Absent from helpers before build 248.
    public var build: String? = nil
    public var pid: Int32
    public var agentNpub: String
    public var desiredState: DesiredAgentState
    public var connectionState: ConnectionLifecycleState
    public var activeJobId: String?
    public var piDurableVersion: String?
    public var nodeVersion: String?
    public var internetAllowed: Bool
    public var internetMode: InternetPermissionMode
    public var internetExpiresAt: Date?
    public var providerMode: ProviderMode
    public var modelId: String
    public var enrolledWorkspaceCount: Int
    public var uncertainOutboxCount: Int
    public var interruptedJobCount: Int
    public var lastError: String?
    public var updatedAt: Date
}

/// Everything the Mac app's Local agent settings show, in one read (`GET /v1/state`). Secrets are never included: the
/// provider key is reported only as whether one is stored, with a masked hint.
public struct LocalAgentStateSnapshot: Codable, Sendable, Equatable {
    public var remoteProvisioned: Bool? = nil
    public var defaultDirectory: String? = nil
    public var health: AgentHealthSnapshot
    public var folders: [FolderGrant]
    public var internet: InternetPermissionGrant
    public var provider: ProviderConfiguration
    public var claudeTokenStored: Bool? = nil
    public var openRouterKeyStored: Bool
    public var bindings: [WorkspaceEnrollmentBinding]
    public var recentJobs: [LocalAgentJob]
    public var piRuntimeAvailable: Bool
    /// Installed agent CLIs the host found that Installed CLI mode can use without any Ambulando account.
    public var installedCLIs: [BYOCLIKind]
}

/// Local-only, one-use owner authorization. The host reconstructs every scope tag from its own binding.
public struct AuthorChange: Codable, Sendable {
    public let bindingId: String
    public let author: String
    public let allow: Bool
    public let proof: NostrEvent

    public init(bindingId: String, author: String, allow: Bool, proof: NostrEvent) {
        self.bindingId = bindingId
        self.author = author
        self.allow = allow
        self.proof = proof
    }

    public static let kind = 27235
    public static func tags(_ binding: WorkspaceEnrollmentBinding, nonce: String, author: String, allow: Bool) -> [[String]] {
        [["protocol", "ambulando-local-author-v1"], ["binding", binding.id], ["origin", binding.origin],
         ["workspace", binding.workspaceId], ["app", binding.appNpub], ["agent", binding.agentNpub],
         ["nonce", nonce], [allow ? "allow" : "revoke", author]]
    }
}

public enum SpendingTerm: String, Codable, Sendable, CaseIterable {
    case day = "24 hours", week = "7 days", threeWeeks = "21 days", forever = "Forever"

    public func deadline(from now: Date) -> Date? {
        switch self {
        case .day: now.addingTimeInterval(86400)
        case .week: now.addingTimeInterval(7 * 86400)
        case .threeWeeks: now.addingTimeInterval(21 * 86400)
        case .forever: nil
        }
    }
}

extension ProviderConfiguration {
    public func permitsSpending(at now: Date) -> Bool {
        guard spendingRevoked != true, tinfoilGrantId != nil else { return false }
        if let spendingUntil { return now < spendingUntil }
        return spendingTerm == .forever && automaticGrant == false
    }
}
