import Foundation

/// The Ambulando agent-home template seeded once by `AgentHome.prepare(new:)`. Remote definitions record only this reference
/// and version; file contents stay on the machine and configuration updates never rewrite them.
public struct AgentTemplateReference: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let version: Int

    public init(name: String, version: Int) {
        self.name = name
        self.version = version
    }

    public static let current = AgentTemplateReference(name: "ambulando-agent-home", version: 1)
    public static let supported: Set<AgentTemplateReference> = [current]
}

/// The workspace that holds an agent's authoritative definition. Only this workspace may push configuration to the agent.
public struct AgentHomeWorkspace: Codable, Sendable, Equatable, Hashable {
    public let origin: String
    public let workspaceId: String
    public let appNpub: String

    public init(origin: String, workspaceId: String, appNpub: String) throws {
        guard let url = URL(string: origin), url.scheme == "https", url.host?.isEmpty == false,
              url.path.isEmpty || url.path == "/", url.query == nil, url.fragment == nil, url.user == nil else {
            throw LocalAgentError.message("The home workspace needs an HTTPS NStack origin.")
        }
        guard isLowercaseUUID(workspaceId), NostrKeys.isValidNpub(appNpub) else {
            throw LocalAgentError.message("Invalid home workspace.")
        }
        self.origin = url.scheme! + "://" + url.host!.lowercased() + (url.port.map { ":\($0)" } ?? "")
        self.workspaceId = workspaceId
        self.appNpub = appNpub
    }

    private enum CodingKeys: String, CodingKey { case origin, workspaceId, appNpub }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(origin: c.decode(String.self, forKey: .origin), workspaceId: c.decode(String.self, forKey: .workspaceId),
                      appNpub: c.decode(String.self, forKey: .appNpub))
    }

    func matches(_ binding: WorkspaceEnrollmentBinding) -> Bool {
        (try? AgentHomeWorkspace(origin: binding.origin, workspaceId: binding.workspaceId, appNpub: binding.appNpub)) == self
    }
}

/// Links a locally provisioned agent to the remote definition that created it. The definition ID makes provisioning
/// idempotent: a retried or replayed request always resolves to the same local agent and identity.
public struct RemoteAgentBinding: Codable, Sendable, Equatable {
    public let definitionId: String
    public var home: AgentHomeWorkspace
    public let template: AgentTemplateReference
}

/// A verified request to provision one agent on this machine. Signature and authority checks happen before this point.
public struct RemoteProvisionRequest: Sendable, Equatable {
    public let definitionId: String
    public let name: String
    public let home: AgentHomeWorkspace
    public let template: AgentTemplateReference

    public init(definitionId: String, name: String, home: AgentHomeWorkspace, template: AgentTemplateReference) {
        self.definitionId = definitionId
        self.name = name
        self.home = home
        self.template = template
    }
}

extension LocalAgentRegistry {
    /// Provisions the agent for a remote definition exactly once. An existing agent for the same definition is returned unchanged,
    /// whatever name the retry carries; a definition already bound to another home is refused rather than rebound.
    public func provision(_ request: RemoteProvisionRequest) async throws -> LocalAgentSummary {
        guard isLowercaseUUID(request.definitionId) else { throw LocalAgentError.message("Invalid agent definition.") }
        if let existing = remoteRecord(definitionId: request.definitionId) {
            guard existing.remote?.home == request.home else {
                throw LocalAgentError.message("This agent definition belongs to another home workspace.")
            }
            guard let row = try await list().first(where: { $0.id == existing.id }) else {
                throw LocalAgentError.message("Agent removed during setup.")
            }
            return row
        }
        guard AgentTemplateReference.supported.contains(request.template) else {
            throw LocalAgentError.message("This Mac does not have agent template \(request.template.name) version \(request.template.version).")
        }
        return try await create(name: request.name, remote: RemoteAgentBinding(definitionId: request.definitionId,
                                                                               home: request.home, template: request.template))
    }

    /// The local agent created for a remote definition, if any.
    public func remoteAgent(definitionId: String) -> (id: String, binding: RemoteAgentBinding)? {
        guard let record = remoteRecord(definitionId: definitionId), let binding = record.remote else { return nil }
        return (record.id, binding)
    }

    /// Explicit home promotion. The machine remembers the authoritative workspace and accepts a new home without permission
    /// from the old one, but only a workspace this agent is already enrolled in. Identity, machine and files are unchanged.
    public func promoteHome(agentId: String, to home: AgentHomeWorkspace) async throws -> RemoteAgentBinding {
        guard var binding = record(id: agentId)?.remote else {
            throw LocalAgentError.message("This agent was not created from a workspace definition.")
        }
        let engine = try engine(id: agentId)
        guard try engine.db.listBindings().contains(where: { home.matches($0) }) else {
            throw LocalAgentError.message("Enrol the agent in that workspace before making it home.")
        }
        binding.home = home
        try updateRemote(agentId: agentId, binding)
        return binding
    }
}

/// Portable settings carried by a definition revision. Purpose, personality, AGENTS.md, memory, keys and credentials never appear.
public struct PortableAgentPermissions: Sendable, Equatable {
    public var internet: InternetPermissionMode
    public var folders: [FolderGrant]

    public init(internet: InternetPermissionMode, folders: [FolderGrant]) {
        self.internet = internet
        self.folders = folders
    }
}

/// Decides whether moving from the agent's effective permissions to a requested set widens filesystem or internet access.
/// Widening needs explicit owner authority; generic editor rights (including a delegated Chief of Staff) may keep or narrow.
public enum PermissionExpansion {
    /// Requested folders are covered when an effective grant at the same or a parent path allows at least the requested mode.
    public static func widens(from current: PortableAgentPermissions, to requested: PortableAgentPermissions) -> Bool {
        internetRank(requested.internet) > internetRank(current.internet)
            || requested.folders.contains { folder in
                !current.folders.contains { covers($0, folder) }
            }
    }

    /// `current` must be the effective mode now: an expired or revoked grant counts as `off`, so renewing it is a widening.
    static func internetRank(_ mode: InternetPermissionMode) -> Int {
        switch mode {
        case .off: 0
        case .hours24: 1
        case .days7: 2
        case .always: 3
        }
    }

    static func covers(_ grant: FolderGrant, _ requested: FolderGrant) -> Bool {
        let parent = grant.canonicalPath, child = requested.canonicalPath
        guard child == parent || child.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/") else { return false }
        return grant.mode == .readWrite || requested.mode == .readOnly
    }
}
