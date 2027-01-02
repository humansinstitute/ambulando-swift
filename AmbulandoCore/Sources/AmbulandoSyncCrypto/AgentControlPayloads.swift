import Foundation

// MARK: - Shared Encrypted Payload Schemas (Ambulando Spec §2)

/// Encrypted device metadata payload (`meta_enc`, slot `device`).
public struct AgentControlDeviceMetadata: Codable, Sendable, Equatable {
    public struct Capabilities: Codable, Sendable, Equatable {
        public var clis: [String]
        public var providers: [String]
        public var models: [String]

        public init(clis: [String] = [], providers: [String] = [], models: [String] = []) {
            self.clis = clis
            self.providers = providers
            self.models = models
        }
    }

    public var v: Int
    public var name: String
    public var platform: String
    public var hostVersion: String
    public var capabilities: Capabilities
    public var online: Bool
    public var seenAt: String

    enum CodingKeys: String, CodingKey {
        case v
        case name
        case platform
        case hostVersion = "host_version"
        case capabilities
        case online
        case seenAt = "seen_at"
    }

    public init(
        v: Int = 1,
        name: String,
        platform: String = "macos",
        hostVersion: String,
        capabilities: Capabilities = Capabilities(),
        online: Bool = true,
        seenAt: String = AgentControlCrypto.formatISO8601()
    ) {
        self.v = v
        self.name = name
        self.platform = platform
        self.hostVersion = hostVersion
        self.capabilities = capabilities
        self.online = online
        self.seenAt = seenAt
    }
}

public struct AgentControlFolderSpec: Codable, Sendable, Equatable {
    public var path: String
    public var mode: String

    public init(path: String, mode: String) {
        self.path = path
        self.mode = mode
    }
}

public struct AgentControlWorkspaceSpec: Codable, Sendable, Equatable {
    public var origin: String
    public var workspaceId: String
    public var trustedAuthors: [String]
    public var allowUnmentionedDM: Bool
    public var allowedApps: [String]

    enum CodingKeys: String, CodingKey {
        case origin
        case workspaceId = "workspace_id"
        case trustedAuthors = "trusted_authors"
        case allowUnmentionedDM = "allow_unmentioned_dm"
        case allowedApps = "allowed_apps"
    }

    public init(
        origin: String,
        workspaceId: String,
        trustedAuthors: [String] = [],
        allowUnmentionedDM: Bool = true,
        allowedApps: [String] = ["*"]
    ) {
        self.origin = origin
        self.workspaceId = workspaceId
        self.trustedAuthors = trustedAuthors
        self.allowUnmentionedDM = allowUnmentionedDM
        self.allowedApps = allowedApps
    }
}

public struct AgentControlSpendingSpec: Codable, Sendable, Equatable {
    public var mode: String

    public init(mode: String = "none") {
        self.mode = mode
    }
}

/// Encrypted agent desired configuration (`desired_enc`, slot `desired`).
public struct AgentControlDesiredPayload: Codable, Sendable, Equatable {
    public var v: Int
    public var agentId: String
    public var name: String
    public var displayName: String?
    public var about: String?
    public var avatarURL: String?
    public var instructions: String
    public var desiredState: String
    public var providerMode: String
    public var cliKind: String?
    public var modelId: String?
    public var workingFolder: String?
    public var hostFolders: [AgentControlFolderSpec]
    public var internetMode: String
    public var workspaces: [AgentControlWorkspaceSpec]
    public var spending: AgentControlSpendingSpec?

    enum CodingKeys: String, CodingKey {
        case v
        case agentId = "agent_id"
        case name
        case displayName = "display_name"
        case about
        case avatarURL = "avatar_url"
        case instructions
        case desiredState = "desired_state"
        case providerMode = "provider_mode"
        case cliKind = "cli_kind"
        case modelId = "model_id"
        case workingFolder = "working_folder"
        case hostFolders = "host_folders"
        case internetMode = "internet_mode"
        case workspaces
        case spending
    }

