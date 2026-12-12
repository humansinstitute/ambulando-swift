import Foundation

/// This installation's stable identity. It names the machine for the human ("Pete's MacBook") and is deliberately separate from
/// every agent's own identity; it is generated once, persisted in the host root and never derived from hardware.
public struct LocalDeviceIdentity: Codable, Sendable, Equatable {
    public let deviceId: String
    public var name: String
    public let createdAt: Date
}

/// One configured agent on this device: its own signing identity, base folder, provider, grants and enrolments.
public struct LocalAgentRecord: Codable, Sendable, Equatable, Identifiable {
    /// `primary` for the original single host agent; a lowercase UUID for every agent created afterwards.
    public let id: String
    public var name: String
    public let slug: String
    /// The agent's working folder (e.g. `~/.ambulando/socrates`). Nil for the original agent, whose folders are set in its grants.
    public var baseFolder: String?
    public let deviceId: String
    public let createdAt: Date
}

/// Live summary of one agent for the Agents list.
public struct LocalAgentSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var slug: String
    public var baseFolder: String?
    public var deviceId: String
    public var deviceName: String
    public var agentNpub: String
    public var desiredState: DesiredAgentState
    public var connectionState: ConnectionLifecycleState
    public var providerMode: ProviderMode
    public var enrolledWorkspaceCount: Int
    public var lastError: String?
    public var isOriginal: Bool
    public var picture: String? = nil
}

