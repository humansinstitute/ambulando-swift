import Foundation

/// The Ambulando agent-home template seeded once by `AgentHome.prepare(new:)`. Remote definitions record only this reference
/// and version; file contents stay on the machine and configuration updates never rewrite them.
public struct AgentTemplateReference: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }

    /// Wire form `{"ref":"ambulando-agent","version":"1"}` in `ambulando.agent-edition.v1`.
    public static let current = AgentTemplateReference(name: "ambulando-agent", version: "1")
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
public struct RemoteLaunch: Codable, Sendable, Equatable {
    static let service = LocalAgentHostEngine.receiptService
    public let claim, instructions, workingFolder: String
    public let paths: [String]
    // Supplied only by the trusted local owner client, never decoded from proposal settings.
    private let localProject: String?
    let modes: [FolderAccessMode]?

    public init(claim: String, instructions: String, workingFolder: String, paths: [String], localProject: String? = nil, modes: [FolderAccessMode]? = nil) {
        self.claim = claim
        self.instructions = instructions
        self.workingFolder = workingFolder
        self.paths = paths
        self.localProject = localProject
        self.modes = modes
    }

    func validate(root: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Ambulando Remote").path) throws {
        if let localProject {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            guard modes != nil, localProject.utf8.elementsEqual(workingFolder.utf8),
                  workingFolder.hasPrefix(home + "/") || workingFolder.hasPrefix(canonicalFilesystemPath(FileManager.default.temporaryDirectory.path) + "/"),
                  workingFolder != home + "/code",
                  !workingFolder.hasPrefix(home + "/."),
                  !workingFolder.hasPrefix(home + "/Library/"),
                  workingFolder.dropFirst(home.count + 1).contains("/") else {
                throw LocalAgentError.message("Expected an exact project directory.")
            }
        }
        guard modes == nil || modes?.count == paths.count,
              isLowercaseUUID(claim), !instructions.isEmpty, instructions.unicodeScalars.count <= 8192,
              paths.contains(where: { $0.utf8.elementsEqual(workingFolder.utf8) }), paths.count <= 50, Set(paths).count == paths.count,
              paths.allSatisfy({ path in
                  let exact = localProject.map { path.utf8.elementsEqual($0.utf8) } ?? false
                  return (exact || path.hasPrefix(root + "/")) && !path.utf8.contains(0)
                      && canonicalFilesystemPath(path).utf8.elementsEqual(path.utf8) && AgentHome.canOpen(path)
              })
        else { throw LocalAgentError.message("Remote folder or launch policy refused.") }
    }
}

public struct RemoteAgentBinding: Codable, Sendable, Equatable {
    public let definitionId: String
    public var claim: String? = nil
    public var home: AgentHomeWorkspace
    public let template: AgentTemplateReference
}

/// A verified request to provision one agent on this machine. Signature and authority checks happen before this point.
public struct RemoteProvisionRequest: Sendable, Equatable {
    public let definitionId: String
    public let name: String
    public let home: AgentHomeWorkspace
    public let template: AgentTemplateReference

    public let launch: RemoteLaunch?

    public init(definitionId: String, name: String, home: AgentHomeWorkspace, template: AgentTemplateReference, launch: RemoteLaunch? = nil) {
        self.launch = launch
        self.definitionId = definitionId
        self.name = name
        self.home = home
        self.template = template
    }
}

public struct RemoteAgentEntry: Codable, Sendable, Equatable {
    public let agentId: String
    public let binding: RemoteAgentBinding
}

struct RemoteProvisionBody: Codable {
    let definitionId, name, origin, workspaceId, appNpub, templateRef, templateVersion: String

    let launch: RemoteLaunch?

    init(_ r: RemoteProvisionRequest) {
        launch = r.launch
        definitionId = r.definitionId
        name = r.name
        origin = r.home.origin
        workspaceId = r.home.workspaceId
        appNpub = r.home.appNpub
        templateRef = r.template.name
        templateVersion = r.template.version
    }