    public init(
        v: Int = 1,
        agentId: String,
        name: String,
        displayName: String? = nil,
        about: String? = nil,
        avatarURL: String? = nil,
        instructions: String = "",
        desiredState: String = "enabled",
        providerMode: String = "byo_cli_sdk",
        cliKind: String? = nil,
        modelId: String? = nil,
        workingFolder: String? = nil,
        hostFolders: [AgentControlFolderSpec] = [],
        internetMode: String = "off",
        workspaces: [AgentControlWorkspaceSpec] = [],
        spending: AgentControlSpendingSpec? = AgentControlSpendingSpec(mode: "none")
    ) {
        self.v = v
        self.agentId = agentId
        self.name = name
        self.displayName = displayName
        self.about = about
        self.avatarURL = avatarURL
        self.instructions = instructions
        self.desiredState = desiredState
        self.providerMode = providerMode
        self.cliKind = cliKind
        self.modelId = modelId
        self.workingFolder = workingFolder
        self.hostFolders = hostFolders
        self.internetMode = internetMode
        self.workspaces = workspaces
        self.spending = spending
    }
}

/// Encrypted agent reported runtime status (`reported_enc`, slot `reported`).
public struct AgentControlReportedPayload: Codable, Sendable, Equatable {
    public var v: Int
    public var agentId: String
    public var agentNpub: String?
    public var appliedDesiredRev: Int64
    public var pendingDesiredRev: Int64?
    public var pendingDesiredSigId: String?
    public var pendingReason: String?
    public var connectionState: String
    public var activeProviderMode: String?
    public var activeModelId: String?
    public var enrolledWorkspaces: [String]
    public var lastError: String?
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case v
        case agentId = "agent_id"
        case agentNpub = "agent_npub"
        case appliedDesiredRev = "applied_desired_rev"
        case pendingDesiredRev = "pending_desired_rev"
        case pendingDesiredSigId = "pending_desired_sig_id"
        case pendingReason = "pending_reason"
        case connectionState = "connection_state"
        case activeProviderMode = "active_provider_mode"
        case activeModelId = "active_model_id"
        case enrolledWorkspaces = "enrolled_workspaces"
        case lastError = "last_error"
        case updatedAt = "updated_at"
    }

    public init(
        v: Int = 1,
        agentId: String,
        agentNpub: String? = nil,
        appliedDesiredRev: Int64,
        pendingDesiredRev: Int64? = nil,
        pendingDesiredSigId: String? = nil,
        pendingReason: String? = nil,
        connectionState: String,
        activeProviderMode: String? = nil,
        activeModelId: String? = nil,
        enrolledWorkspaces: [String] = [],
        lastError: String? = nil,
        updatedAt: String = AgentControlCrypto.formatISO8601()
    ) {
        self.v = v
        self.agentId = agentId
        self.agentNpub = agentNpub
        self.appliedDesiredRev = appliedDesiredRev
        self.pendingDesiredRev = pendingDesiredRev
        self.pendingDesiredSigId = pendingDesiredSigId
        self.pendingReason = pendingReason
        self.connectionState = connectionState
        self.activeProviderMode = activeProviderMode
        self.activeModelId = activeModelId
        self.enrolledWorkspaces = enrolledWorkspaces
        self.lastError = lastError
        self.updatedAt = updatedAt
    }
}

// MARK: - Shared Validation & Host-Escalation Rules (Ambulando Spec §2)

public enum AgentControlValidationError: LocalizedError, Equatable, Sendable {
    case invalidVersion
    case agentIdMismatch
    case invalidName
    case credentialLeakDetected
    case invalidAvatarURL
    case invalidDesiredState
    case invalidInternetMode
    case invalidFolderPath(String)
    case duplicateFolderPath(String)
    case invalidFolderMode(String)
    case invalidWorkspace(String)
    case duplicateWorkspace(String)
    case invalidTrustedAuthor(String)
    case invalidAllowedApp(String)

    public var errorDescription: String? {
        switch self {
        case .invalidVersion: "Payload version must be 1."
        case .agentIdMismatch: "Payload agent_id does not match the target agent."
        case .invalidName: "Agent name must be 1 to 80 trimmed characters without control characters."
        case .credentialLeakDetected: "Rejected payload containing secret or credential material."
        case .invalidAvatarURL: "Avatar URL must be a plain HTTPS URL."
        case .invalidDesiredState: "desired_state must be 'enabled' or 'stopped'."
        case .invalidInternetMode: "internet_mode must be 'off', '24h', '7d', or 'always'."
        case .invalidFolderPath(let path): "Invalid folder path: \(path)"
        case .duplicateFolderPath(let path): "Duplicate canonical folder path: \(path)"
        case .invalidFolderMode(let mode): "Invalid folder access mode: \(mode)"
        case .invalidWorkspace(let detail): "Invalid workspace enrolment spec: \(detail)"
        case .duplicateWorkspace(let id): "Duplicate workspace enrolment: \(id)"
        case .invalidTrustedAuthor(let author): "Invalid trusted author npub: \(author)"
        case .invalidAllowedApp(let app): "Invalid allowed_apps entry: \(app)"
        }
    }
}

