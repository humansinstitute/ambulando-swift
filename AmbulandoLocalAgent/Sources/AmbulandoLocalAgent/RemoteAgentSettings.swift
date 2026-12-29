import Foundation

/// Portable agent settings carried by a storage 7 edition, in host terms. Purpose, personality, AGENTS.md, memory,
/// files, keys and credentials are never part of it.
public struct PortableAgentSettings: Sendable, Equatable {
    public struct Folder: Sendable, Equatable {
        public let path: String
        public let mode: FolderAccessMode
        public init(path: String, mode: FolderAccessMode) { self.path = path; self.mode = mode }
    }

    public var name: String
    /// `pi` or a `BYOCLIKind` raw value.
    public var harness: String
    /// Empty: the harness default.
    public var modelId: String
    /// Trusted authors other than the workspace owner, who always stays first.
    public var instructors: [String]
    public var internet: InternetPermissionMode
    public var folders: [Folder]

    public init(name: String, harness: String, modelId: String, instructors: [String], internet: InternetPermissionMode, folders: [Folder]) {
        self.name = name
        self.harness = harness
        self.modelId = modelId
        self.instructors = instructors
        self.internet = internet
        self.folders = folders
    }
}

/// One existing host operation. Author changes still need the owner's local signature (`AuthorChange`).
public enum PortableSettingsChange: Sendable, Equatable {
    case name(String)
    case provider(ProviderConfiguration)
    case internet(InternetPermissionMode)
    case folders([FolderGrant])
    case author(String, allow: Bool)
}

/// A reason the machine refuses a requested edition; becomes the status reason. Nothing is installed or substituted.
public struct PortableSettingsRefusal: Error, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

extension LocalAgentStateSnapshot {
    /// The home-workspace binding: the one whose first trusted author is the workspace owner.
    public func homeBinding(workspaceId: String, owner: String) -> WorkspaceEnrollmentBinding? {
        bindings.first { $0.workspaceId == workspaceId && $0.enabled && $0.trustedAuthors.first == owner }
    }

    /// The agent's current portable settings as seen from `workspaceId` (for adoption and local previews). The agent's own
    /// base folder is local, not portable: it is never listed and never removed.
    public func portable(name: String, baseFolder: String?, workspaceId: String, owner: String) -> PortableAgentSettings {
        let base = baseFolder.map(canonicalFilesystemPath)
        let harness: String, model: String
        switch provider.mode {
        case .byoCLISDK: harness = (provider.cliKind ?? .claudeCode).rawValue; model = ""
        case .managedTinfoil, .byoNumes, .byoOpenRouter: harness = "pi"; model = provider.modelId
        }
        let instructors = homeBinding(workspaceId: workspaceId, owner: owner).map { Array($0.trustedAuthors.dropFirst()) } ?? []
        let mode = internet.revokedAt == nil && (internet.expiresAt.map { $0 > Date() } ?? true) ? internet.mode : .off
        return PortableAgentSettings(name: name, harness: harness, modelId: model, instructors: instructors, internet: mode,
                                     folders: folders.filter { $0.canonicalPath != base }.map { .init(path: $0.path, mode: $0.mode) })
    }

    /// The ordered existing operations that make the agent match `next` in `workspaceId`, or a refusal. Only changed
    /// settings produce an operation, so applying the same edition again does nothing.
    public func changes(to next: PortableAgentSettings, currentName: String, baseFolder: String?, workspaceId: String,
                        owner: String) throws -> [PortableSettingsChange] {
        var out: [PortableSettingsChange] = []
        if next.name != currentName { out.append(.name(next.name)) }

        let wanted: ProviderConfiguration?
        if next.harness == "pi" {
            guard piRuntimeAvailable else { throw PortableSettingsRefusal("harness_unavailable") }
            guard !next.modelId.isEmpty else { throw PortableSettingsRefusal("model_unavailable") }
            // A remote edition never creates spending authority: only the model of an existing, live managed grant changes.
            guard provider.mode == .managedTinfoil, provider.spendingGeneration != nil, provider.spendingRevoked != true,
                  provider.tinfoilGrantId != nil else { throw PortableSettingsRefusal("spending_approval_required") }
            var config = provider
            config.modelId = next.modelId
            wanted = config == provider ? nil : config
        } else {
            guard let kind = BYOCLIKind(rawValue: next.harness) else { throw PortableSettingsRefusal("harness_unavailable") }
            guard installedCLIs.contains(kind) else { throw PortableSettingsRefusal("harness_unavailable") }
            guard next.modelId.isEmpty else { throw PortableSettingsRefusal("model_unavailable") }
            var config = provider.switching(to: .byoCLISDK)
            if config.cliKind != kind { config.cliKind = kind; config.cliExecutablePath = nil }
            wanted = config == provider ? nil : config
        }
        if let wanted { out.append(.provider(wanted)) }

        let current = portable(name: currentName, baseFolder: baseFolder, workspaceId: workspaceId, owner: owner)
        if next.internet != current.internet { out.append(.internet(next.internet)) }
        if next.folders != current.folders {
            let base = baseFolder.map(canonicalFilesystemPath)
            let existing = Dictionary(folders.map { ($0.canonicalPath, $0) }, uniquingKeysWith: { a, _ in a })
            let kept = folders.filter { $0.canonicalPath == base }
            out.append(.folders(kept + next.folders.filter { canonicalFilesystemPath($0.path) != base }.map { f in
                if let grant = existing[canonicalFilesystemPath(f.path)], grant.mode == f.mode { return grant }
                return FolderGrant(path: f.path, mode: f.mode)
            }))
        }
        if next.instructors != current.instructors {
            guard homeBinding(workspaceId: workspaceId, owner: owner) != nil else { throw PortableSettingsRefusal("not_enrolled") }
            let have = Set(current.instructors), want = Set(next.instructors)
            out += current.instructors.filter { !want.contains($0) }.map { .author($0, allow: false) }
            out += next.instructors.filter { !have.contains($0) }.map { .author($0, allow: true) }
        }
        return out
    }
}
