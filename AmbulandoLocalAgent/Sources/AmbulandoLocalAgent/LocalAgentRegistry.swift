import AmbulandoSyncCrypto
import Foundation

/// This installation's stable identity. It names the machine for the human ("Pete's MacBook") and is deliberately separate from
/// every agent's own identity; it is generated once, persisted in the host root and never derived from hardware.
public struct LocalDeviceIdentity: Codable, Sendable, Equatable {
    public let deviceId: String
    public var name: String
    public let createdAt: Date
    /// Persistent cryptographic device identity (`device-primary` in the host Keychain/vault) used for
    /// direct NIP-98 auth and NIP-44 unwrapping on NStack `/api/v5/agent-control`.
    public var deviceNpub: String?

    public init(deviceId: String, name: String, createdAt: Date, deviceNpub: String? = nil) {
        self.deviceId = deviceId
        self.name = name
        self.createdAt = createdAt
        self.deviceNpub = deviceNpub
    }
}

/// One configured agent on this device: its own signing identity, base folder, provider, grants and enrolments.
public struct LocalAgentRecord: Codable, Sendable, Equatable, Identifiable {
    /// `primary` for the original single host agent; a lowercase UUID for every agent created afterwards.
    public let id: String
    public var name: String
    public let slug: String
    /// The agent's working folder (e.g. `~/.ambulando/socrates`). Nil only before migration of the original agent.
    public var baseFolder: String?
    var separateState: Bool? = nil
    public let deviceId: String
    public let createdAt: Date
    /// Present only for agents provisioned from a workspace definition. Older registries decode without it.
    public var remote: RemoteAgentBinding? = nil
    /// Optional control-plane UUID binding (used when mapping an existing agent such as `primary` to a control-plane `agent_id`).
    public var controlPlaneAgentId: String? = nil
    // Written atomically with the registry entry, before configuring the engine.
    struct Provisioning: Codable, Sendable, Equatable {
        let scope: String
        let event: String
        let revision: Int64
        var stopGeneration: String?
    }
    var provisioning: Provisioning? = nil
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
    public var controlPlaneAgentId: String? = nil
}

/// Verified local agent snapshot prepared by the host for registering an existing agent on NStack `agent-control.v1`.
public struct ControlPlaneAdoptionDraft: Codable, Sendable, Equatable {
    public let localAgentId: String
    public let agentNpub: String
    public let deviceNpub: String
    public let pairing: AgentControlPairing
    public let desired: AgentControlDesiredPayload

    public init(
        localAgentId: String,
        agentNpub: String,
        deviceNpub: String,
        pairing: AgentControlPairing,
        desired: AgentControlDesiredPayload
    ) {
        self.localAgentId = localAgentId
        self.agentNpub = agentNpub
        self.deviceNpub = deviceNpub
        self.pairing = pairing
        self.desired = desired
    }
}

/// Verified control-plane row details committed onto an existing local agent after NStack registration.
public struct ControlPlaneAdoptionCommit: Codable, Sendable, Equatable {
    public let localAgentId: String
    public let controlPlaneAgentId: String
    public let origin: String
    public let ownerNpub: String
    public let deviceNpub: String
    public let agentNpub: String
    public let desiredRev: Int64
    public let eventId: String
    public let desired: AgentControlDesiredPayload

    public init(
        localAgentId: String,
        controlPlaneAgentId: String,
        origin: String,
        ownerNpub: String,
        deviceNpub: String,
        agentNpub: String,
        desiredRev: Int64,
        eventId: String,
        desired: AgentControlDesiredPayload
    ) {
        self.localAgentId = localAgentId
        self.controlPlaneAgentId = controlPlaneAgentId
        self.origin = origin
        self.ownerNpub = ownerNpub
        self.deviceNpub = deviceNpub
        self.agentNpub = agentNpub
        self.desiredRev = desiredRev
        self.eventId = eventId
        self.desired = desired
    }
}