public enum AgentControlValidation {
    public static let internetModes = ["off", "24h", "7d", "always", "on"]
    public static let folderModes: Set<String> = ["read_only", "read_write"]
    public static let desiredStates: Set<String> = ["enabled", "stopped", "disabled"]

    private static let credentialPatterns = [
        #"(?i)\bnsec1[0-9a-z]{20,}"#,
        #"(?i)\bsk-(?:or-v1-|or-|proj-|live-|test-)?[A-Za-z0-9_-]{12,}"#,
        #"(?i)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"(?i)authorization\s*:\s*bearer\s+\S+"#,
    ]

    /// Canonical form of an absolute folder path, matching `sol/src/app-data/agents-contract.js`:
    /// absolute, 1..1024 UTF-8 bytes, no NUL, no `.` or `..` segments; repeated/trailing slashes collapse.
    public static func canonicalFolderPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let byteCount = path.utf8.count
        guard (1...1024).contains(byteCount) else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.contains(where: { $0 == "." || $0 == ".." }) { return nil }
        return "/" + parts.joined(separator: "/")
    }

    public static func containsCredentialLeak(_ text: String) -> Bool {
        credentialPatterns.contains { pattern in
            text.range(of: pattern, options: .regularExpression) != nil
        }
    }

    public static func normalizedOrigin(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            return nil
        }
        let isLocalLoopback = scheme == "http" && (host == "127.0.0.1" || host == "localhost")
        guard scheme == "https" || isLocalLoopback else { return nil }
        if let port = components.port, !(scheme == "https" && port == 443) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public static func internetRank(_ mode: String) -> Int? {
        switch mode {
        case "off": return 0
        case "24h": return 1
        case "7d": return 2
        case "always", "on": return 3
        default: return nil
        }
    }

    public static func validateDesired(_ payload: AgentControlDesiredPayload, expectedAgentId: String) throws {
        guard payload.v == 1 else { throw AgentControlValidationError.invalidVersion }
        guard AgentControlCrypto.isLowercaseUUID(expectedAgentId), payload.agentId == expectedAgentId else {
            throw AgentControlValidationError.agentIdMismatch
        }
        let trimmedName = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName == payload.name, trimmedName.count <= 80,
              !trimmedName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AgentControlValidationError.invalidName
        }
        let textFields = [payload.name, payload.displayName ?? "", payload.about ?? "", payload.instructions]
        if textFields.contains(where: containsCredentialLeak) {
            throw AgentControlValidationError.credentialLeakDetected
        }
        if let avatar = payload.avatarURL, !avatar.isEmpty {
            guard let comps = URLComponents(string: avatar),
                  comps.scheme?.lowercased() == "https",
                  comps.host?.isEmpty == false,
                  comps.user == nil, comps.password == nil, comps.fragment == nil else {
                throw AgentControlValidationError.invalidAvatarURL
            }
        }
        guard desiredStates.contains(payload.desiredState) else {
            throw AgentControlValidationError.invalidDesiredState
        }
        guard internetRank(payload.internetMode) != nil else {
            throw AgentControlValidationError.invalidInternetMode
        }
        if let workingFolder = payload.workingFolder, !workingFolder.isEmpty {
            guard canonicalFolderPath(workingFolder) != nil else {
                throw AgentControlValidationError.invalidFolderPath(workingFolder)
            }
        }
        var seenFolders = Set<String>()
        for folder in payload.hostFolders {
            guard let canonical = canonicalFolderPath(folder.path) else {
                throw AgentControlValidationError.invalidFolderPath(folder.path)
            }
            guard folderModes.contains(folder.mode) else {
                throw AgentControlValidationError.invalidFolderMode(folder.mode)
            }
            guard seenFolders.insert(canonical).inserted else {
                throw AgentControlValidationError.duplicateFolderPath(canonical)
            }
        }
        var seenWorkspaces = Set<String>()
        for ws in payload.workspaces {
            guard let origin = normalizedOrigin(ws.origin) else {
                throw AgentControlValidationError.invalidWorkspace("origin \(ws.origin)")
            }
            guard AgentControlCrypto.isLowercaseUUID(ws.workspaceId) else {
                throw AgentControlValidationError.invalidWorkspace("workspace_id \(ws.workspaceId)")
            }
            let key = "\(origin)|\(ws.workspaceId)"
            guard seenWorkspaces.insert(key).inserted else {
                throw AgentControlValidationError.duplicateWorkspace(ws.workspaceId)
            }
            var seenAuthors = Set<String>()
            for author in ws.trustedAuthors {
                guard AgentControlBech32.isValidLowercaseNpub(author), seenAuthors.insert(author).inserted else {
                    throw AgentControlValidationError.invalidTrustedAuthor(author)
                }
            }
            var seenApps = Set<String>()
            for app in ws.allowedApps {
                guard app == "*" || AgentControlBech32.isValidLowercaseNpub(app), seenApps.insert(app).inserted else {
                    throw AgentControlValidationError.invalidAllowedApp(app)
                }
            }
        }
    }

    /// Explicit host-escalation detector (`expandsAccess(applied, next)` per Ambulando Spec §2).
    /// Returns `true` if `next` widens access compared to `applied`:
    /// - wider `internet_mode` (`off < 24h < 7d < always`),
    /// - any new canonical folder path (no prefix coverage — a subfolder counts as new),
    /// - `read_only` -> `read_write` on an existing folder,
    /// - a new `working_folder` not already granted `read_write`,
    /// - any new workspace enrolment,
    /// - any new `trusted_authors` npub on an existing workspace,
    /// - widening `allow_unmentioned_dm` from `false` to `true`,
    /// - widening `allowed_apps` (adding a new app npub or expanding to `"*"`),
    /// - widening spending mode beyond `"none"`.
    /// Narrowing, removing, or reordering is never an expansion. Fails closed (`true`) on invalid paths/modes.
    public static func expandsAccess(applied: AgentControlDesiredPayload, next: AgentControlDesiredPayload) -> Bool {
        guard let appliedRank = internetRank(applied.internetMode),
              let nextRank = internetRank(next.internetMode) else {
            return true
        }
        if nextRank > appliedRank { return true }

        var appliedFolders: [String: String] = [:]
        for folder in applied.hostFolders {
            guard let canonical = canonicalFolderPath(folder.path) else { return true }
            appliedFolders[canonical] = folder.mode
        }
        for folder in next.hostFolders {
            guard let canonical = canonicalFolderPath(folder.path), folderModes.contains(folder.mode) else {
                return true
            }
            guard let existingMode = appliedFolders[canonical] else {
                return true
            }
            if existingMode == "read_only" && folder.mode == "read_write" {
                return true
            }
        }

        if let nextWorking = next.workingFolder, !nextWorking.isEmpty {
            guard let canonicalNext = canonicalFolderPath(nextWorking) else { return true }
            let canonicalApplied = applied.workingFolder.flatMap(canonicalFolderPath)
            if canonicalNext != canonicalApplied && appliedFolders[canonicalNext] != "read_write" {
                return true
            }
        }

        var appliedWorkspaces: [String: AgentControlWorkspaceSpec] = [:]
        for ws in applied.workspaces {
            guard let origin = normalizedOrigin(ws.origin) else { return true }
            appliedWorkspaces["\(origin)|\(ws.workspaceId)"] = ws
        }
        for ws in next.workspaces {
            guard let origin = normalizedOrigin(ws.origin) else { return true }
            let key = "\(origin)|\(ws.workspaceId)"
            guard let existing = appliedWorkspaces[key] else {
                return true
            }
            let existingAuthors = Set(existing.trustedAuthors)
            if ws.trustedAuthors.contains(where: { !existingAuthors.contains($0) }) {
                return true
            }
            if !existing.allowUnmentionedDM && ws.allowUnmentionedDM {
                return true
            }
            let existingApps = Set(existing.allowedApps)
            if !existingApps.contains("*") {
                if ws.allowedApps.contains("*") || ws.allowedApps.contains(where: { !existingApps.contains($0) }) {
                    return true
                }
            }
        }

        let appliedSpending = applied.spending?.mode ?? "none"
        let nextSpending = next.spending?.mode ?? "none"
        if nextSpending != "none" && nextSpending != appliedSpending {
            return true
        }

        return false
    }
}