/// Owns every agent on this device: one `LocalAgentHostEngine` per agent, each with its own private state folder, Keychain
/// identity and provider key. The registry file lists the agents and which device runs them; it holds no secrets.
public actor LocalAgentRegistry {
    public nonisolated let hostRoot: URL
    private let secretStore: LocalAgentSecretStore
    private let baseParent: URL
    private let urlSession: URLSession?
    private var device: LocalDeviceIdentity
    private var records: [LocalAgentRecord]
    private var engines: [String: LocalAgentHostEngine] = [:]
    private var observersInstalled = false

    private var registryURL: URL { hostRoot.appendingPathComponent("agents.json") }
    private var deviceURL: URL { hostRoot.appendingPathComponent("device.json") }

    /// - Parameters:
    ///   - hostRoot: the host's private folder (`~/Library/Application Support/AmbulandoLocalAgent`); the original agent lives here.
    ///   - baseParent: where new agents' base folders go by default (`~/.ambulando`).
    public init(hostRoot: URL, baseParent: URL, secretStore: LocalAgentSecretStore = KeychainLocalAgentSecretStore(),
                deviceName: String = Host.current().localizedName ?? "This Mac", urlSession: URLSession? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: hostRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.hostRoot = hostRoot
        self.baseParent = baseParent
        self.secretStore = secretStore
        self.urlSession = urlSession
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let deviceURL = hostRoot.appendingPathComponent("device.json")
        if let data = try? Data(contentsOf: deviceURL), let existing = try? decoder.decode(LocalDeviceIdentity.self, from: data) {
            device = existing
        } else {
            device = LocalDeviceIdentity(deviceId: UUID().uuidString.lowercased(), name: deviceName, createdAt: Date())
            try encoder.encode(device).write(to: deviceURL, options: .atomic)
        }
        let registryURL = hostRoot.appendingPathComponent("agents.json")
        var loaded = (try? Data(contentsOf: registryURL)).flatMap { try? decoder.decode([LocalAgentRecord].self, from: $0) } ?? []
        if !loaded.contains(where: { $0.id == "primary" }) {
            loaded.insert(LocalAgentRecord(id: "primary", name: "Mac agent", slug: "primary", baseFolder: nil, deviceId: device.deviceId, createdAt: Date()), at: 0)
            try encoder.encode(loaded).write(to: registryURL, options: .atomic)
        }
        records = loaded
    }

    public func deviceIdentity() -> LocalDeviceIdentity { device }

    public func renameDevice(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { throw LocalAgentError.message("Device name must be 1 to 80 characters.") }
        device.name = trimmed
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(device).write(to: deviceURL, options: .atomic)
    }

    // MARK: Lifecycle

    /// Boots every configured agent. Orphaned workers from a previous crash are swept once, up front.
    public func bootAll(installSystemObservers: Bool = true, sweepOrphans: Bool = true) async throws {
        let swept = sweepOrphans ? ProcessScan.sweepOrphans(markerPrefix: "host-") : 0
        for record in records {
            let engine = try makeEngine(record)
            engines[record.id] = engine
            await engine.boot(installSystemObservers: installSystemObservers, sweepOrphans: false)
            if swept > 0 { engine.db.log("warn", category: "recovery", "Swept \(swept) orphaned child process(es) on host boot.") }
        }
        observersInstalled = installSystemObservers
    }

    public func shutdownAll() async {
        for engine in engines.values { await engine.shutdown() }
    }

    private func engineRoot(_ record: LocalAgentRecord) -> URL {
        record.id == "primary" ? hostRoot : URL(fileURLWithPath: record.baseFolder ?? "", isDirectory: true).appendingPathComponent(".ambulando-agent", isDirectory: true)
    }

    private func makeEngine(_ record: LocalAgentRecord) throws -> LocalAgentHostEngine {
        try LocalAgentHostEngine(privateRoot: engineRoot(record), secretStore: secretStore,
                                 agentKey: record.id == "primary" ? "primary" : record.id, urlSession: urlSession)
    }

    // MARK: Agents

    public func engine(id: String?) throws -> LocalAgentHostEngine {
        let key = id ?? "primary"
        guard let engine = engines[key] else { throw LocalAgentError.message("No agent with id \(key) on this device.") }
        return engine
    }

    public func list() async throws -> [LocalAgentSummary] {
        var rows: [LocalAgentSummary] = []
        for record in records {
            guard let engine = engines[record.id] else { continue }
            let health = try await engine.healthSnapshot()
            let profile = try await engine.savedProfile()
            let profileName = [profile?.displayName, profile?.name].compactMap { $0 }.first { !$0.isEmpty }
            rows.append(LocalAgentSummary(id: record.id, name: profileName ?? record.name, slug: record.slug, baseFolder: record.baseFolder, deviceId: record.deviceId,
                                          deviceName: device.name, agentNpub: health.agentNpub, desiredState: health.desiredState,
                                          connectionState: health.connectionState, providerMode: health.providerMode,
                                          enrolledWorkspaceCount: health.enrolledWorkspaceCount, lastError: health.lastError, isOriginal: record.id == "primary",
                                          picture: profile?.picture))
        }
        return rows
    }

    public static func slug(from name: String) -> String {
        let lowered = name.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        let mapped = lowered.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        return mapped.split(separator: "-").joined(separator: "-")
    }

    /// Creates an agent with a new signing identity and base folder. `baseFolder` defaults to `<baseParent>/<slug>`. An existing
    /// folder is reused (its files are never touched); a folder already belonging to another agent is refused.
    public func create(name: String, baseFolder: String? = nil) async throws -> LocalAgentSummary {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else { throw LocalAgentError.message("Agent name must be 1 to 60 characters.") }
        let slug = Self.slug(from: trimmed)
        guard !slug.isEmpty else { throw LocalAgentError.message("Agent name needs at least one letter or number.") }
        let folderURL = baseFolder.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? baseParent.appendingPathComponent(slug, isDirectory: true)
        let canonical = canonicalFilesystemPath(folderURL.path)
        guard !records.contains(where: { $0.slug == slug }) else { throw LocalAgentError.message("An agent named \(slug) already exists on this device.") }
        guard !records.contains(where: { $0.baseFolder.map(canonicalFilesystemPath) == canonical }) else {
            throw LocalAgentError.message("That folder is already another agent's base folder.")
        }
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let record = LocalAgentRecord(id: UUID().uuidString.lowercased(), name: trimmed, slug: slug, baseFolder: folderURL.path, deviceId: device.deviceId, createdAt: Date())
        let engine = try makeEngine(record)
        // The base folder is the agent's first and only folder grant until its owner adds more.
        try await engine.setFolderGrants([FolderGrant(path: folderURL.path, mode: .readWrite)])
        records.append(record)
        engines[record.id] = engine
        try persist()
        await engine.boot(installSystemObservers: observersInstalled, sweepOrphans: false)
        return try await list().first { $0.id == record.id }!
    }

    /// Removes the agent: stops it and deletes its Keychain keys and registry entry. Its base folder and its state inside it are
    /// left on disk, so no human data is deleted; the original agent cannot be removed.
    public func remove(id: String) async throws {
        guard id != "primary" else { throw LocalAgentError.message("The original Mac agent cannot be removed; stop it instead.") }
        guard let engine = engines[id] else { return }
        // Release the agent's server-side subscriptions first so a removed agent stops receiving addressed notifications.
        for binding in (try? engine.db.listBindings()) ?? [] { try? await engine.revokeWorkspaceEnrollment(bindingId: binding.id) }
        try await engine.stop()
        await engine.shutdown()
        try? await engine.destroyKeys()
        engines[id] = nil
        records.removeAll { $0.id == id }
        try persist()
    }

    private func persist() throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: registryURL, options: .atomic)
    }
}