/// Owns every agent on this device: one `LocalAgentHostEngine` per agent, each with its own private state folder, Keychain
/// identity and provider key. The registry file lists the agents and which device runs them; it holds no secrets.
public actor LocalAgentRegistry {
    public nonisolated let hostRoot: URL
    let secretStore: LocalAgentSecretStore
    private let baseParent: URL
    private let urlSession: URLSession?
    nonisolated let capacity = AgentCapacityPool()
    private(set) var cachedCapacity: DeviceCapacity?
    private var device: LocalDeviceIdentity
    private var loadedDeviceKeyIdentity: LocalAgentIdentity?
    private(set) var records: [LocalAgentRecord]
    private(set) var engines: [String: LocalAgentHostEngine] = [:]
    func registerTestEngine(id: String, engine: LocalAgentHostEngine) { engines[id] = engine }
    /// Test-only step runner hook (nil in production, which always invokes `engine.routineAgent`).
    var routineStepOverride: (@Sendable (RoutineDraft.Step, String, Data, String) async throws -> RoutineResult)?
    func setRoutineStepOverride(_ override: (@Sendable (RoutineDraft.Step, String, Data, String) async throws -> RoutineResult)?) {
        routineStepOverride = override
    }
    var activeRoutineCount = 0
    var scheduleDispatch = HostScheduleDispatch()
    var scheduleRuns = [String: Task<Void, Never>]()
    var claimedRemoteOccurrences = Set<String>()
    private var deliveryTask: Task<Void, Never>?
    private var scheduleTask: Task<Void, Never>?
    private var remoteStartTask: Task<Void, Never>?
    func pairingStatus() async throws -> HostPairingStatus {
        let running = await controlPlaneReconciler?.isRunning ?? false
        return HostPairingStatus(hostVersion: LocalAgentHostEngine.hostVersion,
            supportsBoundPairing: true, saved: try controlPlanePairing(), running: running)
    }

    private var controlPlaneReconciler: AgentControlPlaneReconciler?
    private var observersInstalled = false

    private var registryURL: URL { hostRoot.appendingPathComponent("agents.json") }
    private var deviceURL: URL { hostRoot.appendingPathComponent("device.json") }

    /// - Parameters:
    ///   - hostRoot: the host's private folder (`~/Library/Application Support/AmbulandoLocalAgent`); the original agent lives here.
    ///   - baseParent: where new agents' base folders go by default (`~/.ambulando`).
    public init(hostRoot: URL, baseParent: URL, secretStore: LocalAgentSecretStore? = nil,
                deviceName: String = Host.current().localizedName ?? "This Mac", urlSession: URLSession? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: hostRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.hostRoot = hostRoot
        self.baseParent = baseParent
        self.secretStore = secretStore ?? EncryptedLocalAgentSecretStore(hostRoot: hostRoot)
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
        var loaded = fm.fileExists(atPath: registryURL.path)
            ? try decoder.decode([LocalAgentRecord].self, from: Data(contentsOf: registryURL)) : []
        if !loaded.contains(where: { $0.id == "primary" }) {
            loaded.insert(LocalAgentRecord(id: "primary", name: "Mac agent", slug: "primary", baseFolder: nil, deviceId: device.deviceId, createdAt: Date()), at: 0)
            try encoder.encode(loaded).write(to: registryURL, options: .atomic)
        }
        guard loaded.allSatisfy({ $0.id == "primary" || UUID(uuidString: $0.id) != nil }),
              Set(loaded.map(\.id)).count == loaded.count else { throw LocalAgentError.message("Invalid agent registry.") }
        records = loaded
        let cache = hostRoot.appendingPathComponent("device-capacity.json")
        if let bytes = try? Data(contentsOf: cache),
           let value = try? decoder.decode(DeviceCapacity.self, from: bytes),
           value.device == device.deviceId, value.revision > 0, value.limits.valid {
            cachedCapacity = value
            try capacity.configure(value.limits)
        }
    }

    func applyCapacity(_ value: DeviceCapacity) throws -> DeviceCapacity {
        guard value.device == device.deviceId, !value.scope.isEmpty, value.revision > 0, value.limits.valid else {
            throw LocalAgentError.message("Invalid execution settings for this Mac.")
        }
        if let previous = cachedCapacity {
            if previous == value { return previous }
            guard previous.scope == value.scope, previous.revision < value.revision else {
                throw LocalAgentError.message("Execution settings belong to another workspace or a newer revision.")
            }
        }
        try JSONEncoder().encode(value).write(to: hostRoot.appendingPathComponent("device-capacity.json"), options: .atomic)
        try capacity.configure(value.limits)
        cachedCapacity = value
        return value
    }

    public func deviceIdentity() -> LocalDeviceIdentity { device }

    /// Loads or creates the host's persistent cryptographic `device_npub` identity (`device-primary`).
    /// Never touches the human owner's vault; fails closed if a pinned `deviceNpub` key is missing.
    @discardableResult
    public func ensureDeviceIdentity() throws -> LocalAgentIdentity {
        if let existing = loadedDeviceKeyIdentity {
            return existing
        }
        let identity = try LocalAgentIdentity.loadOrCreateDeviceIdentity(
            existingNpub: device.deviceNpub,
            secretStore: secretStore
        )
        if device.deviceNpub != identity.npub {
            device.deviceNpub = identity.npub
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(device).write(to: deviceURL, options: .atomic)
        }
        loadedDeviceKeyIdentity = identity
        return identity
    }

    public func deviceNpub() throws -> String {
        try ensureDeviceIdentity().npub
    }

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
        // Normal host boot restores only previously confirmed local schedules.
        try await bootAll(installSystemObservers: installSystemObservers, sweepOrphans: sweepOrphans,
                          scheduleSource: nil)
    }

    func bootAll(installSystemObservers: Bool, sweepOrphans: Bool,
                 scheduleSource: (any RoutineScheduleSource)?) async throws {
        if let encryptedVault = secretStore as? EncryptedLocalAgentSecretStore {
            try encryptedVault.checkCompatibility()
            let migration = encryptedVault.migrateLegacyAgents(hostRoot: hostRoot)
            if let pausedError = migration.pausedError {
                throw pausedError
            }
            if let paused = migration.pausedReason {
                throw LocalAgentError.message(paused)
            }
            if let firstFailure = migration.failedSlots.sorted(by: { $0.key < $1.key }).first {
                throw LocalAgentError.message("Agent vault migration failed for \(firstFailure.key): \(firstFailure.value)")
            }
        }
        _ = try ensureDeviceIdentity()
        let swept = sweepOrphans ? ProcessScan.sweepOrphans(markerPrefix: "host-") : 0
        for (index, record) in records.enumerated() {
            let home: AgentHome
            let engine: LocalAgentHostEngine
            if let path = record.baseFolder {
                home = try AgentHome(path)
                try checkLocation(home, excluding: record.id)
                if record.id != "primary" && record.separateState != true {
                    try home.validateLegacyState()
                }
                try home.prepare()
                engine = try makeEngine(record)
            } else {
                guard record.id == "primary" else { throw LocalAgentError.message("Missing agent home.") }
                engine = try makeEngine(record)
                let profile = try await engine.savedProfile()
                let slug = [profile?.displayName, profile?.name, record.name]
                    .compactMap { $0.map(Self.slug(from:)) }.first { !$0.isEmpty } ?? "mac-agent"
                home = try allocateHome(slug)
                try home.prepare(new: true)
                records[index].baseFolder = home.path
                try persist()
            }
            if record.remote?.claim != nil {
                var config = try engine.db.providerConfig()
                if config.unrestrictedLocalExecution {
                    config.unrestrictedLocalExecution = false
                    try engine.db.setProviderConfig(config)
                }
            }
            do { try await engine.migrateClaudeToken() }
            catch { engine.db.log("warn", category: "provider", "Could not migrate the Claude token. Check Model access.") }
            await engine.useHome(home, claim: record.remote?.claim)
            // A managed agent may have been removed while this daemon was offline.
            if record.controlPlaneAgentId != nil {
                try engine.db.setSetting("control_plane_quarantine", value: "1")
                if try engine.db.desiredState() == .enabled {
                    try engine.db.setSetting("control_plane_resume", value: "1")
                }
                try engine.db.setDesiredState(.stopped)
            }
            engines[record.id] = engine
            await engine.boot(installSystemObservers: installSystemObservers, sweepOrphans: false)
            if swept > 0 { engine.db.log("warn", category: "recovery", "Swept \(swept) orphaned child process(es) on host boot.") }
        }
        observersInstalled = installSystemObservers
        if scheduleSource == nil, scheduleTask == nil, installSystemObservers {
            deliveryTask = Task { await retryDeliveries() }
            scheduleTask = Task { await runHostSchedules() }
            remoteStartTask = Task { await runRemoteRoutineStarts() }
        }
        if let scheduleSource, scheduleTask == nil {
            scheduleTask = Task { await scheduleLoop(source: scheduleSource) }
        }
    }

    func prepareForUpgrade() -> Bool {
        guard activeRoutineCount == 0 else { return false }
        deliveryTask?.cancel()
        scheduleTask?.cancel()
        remoteStartTask?.cancel()
        for run in scheduleRuns.values { run.cancel() }
        return true
    }

    public func shutdownAll() async {
        await stopControlPlane()
        deliveryTask?.cancel()
        scheduleTask?.cancel()
        remoteStartTask?.cancel()
        scheduleTask = nil
        remoteStartTask = nil
        for run in scheduleRuns.values { run.cancel() }
        scheduleRuns.removeAll()
        claimedRemoteOccurrences.removeAll()
        scheduleDispatch = HostScheduleDispatch()
        for engine in engines.values { await engine.shutdown() }
    }

    private func engineRoot(_ record: LocalAgentRecord) throws -> URL {
        if record.id == "primary" { return hostRoot }
        if record.separateState == true {
            return hostRoot.appendingPathComponent("agents").appendingPathComponent(record.id)
        }
        // Installed agents keep the sandbox-protected database where it was created.
        guard let path = record.baseFolder else { throw LocalAgentError.message("Missing agent home.") }
        return URL(fileURLWithPath: path).appendingPathComponent(".ambulando-agent")
    }

    private func checkLocation(_ home: AgentHome, excluding id: String? = nil) throws {
        let candidate = home.path.lowercased() + "/"
        let root = canonicalFilesystemPath(hostRoot.path).lowercased() + "/"
        guard !root.hasPrefix(candidate), !candidate.hasPrefix(root) else {
            throw LocalAgentError.message("Choose a folder outside the helper's private data.")
        }
        for other in records where other.id != id {
            guard let path = other.baseFolder else { continue }
            let existing = try AgentHome(path).path.lowercased() + "/"
            if candidate.hasPrefix(existing) || existing.hasPrefix(candidate) {
                throw LocalAgentError.message("Agent homes cannot overlap.")
            }
        }
    }

    private func allocateHome(_ slug: String) throws -> AgentHome {
        let parent = try AgentHome(baseParent.path)
        let reserved = Set(records.compactMap { record -> String? in
            guard let path = record.baseFolder, path.hasPrefix(parent.path + "/") else { return nil }
            return path.dropFirst(parent.path.count + 1).split(separator: "/").first?.lowercased()
        })
        return try parent.allocate(slug: slug, reserved: reserved) { try checkLocation($0) }
    }

    private func makeEngine(_ record: LocalAgentRecord) throws -> LocalAgentHostEngine {
        try LocalAgentHostEngine(privateRoot: engineRoot(record),
                                 protectedRoot: record.separateState == true ? hostRoot : nil, secretStore: secretStore,
                                 agentKey: record.id, urlSession: urlSession, capacity: capacity)
    }

    // MARK: Agents

    public func engine(id: String?) throws -> LocalAgentHostEngine {
        let key = id ?? "primary"
        guard let engine = engines[key] else { throw LocalAgentError.message("No agent with id \(key) on this device.") }
        return engine
    }

    func runtimeDiagnostics() async -> [RuntimeDiagnostics?] {
        var output: [RuntimeDiagnostics?] = []
        for record in records.prefix(12) {
            output.append(try? await engines[record.id]?.runtimeDiagnostics())
        }
        return output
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
                                          picture: profile?.picture, controlPlaneAgentId: record.controlPlaneAgentId))
        }
        return rows
    }

    public static func slug(from name: String) -> String {
        let lowered = name.lowercased().folding(options: .diacriticInsensitive, locale: .current)
        let mapped = lowered.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        var slug = ""
        for character in mapped.split(separator: "-").joined(separator: "-") {
            guard slug.utf8.count + character.utf8.count <= 180 else { break }
            slug.append(character)
        }
        return slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Creates an agent with a new signing identity and base folder. `baseFolder` defaults to `<baseParent>/<slug>`. An existing
    /// folder is reused (its files are never touched); a folder already belonging to another agent is refused.
    public func create(name: String, baseFolder: String? = nil, claudeToken: String? = nil) async throws -> LocalAgentSummary {
        try await create(name: name, baseFolder: baseFolder, claudeToken: claudeToken, remote: nil)
    }

    /// Everything from the duplicate checks to `persist()` stays synchronous, so concurrent requests for the same definition
    /// or slug cannot both pass the checks inside this actor.
    func create(id explicitId: String? = nil, name: String, baseFolder: String? = nil, claudeToken: String? = nil,
                remote: RemoteAgentBinding?, launch: RemoteLaunch? = nil,
                provisioning: LocalAgentRecord.Provisioning? = nil) async throws -> LocalAgentSummary {
        let token = try claudeToken.map(ClaudeSubscription.validated)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else { throw LocalAgentError.message("Agent name must be 1 to 60 characters.") }
        let slug = Self.slug(from: trimmed)
        guard !slug.isEmpty else { throw LocalAgentError.message("Agent name needs at least one letter or number.") }
        if let explicitId {
            guard isLowercaseUUID(explicitId) else { throw LocalAgentError.message("Invalid agent id.") }
            guard !records.contains(where: { $0.id == explicitId || $0.controlPlaneAgentId == explicitId }) else {
                throw LocalAgentError.message("An agent with id \(explicitId) already exists on this device.")
            }
        }
        guard !records.contains(where: { $0.slug == slug }) else { throw LocalAgentError.message("An agent named \(slug) already exists on this device.") }
        if let remote, records.contains(where: { $0.remote?.definitionId == remote.definitionId }) {
            throw LocalAgentError.message("This agent definition is already provisioned on this device.")
        }
        let home: AgentHome
        if let baseFolder {
            home = try AgentHome((baseFolder as NSString).expandingTildeInPath)
            try checkLocation(home)
        } else {
            home = try allocateHome(slug)
        }
        try home.prepare(new: true)
        let recordId = explicitId ?? UUID().uuidString.lowercased()
        var record = LocalAgentRecord(id: recordId, name: trimmed, slug: slug, baseFolder: home.path, separateState: true, deviceId: device.deviceId, createdAt: Date(), remote: remote, controlPlaneAgentId: explicitId, provisioning: provisioning)
        let engine = try makeEngine(record)
        // Configure the new engine before publishing it. Keep this synchronous until
        // persist succeeds so another request cannot race the slug and folder checks.
        do {
            // Capture the signed creation's baseline before exposing the engine to Stop.
            if provisioning != nil {
                record.provisioning?.stopGeneration = try engine.db.getSetting("control_plane_stop_generation") ?? ""
            }
            if explicitId != nil {
                try engine.db.setSetting("control_plane_quarantine", value: "1")
                try engine.db.setDesiredState(.stopped)
            }
            if let launch {
                var config = try engine.db.providerConfig()
                config.unrestrictedLocalExecution = false
                try engine.db.setProviderConfig(config)
                try secretStore.insert(service: RemoteLaunch.service, account: "remote-launch-" + engine.identity.publicKeyHex,
                                       data: JSONEncoder().encode(launch))
            }
            try engine.db.setFolderGrants([FolderGrant(path: home.path, mode: .readWrite)])
            if let token {
                var config = ProviderConfiguration.managedDefault.switching(to: .byoCLISDK)
                config.cliKind = .claudeCode
                try engine.db.setProviderConfig(config)
                try engine.db.setSetting("claude-replace-on-link", value: "1")
                try secretStore.insert(service: KeychainLocalAgentSecretStore.providerService,
                                       account: ClaudeSubscription.account(record.id), data: Data(token.utf8))
            }
            records.append(record)
            try persist()
        } catch {
            records.removeAll { $0.id == record.id }
            do { try await engine.destroyKeys() }
            catch { throw LocalAgentError.message("Agent setup failed and key cleanup could not finish. Check the agent vault.") }
            throw error
        }
        engines[record.id] = engine
        await engine.useHome(home, claim: record.remote?.claim)
        await engine.boot(installSystemObservers: observersInstalled, sweepOrphans: false)
        guard let row = try await list().first(where: { $0.id == record.id }) else {
            throw LocalAgentError.message("Agent removed during setup.")
        }
        return row
    }

    /// Removes the agent: stops it and deletes its Keychain keys and registry entry. Its base folder and its state inside it are
    /// left on disk, so no human data is deleted; the original agent cannot be removed.
    private var removing = Set<String>()

    public func remove(id: String) async throws {
        guard id != "primary" else { throw LocalAgentError.message("The original Mac agent cannot be removed; stop it instead.") }
        guard let engine = engines[id] else { return }
        guard removing.insert(id).inserted else { throw LocalAgentError.message("Agent removal in progress.") }
        defer { removing.remove(id) }
        let enabled = try engine.db.desiredState() == .enabled
        try await engine.stop()
        do {
            // Keep enrollment and cursor durable. A failed removal can resubscribe on the next poll.
            for var binding in try engine.db.listBindings() {
                guard let subscription = binding.subscriptionId else { continue }
                try await engine.nstackClient.revokeSubscription(binding: binding, subscriptionId: subscription)
                binding.subscriptionId = nil
                try engine.db.saveBinding(binding)
            }
            let restore = try await engine.removeKeysForRegistry()
            let previous = records
            records.removeAll { $0.id == id }
            do { try persist() }
            catch {
                records = previous
                try restore()
                throw LocalAgentError.message("Registry update failed. Keys restored. Retry deletion.")
            }
        } catch {
            if enabled { try await engine.start() }
            throw error
        }
        await engine.shutdown()
        engines[id] = nil
    }

    func remoteRecord(definitionId: String) -> LocalAgentRecord? {
        records.first { $0.remote?.definitionId == definitionId }
    }

    func advanceProvisioning(id: String, from old: LocalAgentRecord.Provisioning,
                             event: String, revision: Int64) throws {
        guard let index = records.firstIndex(where: { $0.id == id }),
              records[index].provisioning == old, revision > old.revision else {
            throw CancellationError()
        }
        records[index].provisioning = .init(scope: old.scope, event: event, revision: revision,
                                            stopGeneration: old.stopGeneration)
        do { try persist() } catch {
            records[index].provisioning = old
            throw error
        }
    }

    func record(id: String) -> LocalAgentRecord? { records.first { $0.id == id } }

    public func record(controlPlaneAgentId: String) -> LocalAgentRecord? {
        records.first { $0.id == controlPlaneAgentId || $0.controlPlaneAgentId == controlPlaneAgentId }
    }

    // MARK: - Headless Control Plane Pairing & Lifecycle

    /// Reads the host-level control-plane pairing from the primary host SQLite `settings` table.
    public func controlPlanePairing() throws -> AgentControlPairing? {
        let db = try hostSettingsDatabase()
        guard let raw = try db.getSetting(AgentControlPlaneClient.pairingSettingKey), !raw.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AgentControlPairing.self, from: Data(raw.utf8))
    }

    /// Saves `{ origin, owner_npub, paired_at }` in host SQLite `settings` and starts the headless control-plane loop.
    /// Never touches or reads the human owner's vault.
    @discardableResult
    public func pairControlPlane(
        origin: String,
        ownerNpub: String,
        deviceNpub: String,
        transport: AgentControlHostTransport? = nil,
        startLoop: Bool = true
    ) async throws -> AgentControlPairing {
        let pairing = try AgentControlPairing(origin: origin, ownerNpub: ownerNpub)
        guard try ensureDeviceIdentity().npub == deviceNpub else {
            throw LocalAgentError.message("Device key changed.")
        }
        if let existing = try controlPlanePairing() {
            guard existing.origin == pairing.origin, existing.ownerNpub == ownerNpub else {
                throw LocalAgentError.message("Already paired to another account.")
            }
        }
        let hostDB = try hostSettingsDatabase()
        try hostDB.saveJSON(pairing, key: AgentControlPlaneClient.pairingSettingKey)
        if startLoop {
            try Task.checkCancellation()
            try await startControlPlane(pairing: pairing, transport: transport)
        }
        return pairing
    }

    /// Unpairs the host from the control plane, stops the SSE loop, and wipes cached keys from memory.
    public func unpairControlPlane() async throws {
        await stopControlPlane()
        let hostDB = try hostSettingsDatabase()
        try hostDB.setSetting(AgentControlPlaneClient.pairingSettingKey, value: "")
    }

    private func requireActiveControlPlanePairing() throws -> (pairing: AgentControlPairing, deviceNpub: String, hostDB: LocalAgentDatabase) {
        guard let pairing = try controlPlanePairing() else {
            throw AgentControlHostError.notPaired
        }
        let deviceNpub = try ensureDeviceIdentity().npub
        let hostDB = try hostSettingsDatabase()
        let revocationKey = "control_plane_revoked:" + SHA256Hex.of([pairing.origin, pairing.ownerNpub, deviceNpub])
        guard try hostDB.getSetting(revocationKey) != "1" else {
            throw AgentControlHostError.accessRevoked(code: "device_revoked")
        }
        return (pairing, deviceNpub, hostDB)
    }

    /// Reads an unadopted local agent's validated baseline config so the Mac owner UI can register it
    /// on NStack `agent-control.v1` while preserving its existing `agent_npub`, home folder, and workspace bindings.
    public func prepareControlPlaneAdoption(
        localAgentId: String,
        controlPlaneAgentId: String
    ) async throws -> ControlPlaneAdoptionDraft {
        guard isLowercaseUUID(controlPlaneAgentId) else {
            throw LocalAgentError.message("Invalid control-plane agent id.")
        }
        let (pairing, deviceNpub, _) = try requireActiveControlPlanePairing()
        guard let record = record(id: localAgentId) else {
            throw LocalAgentError.message("No agent with id \(localAgentId) on this device.")
        }
        guard record.controlPlaneAgentId == nil else {
            throw LocalAgentError.message("This agent is already managed by the encrypted control plane.")
        }
        guard !records.contains(where: { $0.id == controlPlaneAgentId || $0.controlPlaneAgentId == controlPlaneAgentId }) else {
            throw LocalAgentError.message("An agent with id \(controlPlaneAgentId) already exists on this device.")
        }
        let engine = try engine(id: localAgentId)
        let desired = try await AgentControlPlaneReconciler.buildBaseline(
            agentId: controlPlaneAgentId,
            record: record,
            engine: engine
        )
        try AgentControlValidation.validateDesired(desired, expectedAgentId: controlPlaneAgentId)
        return ControlPlaneAdoptionDraft(
            localAgentId: record.id,
            agentNpub: engine.identity.npub,
            deviceNpub: deviceNpub,
            pairing: pairing,
            desired: desired
        )
    }

    /// Atomically binds an existing local agent to its registered NStack control-plane row, seeds durable
    /// `AgentControlAppliedState` in host SQLite, detaches any legacy `RemoteAgentBinding`, and wakes
    /// the reconciler to publish initial `PUT /reported`.
    public func commitControlPlaneAdoption(_ commit: ControlPlaneAdoptionCommit) async throws -> LocalAgentSummary {
        guard isLowercaseUUID(commit.controlPlaneAgentId) else {
            throw LocalAgentError.message("Invalid control-plane agent id.")
        }
        guard commit.desiredRev >= 1, AgentControlCrypto.isEventIdHex(commit.eventId) else {
            throw LocalAgentError.message("Invalid control-plane revision or event id.")
        }
        try AgentControlValidation.validateDesired(commit.desired, expectedAgentId: commit.controlPlaneAgentId)
        let (pairing, deviceNpub, hostDB) = try requireActiveControlPlanePairing()
        guard let normalizedOrigin = AgentControlValidation.normalizedOrigin(commit.origin),
              normalizedOrigin == pairing.origin,
              commit.ownerNpub == pairing.ownerNpub,
              commit.deviceNpub == deviceNpub else {
            throw LocalAgentError.message("Control-plane pairing does not match this Mac.")
        }
        guard let initialRecord = record(id: commit.localAgentId) else {
            throw LocalAgentError.message("No agent with id \(commit.localAgentId) on this device.")
        }
        let engine = try engine(id: initialRecord.id)
        guard engine.identity.npub == commit.agentNpub else {
            throw LocalAgentError.message("Control-plane agent_npub does not match the local agent identity.")
        }
        if initialRecord.controlPlaneAgentId == commit.controlPlaneAgentId {
            if let reconciler = controlPlaneReconciler {
                Task { await reconciler.triggerReconcile() }
            }
            guard let row = try await list().first(where: { $0.id == initialRecord.id }) else {
                throw LocalAgentError.message("Agent removed during adoption.")
            }
            return row
        }
        guard initialRecord.controlPlaneAgentId == nil else {
            throw LocalAgentError.message("This agent is already bound to another control-plane id.")
        }
        guard !records.contains(where: {
            ($0.id == commit.controlPlaneAgentId || $0.controlPlaneAgentId == commit.controlPlaneAgentId) && $0.id != initialRecord.id
        }) else {
            throw LocalAgentError.message("An agent with id \(commit.controlPlaneAgentId) already exists on this device.")
        }

        // Compute the current local baseline before committing. Re-verify registry invariants after awaiting.
        let currentBaseline = try await AgentControlPlaneReconciler.buildBaseline(
            agentId: commit.controlPlaneAgentId,
            record: initialRecord,
            engine: engine
        )
        guard let index = records.firstIndex(where: { $0.id == commit.localAgentId }) else {
            throw LocalAgentError.message("No agent with id \(commit.localAgentId) on this device.")
        }
        if records[index].controlPlaneAgentId == commit.controlPlaneAgentId {
            guard let row = try await list().first(where: { $0.id == commit.localAgentId }) else {
                throw LocalAgentError.message("Agent removed during adoption.")
            }
            return row
        }
        guard records[index].controlPlaneAgentId == nil else {
            throw LocalAgentError.message("This agent is already bound to another control-plane id.")
        }
        guard !records.contains(where: {
            ($0.id == commit.controlPlaneAgentId || $0.controlPlaneAgentId == commit.controlPlaneAgentId) && $0.id != commit.localAgentId
        }) else {
            throw LocalAgentError.message("An agent with id \(commit.controlPlaneAgentId) already exists on this device.")
        }

        let matchesBaseline = (commit.desired == currentBaseline)
        var appliedState: AgentControlAppliedState
        if matchesBaseline {
            appliedState = AgentControlAppliedState(
                agentId: commit.controlPlaneAgentId,
                localRecordId: records[index].id,
                appliedDesiredRev: commit.desiredRev,
                appliedDesired: commit.desired
            )
            appliedState.eventId = commit.eventId
        } else {
            // Remote desired already diverged (e.g. edited before crash recovery): bind with rev 0
            // so the reconciler verifies and applies the owner-signed config onto this engine in place.
            appliedState = AgentControlAppliedState(
                agentId: commit.controlPlaneAgentId,
                localRecordId: records[index].id,
                appliedDesiredRev: 0,
                appliedDesired: nil
            )
        }

        let stateKey = AgentControlPlaneReconciler.appliedStateKey(
            origin: pairing.origin,
            ownerNpub: pairing.ownerNpub,
            deviceNpub: deviceNpub,
            agentId: commit.controlPlaneAgentId
        )
        let reportConfirmKey = AgentControlPlaneReconciler.reportConfirmationKey(
            origin: pairing.origin,
            ownerNpub: pairing.ownerNpub,
            deviceNpub: deviceNpub,
            agentId: commit.controlPlaneAgentId
        )
        let previousStateRaw = try hostDB.getSetting(stateKey)
        let previousReportRaw = try hostDB.getSetting(reportConfirmKey)
        let previousRecord = records[index]

        try hostDB.saveJSON(appliedState, key: stateKey)
        try hostDB.setSetting(reportConfirmKey, value: "")
        records[index].controlPlaneAgentId = commit.controlPlaneAgentId
        records[index].remote = nil
        records[index].provisioning = nil
        do {
            try persist()
        } catch {
            records[index] = previousRecord
            try? hostDB.setSetting(stateKey, value: previousStateRaw ?? "")
            try? hostDB.setSetting(reportConfirmKey, value: previousReportRaw ?? "")
            throw error
        }

        if matchesBaseline {
            try? engine.db.setSetting("control_plane_name", value: commit.desired.name)
            try? engine.db.setSetting("control_plane_display_name", value: commit.desired.displayName ?? commit.desired.name)
            try? engine.db.setSetting("control_plane_about", value: commit.desired.about ?? "")
            try? engine.db.setSetting("control_plane_avatar_url", value: commit.desired.avatarURL ?? "")
            try? engine.db.setSetting("control_plane_instructions", value: commit.desired.instructions)
        }

        if let reconciler = controlPlaneReconciler {
            Task { await reconciler.triggerReconcile() }
        }
        guard let row = try await list().first(where: { $0.id == commit.localAgentId }) else {
            throw LocalAgentError.message("Agent removed during adoption.")
        }
        return row
    }

    /// Boots the headless control-plane SSE reconciler if this host is already paired.
    public func startControlPlaneIfPaired(transport: AgentControlHostTransport? = nil) async {
        do {
            guard let pairing = try controlPlanePairing() else { return }
            try await startControlPlane(pairing: pairing, transport: transport)
        } catch {
            if let db = try? hostSettingsDatabase() {
                db.log("warn", category: "control-plane", "Could not start control-plane sync: \(SecretRedactor.redact(error.localizedDescription))")
            }
        }
    }

    public func stopControlPlane() async {
        if let reconciler = controlPlaneReconciler {
            await reconciler.stop()
            controlPlaneReconciler = nil
        }
    }

    private func startControlPlane(
        pairing: AgentControlPairing,
        transport: AgentControlHostTransport?
    ) async throws {
        await stopControlPlane()
        let deviceKey = try ensureDeviceIdentity()
        let hostDB = try hostSettingsDatabase()
        let resolvedTransport = transport ?? URLSessionAgentControlHostTransport(urlSession: urlSession)
        let client = AgentControlPlaneClient(
            deviceIdentity: deviceKey,
            pairing: pairing,
            database: hostDB,
            transport: resolvedTransport
        )
        let reconciler = AgentControlPlaneReconciler(registry: self, client: client, hostDB: hostDB)
        controlPlaneReconciler = reconciler
        await reconciler.start()
    }

    private func hostSettingsDatabase() throws -> LocalAgentDatabase {
        if let primary = engines["primary"] {
            return primary.db
        }
        return try LocalAgentDatabase(path: hostRoot.appendingPathComponent("local-agent.sqlite").path)
    }

    func updateRemote(agentId: String, _ binding: RemoteAgentBinding) throws {
        guard let index = records.firstIndex(where: { $0.id == agentId }),
              records[index].remote?.definitionId == binding.definitionId else {
            throw LocalAgentError.message("Agent definition changed.")
        }
        let previous = records[index]
        records[index].remote = binding
        do { try persist() } catch { records[index] = previous; throw error }
    }

    func bindRemote(agentId: String, _ binding: RemoteAgentBinding) throws {
        guard let index = records.firstIndex(where: { $0.id == agentId }), records[index].remote == nil,
              !records.contains(where: { $0.remote?.definitionId == binding.definitionId }) else {
            throw LocalAgentError.message("Agent definition changed.")
        }
        records[index].remote = binding
        do { try persist() } catch { records[index].remote = nil; throw error }
    }

    private func persist() throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: registryURL, options: .atomic)
    }
}