    func request() throws -> RemoteProvisionRequest {
        RemoteProvisionRequest(definitionId: definitionId, name: name,
                               home: try AgentHomeWorkspace(origin: origin, workspaceId: workspaceId, appNpub: appNpub),
                               template: AgentTemplateReference(name: templateRef, version: templateVersion), launch: launch)
    }
}

struct RemoteHomeBody: Codable {
    let origin, workspaceId, appNpub: String
    let definitionId: String?

    init(home: AgentHomeWorkspace, definitionId: String?) {
        origin = home.origin
        workspaceId = home.workspaceId
        appNpub = home.appNpub
        self.definitionId = definitionId
    }
}

extension LocalAgentRegistry {
    public func remoteBindings() -> [RemoteAgentEntry] {
        records.compactMap { record in record.remote.map { RemoteAgentEntry(agentId: record.id, binding: $0) } }
    }

    /// Provisions the agent for a remote definition exactly once. An existing agent for the same definition is returned unchanged,
    /// whatever name the retry carries; a definition already bound to another home is refused rather than rebound.
    public func provision(_ request: RemoteProvisionRequest) async throws -> LocalAgentSummary {
        guard isLowercaseUUID(request.definitionId) else { throw LocalAgentError.message("Invalid agent definition.") }
        try request.launch?.validate()
        if let existing = remoteRecord(definitionId: request.definitionId) {
            guard existing.remote?.home == request.home, existing.remote?.claim == request.launch?.claim else {
                throw LocalAgentError.message("This agent definition belongs to another home workspace.")
            }
            if let launch = request.launch {
                let engine = try engine(id: existing.id)
                guard let bytes = try secretStore.read(service: RemoteLaunch.service, account: "remote-launch-" + engine.identity.publicKeyHex),
                      try JSONDecoder().decode(RemoteLaunch.self, from: bytes) == launch else {
                    throw LocalAgentError.message("Remote launch settings mismatch.")
                }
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
                                                                               claim: request.launch?.claim, home: request.home, template: request.template), launch: request.launch)
    }

    /// Migration of an agent that already exists on this machine: binds it to a new definition in a workspace it is already
    /// enrolled in, so later provisioning for that definition resolves to it. No new identity, folder or file is created;
    /// only portable settings are published by the caller. Each local agent can be bound to one definition.
    public func adopt(agentId: String, definitionId: String, home: AgentHomeWorkspace) async throws -> RemoteAgentBinding {
        guard isLowercaseUUID(definitionId), remoteRecord(definitionId: definitionId) == nil else {
            throw LocalAgentError.message("This agent definition is already provisioned on this device.")
        }
        guard let record = record(id: agentId), record.remote == nil else {
            throw LocalAgentError.message("This agent is already managed from a workspace.")
        }
        guard try engine(id: agentId).db.listBindings().contains(where: { home.matches($0) }) else {
            throw LocalAgentError.message("Enrol the agent in that workspace before managing it there.")
        }
        let binding = RemoteAgentBinding(definitionId: definitionId, home: home, template: .current)
        try bindRemote(agentId: agentId, binding)
        return binding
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

/// Local consent only. Legacy single-path records migrate on the next owner edit.
public struct RemoteProjectConsent {
    public let binding: String
    public private(set) var paths: [String] = []

    public init(binding: String, entry: [String: Any]?) {
        self.binding = binding
        guard !binding.isEmpty, entry?["binding"] as? String == binding else { return }
        if let values = entry?["paths"] as? [String] {
            for path in values { add(path) }
        } else if entry?["paths"] == nil, let legacy = entry?["path"] as? String {
            add(legacy)
        }
    }

    public mutating func add(_ path: String) {
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !paths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else { return }
        paths.append(path)
    }

    public var entry: [String: Any] { ["binding": binding, "paths": paths] }

    public func matching(_ requested: [String]) -> String? {
        paths.first { path in requested.contains { $0.utf8.elementsEqual(path.utf8) } }
    }
}
