import AmbulandoCore
import AmbulandoLocalAgent
import AppKit
import Foundation
import ServiceManagement

/// WP1 -> WP6 bridge inside the sandboxed Mac app: launches the bundled companion helper app through LaunchServices (a sandboxed
/// app cannot register an unsandboxed LaunchAgent), has the helper register itself as a login item, finds its authenticated
/// loopback endpoint, and mirrors its persisted state (connection, grants, provider, enrolments, jobs) for the
/// Settings "Local agent" section. The personal vault protects only the separate agent wrapping key.
@MainActor
@Observable
final class MacLocalAgentBridge {
    nonisolated static let helperBundleIdentifier = "studio.otherstuff.ambulando.mac.agent-host"
    /// Remembers that the owner turned the agent on, so launch starts the helper again if it is not running. Explicit Stop is
    /// kept by the host itself (`desired_state`), not here.
    static let optedInKey = "localAgent.optedIn"

    enum RegistrationStatus: String, Sendable {
        case notRegistered, enabled, requiresApproval, notFound, unknown
    }

    enum Reachability: Equatable {
        case unknown
        case notStarted
        case unreachable(String)
        case connected
    }

    private(set) var registrationStatus: RegistrationStatus = .notRegistered
    private(set) var reachability: Reachability = .unknown
    private(set) var state: LocalAgentStateSnapshot?
    private(set) var lastError: String?
    // A previously saved subscription cannot clear a failed connection check.
    private(set) var enrolmentError: (boundary: WorkspaceBoundary, message: String)?
    private(set) var enrolmentProgress: (boundary: WorkspaceBoundary, message: String)?
    private(set) var notice: String?
    private(set) var busy = false
    private(set) var taskRunning = false

    /// Development preview relay (no checkout, no hosted subscription): the live managed relay in test billing mode.
    static let previewRelayDefault = ManagedRelayPayerClient.origin
    static let relayOriginKey = "localAgent.relayOrigin"
    private(set) var canRenewSpending = false
    private(set) var relayAccount: ManagedRelayAccount?
    private(set) var relayError: String?

    var relayOrigin: String { UserDefaults.standard.string(forKey: Self.relayOriginKey) ?? Self.previewRelayDefault }

    private(set) var loginItem: LocalAgentLoginItem.Status?
    private(set) var connectedHelperBundlePath: String?
    private(set) var rootClient: LocalAgentHostClient?
    private var clientPort: UInt16 = 0
    private var replacingStaleHelper = false
    /// Every agent-scoped action addresses the selected agent; nil is the original Mac agent (Settings > Local agent).
    private(set) var selectedAgentId: String?
    private(set) var agents: [LocalAgentSummary] = []
    private(set) var device: LocalDeviceIdentity?
    private(set) var controlPlanePairing: AgentControlPairing?
    private(set) var controlPlanePairingStatus: HostPairingStatus?
    private var client: LocalAgentHostClient? { rootClient?.scoped(to: selectedAgentId) }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    private var pollTask: Task<Void, Never>?

    init() {
        refreshRegistrationStatus()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAgentsLayoutSample") { injectLayoutSample(device: "Layout sample Mac") }
        #endif
    }

    /// What this app bundle lacks of the local agent (empty when complete). The build's "Local agent helper" phase adds all of it.
    nonisolated static func missingBundlePieces(bundle: Bundle = .main) -> [String] {
        let base = bundle.bundleURL.appendingPathComponent("Contents")
        let fm = FileManager.default
        let pieces: [(name: String, relPath: String, requireExecutable: Bool)] = [
            ("agent helper app", "Helpers/AmbulandoAgentHost.app/Contents/MacOS/AmbulandoAgentHost", true),
            ("agent helper Info.plist", "Helpers/AmbulandoAgentHost.app/Contents/Info.plist", false),
            ("Node runtime", "Resources/LocalAgentRuntime/node/bin/node", true),
            ("Pi Durable worker", "Resources/LocalAgentRuntime/worker.mjs", false),
            ("Pi Durable packages", "Resources/LocalAgentRuntime/node_modules/@earendil-works/pi-durable/package.json", false),
        ]
        return pieces.filter { piece in
            let fullPath = base.appendingPathComponent(piece.relPath).path
            return piece.requireExecutable ? !fm.isExecutableFile(atPath: fullPath) : !fm.fileExists(atPath: fullPath)
        }.map(\.name)
    }

    /// A user-facing explanation when the bundle is incomplete, naming the missing pieces and the supported rebuild.
    var bundleProblem: String? {
        let missing = Self.missingBundlePieces()
        guard !missing.isEmpty else { return nil }
        return "The agent helper isn't part of this build (\(missing.joined(separator: ", ")) missing). Build Ambulando again in Xcode with Node 22.19 or newer installed."
    }

    nonisolated static var appBuild: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String }

    nonisolated static var helperAppURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/AmbulandoAgentHost.app") }

    private var expectedHelperBundlePath: String { Self.helperAppURL.resolvingSymlinksInPath().path }

    /// True when a connected helper came from a different/replaced app bundle (or lost its runtime) while this bundle is complete.
    var readyForPairing: Bool {
        bundleProblem == nil && reachability == .connected && connectedHelperBundlePath == expectedHelperBundlePath
            && state?.health.version == LocalAgentHostEngine.hostVersion && !needsStaleHelperReplacement
    }

    private var needsStaleHelperReplacement: Bool {
        guard bundleProblem == nil, reachability == .connected else { return false }
        if let runningPath = connectedHelperBundlePath, runningPath != expectedHelperBundlePath { return true }
        if let state {
            if !state.piRuntimeAvailable { return true }
            // Xcode or an install can replace a bundle in place while its previous helper is still running. A helper from
            // another build (or one too old to report its build) keeps that build's behaviour until it is restarted.
            if state.health.version.compare(LocalAgentHostEngine.hostVersion, options: .numeric) == .orderedAscending { return true }
            if let appBuild = Self.appBuild, state.health.build != appBuild { return true }
        }
        return false
    }

    // Only on a version/path mismatch. A background job may belong to an
    // agent other than the one selected in the current window.
    private func helperHasRunningWork(_ helper: LocalAgentHostClient) async -> Bool {
        if taskRunning || state?.recentJobs.contains(where: { $0.status == "running" }) == true { return true }
        for row in agents where row.id != selectedAgentId {
            guard let snapshot = try? await helper.scoped(to: row.id).state() else { return true }
            if snapshot.recentJobs.contains(where: { $0.status == "running" }) == true { return true }
        }
        return false
    }

    private func replaceStaleHelperIfNeeded() async {
        guard !replacingStaleHelper, needsStaleHelperReplacement, let staleClient = rootClient else { return }
        replacingStaleHelper = true
        defer { replacingStaleHelper = false }
        let originalPort = clientPort
        while await helperHasRunningWork(staleClient) {
            guard optedIn, !Task.isCancelled, clientPort == originalPort, needsStaleHelperReplacement else { return }
            try? await Task.sleep(for: .seconds(2))
            await refresh()
        }
        guard optedIn, !Task.isCancelled, clientPort == originalPort, needsStaleHelperReplacement,
              personalModel?.isUnlocked != false else { return }
        guard let original = Self.loadDescriptor(), original.port == originalPort,
              original.pid == state?.health.pid else { return }
        let previousApp = NSRunningApplication(processIdentifier: original.pid)
        func exited() -> Bool {
            previousApp?.isTerminated == true || (kill(original.pid, 0) != 0 && errno == ESRCH)
        }
        do { try await staleClient.quitHelper() }
        catch {
            lastError = "Could not stop the previous Agent Host. Wait for active jobs to finish, then reopen Ambulando."
            return
        }
        // The endpoint disappears before shutdown releases the host lock.
        // LaunchServices can otherwise hand us the exiting process.
        for _ in 0..<100 {
            guard optedIn, !Task.isCancelled, personalModel?.isUnlocked != false else { return }
            if let next = Self.loadDescriptor(), next != original { await refresh(); return }
            if exited() { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard exited() else {
            lastError = "The previous Agent Host is still shutting down. Reopen Ambulando after it exits."
            return
        }
        rootClient = nil; clientPort = 0; connectedHelperBundlePath = nil; state = nil
        await launchHelper()
        await waitForHost(seconds: 20)
    }

    var optedIn: Bool { UserDefaults.standard.bool(forKey: Self.optedInKey) }
    var agentNpub: String? { state?.health.agentNpub }

    // MARK: Helper lifecycle

    /// Derived, not asked of macOS: the helper is "registered" when it reports itself as an enabled login item.
    func refreshRegistrationStatus() {
        if bundleProblem != nil { registrationStatus = .notFound; return }
        switch loginItem {
        case .enabled: registrationStatus = .enabled
        case .requiresApproval: registrationStatus = .requiresApproval
        default: registrationStatus = .notRegistered
        }
    }

    /// Opens the helper app through LaunchServices, so it runs on its own rather than as a sandboxed child of this app.
    private func launchHelper() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        do { _ = try await NSWorkspace.shared.openApplication(at: Self.helperAppURL, configuration: configuration) }
        catch { lastError = "Could not start the agent helper: \(Self.describe(error))" }
    }

    /// Opt in: start the helper, wait for it to publish its endpoint, ask it to start at login, then clear any earlier Stop.
    func turnOn() async {
        guard !busy, !replacingStaleHelper else { return }
        busy = true; defer { busy = false }
        UserDefaults.standard.set(true, forKey: Self.optedInKey)
        lastError = nil; notice = nil
        if let problem = bundleProblem { lastError = problem; refreshRegistrationStatus(); startPolling(); return }
        await refresh()
        if needsStaleHelperReplacement {
            await replaceStaleHelperIfNeeded()
        } else if reachability != .connected {
            await launchHelper()
            await waitForHost(seconds: 20)
        }
        if needsAgentImport { startPolling(); return }
        guard let rootClient else {
            if lastError == nil { lastError = "The agent helper did not start within 20 seconds. Check that it can run (Node 22.19+ is bundled; see Console for AmbulandoAgentHost)." }
            startPolling(); return
        }
        do {
            loginItem = try await rootClient.setLoginItem(enabled: true)
            if loginItem == .requiresApproval { notice = "Allow Ambulando Agent in System Settings > General > Login Items & Extensions so it also starts at login." }
        } catch { notice = "The helper is running but could not be set to start at login: \(Self.describe(error))" }
        if let client { do { _ = try await client.start() } catch { lastError = Self.describe(error) } }
        await refresh()
        startPolling()
    }

    /// Persisted Stop: the helper keeps running but stays disconnected across relaunch, wake and reboot until Start.
    func stop() async {
        guard let client else { return }
        do { _ = try await client.stop() } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func start() async {
        guard let client else { await turnOn(); return }
        do { _ = try await client.start(); lastError = nil } catch { lastError = Self.describe(error) }
        await refresh()
    }

    /// Stop the helper, remove it from Login Items and forget the opt-in. Agent data and Keychain items remain on this Mac.
    func removeHelper() async {
        needsAgentImport = false
        UserDefaults.standard.set(false, forKey: Self.optedInKey)
        if let rootClient {
            if let client { _ = try? await client.stop() }
            do { loginItem = try await rootClient.setLoginItem(enabled: false); lastError = nil } catch { lastError = Self.describe(error) }
            try? await rootClient.quitHelper()
        }
        pollTask?.cancel(); pollTask = nil
        refreshGeneration += 1
        refreshTask?.cancel(); refreshTask = nil
        rootClient = nil; state = nil; agents = []; controlPlanePairing = nil; controlPlanePairingStatus = nil; reachability = .notStarted; loginItem = nil
        refreshRegistrationStatus()
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    // MARK: Observation

    @ObservationIgnored private weak var personalModel: AppModel?
    private(set) var needsAgentImport = false
    private(set) var exchangingKey = false
    private var activating = false

    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var authorizing = Set<String>()

    private func handleAccess(_ id: String) async {
        guard let model = personalModel, let descriptor = Self.loadDescriptor(),
              authorizing.insert(id).inserted else { return }
        defer { authorizing.remove(id) }
        let root = LocalAgentHostClient(descriptor: descriptor)
        guard let row = try? await root.agents().first(where: { $0.id == id }) else { return }
        let client = root.scoped(to: id)
        guard let request = try? await client.challenge(), request.agent == row.agentNpub else { return }
        do {
            guard let scope = model.selectedWorkspaceBoundary else { throw IdentityError.locked }
            let next = try await model.managedAccess(client, npub: row.agentNpub, scope: scope,
                                                     provider: request.provider, challenge: request)
            try await model.commitManaged(client, previous: request.provider, next: next, npub: row.agentNpub, scope: scope) {
                try await client.answer(request, provider: next, failure: nil)
            }
        } catch {
            try? await client.answer(request, provider: nil, failure: "Managed access failed. " + error.localizedDescription)
        }
    }

    func bindPersonalUnlock(_ model: AppModel) {
        if wakeObserver == nil {
            wakeObserver = DistributedNotificationCenter.default().addObserver(forName: ManagedChallenge.wake, object: nil, queue: .main) { [weak self] note in
                guard let id = note.object as? String else { return }
                Task { @MainActor in await self?.handleAccess(id) }
            }
        }
        personalModel = model
        if model.isUnlocked { activate() }
        else { observe() }
    }

    func exchangeAgentKey(userImport: Bool = false) async {
        guard !exchangingKey, optedIn, userImport || !needsAgentImport,
              personalModel?.isUnlocked == true, let personal = personalModel?.macIdentityVault,
              let root = Self.hostRoot(), FileManager.default.fileExists(atPath: root.appendingPathComponent("key.sock").path)
        else { return }
        exchangingKey = true
        defer { exchangingKey = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try AgentKeyChannel.unlock(root: root, helper: Self.helperAppURL, userImport: userImport,
                                           read: personal.agentKey, save: personal.preserveAgentKey)
            }.value
            needsAgentImport = false
            lastError = nil
            if userImport {
                await waitForHost(seconds: 20)
                if optedIn, let rootClient { loginItem = try? await rootClient.setLoginItem(enabled: true) }
            }
        } catch AgentKeyChannel.Failure.needsImport {
            needsAgentImport = true
            if userImport { lastError = "The previous key could not be imported. Your credentials are unchanged." }
        } catch AgentKeyChannel.Failure.unavailable {
            // The host may still be binding or may already have finished booting.
        } catch {
            lastError = "Could not verify the local agent or unlock its vault. Your credentials have been kept."
        }
    }

    /// Called when the app launches or Settings opens. Reconnects to an already-running helper and, if the owner opted in,
    /// starts this bundle's helper when none is answering (including after a stale control-endpoint.json or app upgrade).
    func activate() {
        #if DEBUG
        if layoutSample { return }
        #endif
        refreshRegistrationStatus()
        guard optedIn else { reachability = Self.loadDescriptor() == nil ? .notStarted : .unknown; if Self.loadDescriptor() != nil { startPolling() }; return }
        startPolling()
        guard bundleProblem == nil, !busy, !activating else { return }
        activating = true
        Task {
            defer { activating = false }
            await refresh()
            guard optedIn, bundleProblem == nil, !busy else { return }
            if reachability != .connected {
                await launchHelper()
                await waitForHost(seconds: 20)
            }
            if needsStaleHelperReplacement {
                await replaceStaleHelperIfNeeded()
                if let rootClient { loginItem = try? await rootClient.setLoginItem(enabled: true) }
                await refresh()
            }
        }
    }

    /// For pages that merely show agents: reads whatever helper is already running and keeps it fresh, but never starts anything.
    /// Starting the helper is only for the owner's Turn on action and the one-time launch activation above.
    func observe() {
        #if DEBUG
        if layoutSample { return }
        #endif
        refreshRegistrationStatus()
        if optedIn || Self.loadDescriptor() != nil { startPolling() } else { reachability = .notStarted }
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.exchangeAgentKey()
                await self?.refresh(coalescing: true)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }

    private func waitForHost(seconds: Int) async {
        for _ in 0..<(seconds * 4) {
            await exchangeAgentKey()
            if needsAgentImport { return }
            await refresh()
            if reachability == .connected { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    #if DEBUG
    /// Layout screenshots only (`-AmbulandoMacAgentsLayoutSample`): fills the list with clearly synthetic rows and stops refresh
    /// from replacing them. Never reachable in a release build and never talks to a helper.
    private(set) var layoutSample = false
    private var layoutSampleProfile = LocalAgentProfile(name: "Socrates", displayName: "Socrates on this Mac", about: "An example local agent.")
    func injectLayoutSample(device name: String) {
        layoutSample = true
        let deviceId = "layout-sample-device"
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        func decode<T: Decodable>(_ json: [String: Any]) -> T { try! decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: json)) }
        device = decode(["deviceId": deviceId, "name": name, "createdAt": "2026-12-11T00:00:00Z"])
        func row(_ id: String, _ title: String, _ folder: String?, _ state: String, _ conn: String, _ enrolled: Int) -> LocalAgentSummary {
            var json: [String: Any] = ["id": id, "name": title, "slug": id, "deviceId": deviceId, "deviceName": name, "agentNpub": "npub1layoutsample\(id)",
                                       "desiredState": state, "connectionState": conn, "providerMode": "byo_openrouter", "enrolledWorkspaceCount": enrolled, "isOriginal": id == "primary"]
            if let folder { json["baseFolder"] = folder }
            return decode(json)
        }
        agents = [row("socrates", "Socrates", NSHomeDirectory() + "/.ambulando/socrates", "enabled", "connected", 1),
                  row("plato", "Plato", NSHomeDirectory() + "/.ambulando/plato-with-a-very-long-folder-name-for-wrapping/notes", "enabled", "reconnecting", 0),
                  row("primary", "Mac agent", nil, "stopped", "stopped", 0)]
        reachability = .connected
    }
    #endif

    // Polls and appearances share the current read. A mutation needs a subsequent
    // read, even if the selection did not change during the first one.
    func refresh(coalescing: Bool = false) async {
        if let refreshTask {
            await refreshTask.value
            if coalescing || Task.isCancelled { return }
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { await self.readHelper() }
        refreshTask = task
        await task.value
        if generation == refreshGeneration { refreshTask = nil }
    }

    private func readHelper() async {
        #if DEBUG
        if layoutSample {
            if let agent = selectedAgent {
                let json: [String: Any] = [
                    "health": ["ok": true, "version": LocalAgentHostEngine.hostVersion, "pid": 0, "agentNpub": agent.agentNpub,
                               "desiredState": agent.desiredState.rawValue, "connectionState": agent.connectionState.rawValue,
                               "internetAllowed": false, "internetMode": "off", "providerMode": "managed_tinfoil",
                               "modelId": Self.managedModel, "enrolledWorkspaceCount": agent.enrolledWorkspaceCount,
                               "uncertainOutboxCount": 0, "interruptedJobCount": 0, "updatedAt": "2026-12-11T00:00:00Z"],
                    "folders": [], "internet": ["mode": "off", "revision": 1],
                    "provider": ["mode": "managed_tinfoil", "modelId": Self.managedModel,
                                 "openRouterBaseURL": "https://openrouter.ai/api/v1"],
                    "openRouterKeyStored": false, "bindings": [], "recentJobs": [], "piRuntimeAvailable": true, "installedCLIs": []
                ]
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                state = try? decoder.decode(LocalAgentStateSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
            }
            return
        }
        #endif
        refreshRegistrationStatus()
        guard let descriptor = Self.loadDescriptor() else {
            rootClient = nil; clientPort = 0; connectedHelperBundlePath = nil
            loginItem = nil; controlPlanePairing = nil; controlPlanePairingStatus = nil
            reachability = optedIn ? .unreachable("The agent helper is not running.") : .notStarted
            return
        }
        await readEndpoint(descriptor)
    }

    func readEndpoint(_ descriptor: HostControlEndpointDescriptor) async {
        let generation = refreshGeneration
        let selected = selectedAgentId
        let helper = LocalAgentHostClient(descriptor: descriptor)
        do {
            let rows = try await helper.agents()
            let machine = try await helper.device()
            let registration = try? await helper.loginItemStatus()
            let pairingStatus = try? await helper.pairingStatus()
            let pairing: AgentControlPairing?
            if let pairingStatus {
                pairing = pairingStatus.saved
            } else {
                pairing = (try? await helper.controlPlanePairing()) ?? nil
            }
            let requested = selected.flatMap { id in rows.contains { $0.id == id } ? id : nil }
            let snapshot = try await helper.scoped(to: requested).state()
            guard !Task.isCancelled, generation == refreshGeneration, selected == selectedAgentId else { return }
            rootClient = helper
            clientPort = descriptor.port
            if agents != rows { agents = rows }
            if device != machine { device = machine }
            if loginItem != registration { loginItem = registration }
            if controlPlanePairingStatus != pairingStatus { controlPlanePairingStatus = pairingStatus }
            if controlPlanePairing != pairing { controlPlanePairing = pairing }
            if selected != requested { selectedAgentId = requested }
            // The helper timestamps every health read, including idle polls.
            var previous = state
            previous?.health.updatedAt = snapshot.health.updatedAt
            if previous != snapshot { state = snapshot }
            if connectedHelperBundlePath != descriptor.helperBundlePath { connectedHelperBundlePath = descriptor.helperBundlePath }
            if reachability != .connected { reachability = .connected }
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration, selected == selectedAgentId else { return }
            rootClient = nil; clientPort = 0; connectedHelperBundlePath = nil; controlPlanePairing = nil; controlPlanePairingStatus = nil
            reachability = .unreachable("The agent helper is not answering (\(Self.describe(error))).")
        }
    }

    // MARK: Descriptor discovery (outside the sandbox container; read-only entitlement in AmbulandoMac.entitlements)

    nonisolated static func hostRoot() -> URL? {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
            .appendingPathComponent("Library/Application Support/AmbulandoLocalAgent", isDirectory: true)
    }

    nonisolated static func loadDescriptor() -> HostControlEndpointDescriptor? {
        guard let url = hostRoot()?.appendingPathComponent("control-endpoint.json"),
              let descriptor = try? LocalAgentHostClient.loadDescriptor(from: url),
              kill(descriptor.pid, 0) == 0 || errno == EPERM else { return nil }
        return descriptor
    }

    // MARK: Agents on this device

    var selectedAgent: LocalAgentSummary? { agents.first { $0.id == (selectedAgentId ?? "primary") } }

    func select(agentId: String?) async {
        selectedAgentId = agentId == "primary" ? nil : agentId
        state = nil; lastError = nil; enrolmentError = nil; notice = nil
        await refresh()
    }

    /// Creates an agent with its own identity and base folder on this computer (the host does the work), then selects it.
    func createAgent(model: AppModel, scope: WorkspaceBoundary?, name: String, baseFolder: String?, cli: BYOCLIKind? = nil, claudeToken: String? = nil, numesModel: String? = nil, numesContext: Int = 0) async -> (id: String, npub: String, linked: Bool)? {
        guard let rootClient, !busy else { return nil }
        busy = true; defer { busy = false }
        do {
            guard let scope, model.agentAccount != nil, scope == model.selectedWorkspaceBoundary else {
                throw LocalAgentError.message("Unlock your account and select a workspace before creating an agent.")
            }
            let token = cli == .claudeCode ? claudeToken : nil
            let created = try await rootClient.createAgent(name: name, baseFolder: baseFolder, claudeToken: token)
            selectedAgentId = created.id; state = nil; lastError = nil; notice = nil
            let host = rootClient.scoped(to: created.id)
            do {
                var config = try await host.state().provider
                if let numesModel {
                    config = config.switching(to: .byoNumes)
                    config.modelId = numesModel
                    config.routerContext = numesContext
                } else if let cli, token == nil {
                    config = config.switching(to: .byoCLISDK)
                    config.cliKind = cli
                }
                config.managedBoundary = scope.id
                config.managedWorkspace = scope.workspaceId
                try await host.setProvider(config)
                guard try await host.state().provider == config else {
                    throw LocalAgentError.message("Provider readback failed.")
                }
                try await model.verifyAgent(host, npub: created.agentNpub, scope: scope, link: true)
            } catch {
                await refresh()
                lastError = "Agent created. Check account linking and Model access. " + error.localizedDescription
                return (created.id, created.agentNpub, false)
            }
            await refresh()
            return (created.id, created.agentNpub, true)
        } catch { lastError = Self.describe(error); return nil }
    }

    func openHome(_ id: String) async throws {
        guard let rootClient else { throw LocalAgentError.message("Start the local agent first.") }
        try await rootClient.scoped(to: id).openHome()
    }

    func removeAgent(_ id: String) async {
        guard let rootClient, id != "primary" else { return }
        do {
            guard let row = try await rootClient.agents().first(where: { $0.id == id }),
                  let connection = personalModel?.connection,
                  let owner = AmbulandoCore.NostrKeys.publicKeyHex(npub: connection.signerNpub),
                  let key = AmbulandoCore.NostrKeys.publicKeyHex(npub: row.agentNpub) else {
                throw LocalAgentError.message("Reconnect before deleting the local agent.")
            }
            _ = try await rootClient.scoped(to: id).accountSettings(owner: owner, origin: connection.origin, agent: key)
            try await RouterOverrideSlot.deleteAgent(origin: connection.origin, owner: owner, agent: key) {
                try await rootClient.removeAgent(id: id)
            }
            if selectedAgentId == id { selectedAgentId = nil; state = nil }
        }
        catch {
            await refresh()
            lastError = (error as? RouterOverrideSlot.RecoveryError)?.localizedDescription ?? Self.describe(error)
            return
        }
        await refresh()
    }

    // MARK: Setup actions

    func uploadAvatar(_ image: PrimalAvatar, npub: String) async throws -> URL {
        guard let client, agentNpub == npub, selectedAgent?.agentNpub == npub else {
            throw CancellationError()
        }
        let url = try await client.uploadAvatar(image, npub: npub)
        guard agentNpub == npub, selectedAgent?.agentNpub == npub else { throw CancellationError() }
        return url
    }

    func loadProfile() async throws -> LocalAgentProfile {
        #if DEBUG
        if layoutSample { return layoutSampleProfile }
        #endif
        guard let client else { throw LocalAgentError.message("Start the local agent first.") }
        let fallback = selectedAgent?.name ?? "Mac agent"
        return try await client.profile() ?? LocalAgentProfile(name: fallback)
    }

    func saveProfile(_ profile: LocalAgentProfile) async throws -> LocalAgentProfileSave {
        #if DEBUG
        if layoutSample {
            layoutSampleProfile = profile
            return LocalAgentProfileSave(profile: profile, published: false)
        }
        #endif
        guard let client else { throw LocalAgentError.message("Start the local agent first.") }
        let result = try await client.saveProfile(profile)
        await refresh()
        return result
    }

    /// Adds the host's public key as an agent member of the selected workspace (owner only), then enrols the host for that
    /// workspace's addressed notifications. Both steps report their exact failure.
    @discardableResult func enrol(model: AppModel) async -> Bool {
        guard let client, let npub = agentNpub else { lastError = "Start the local agent first."; return false }
        guard !busy else { return false }
        busy = true; defer { busy = false }
        lastError = nil; notice = nil; enrolmentError = nil
        guard let boundary = model.selectedWorkspaceBoundary, let workspace = model.selectedWorkspace,
              let connection = model.connection, let manager = model.manager else {
            lastError = "Select and unlock the workspace before enrolling."
            return false
        }
        defer { enrolmentProgress = nil }
        func current() -> Bool { model.isUnlocked && boundary == model.selectedWorkspaceBoundary && npub == agentNpub }
        var confirmed = false
        var step = "Workspace membership and key delivery"
        do {
            guard let owner = workspace.ownerNpub, owner == boundary.signerNpub else { throw IdentityError.locked }
            guard let build = Self.appBuild, state?.health.build == build else {
                throw ManagementError.unexpected("Restart the local agent to load this Mac build before enrolling.")
            }
            enrolmentProgress = (boundary, step)
            let target = try await model.addLocalAgentMember(agentNpub: npub)
            guard target.ownerNpub == owner, target.humanNpub == owner, current() else { return false }
            step = "Automatic group membership"
            enrolmentProgress = (boundary, step)
            try await manager.confirmAgentGroups(connection, workspace, npub: npub, encrypted: target.encrypted)
            guard current() else { return false }
            step = "Notification profile, subscription and connection"
            enrolmentProgress = (boundary, step)
            let binding = try await client.enroll(origin: target.origin, workspaceId: target.workspaceId, appNpub: target.appNpub, trustedAuthors: [target.humanNpub], encrypted: target.encrypted)
            guard current() else { return false }
            guard binding.enabled, binding.agentNpub == npub, binding.origin == target.origin,
                  binding.appNpub == target.appNpub, binding.workspaceId == target.workspaceId,
                  binding.subscriptionId != nil, binding.cursor != nil else {
                throw ManagementError.unexpected("The helper did not confirm this workspace subscription.")
            }
            var result = "Notification check passed for \(workspace.label). Send a mention to test a reply."
            if let summary = selectedAgent, summary.agentNpub == npub {
                do { try await manager.fillAgentName(connection, workspace, npub: npub, name: summary.name) }
                catch { result += " Refresh the directory to check the agent name." }
            }
            if current() { notice = result; confirmed = true }
        } catch {
            if current() { enrolmentError = (boundary, "\(step) · \(Self.describeEnrolment(error))") }
        }
        await refresh()
        return confirmed && current()
    }

    func revokeEnrolment(_ id: String) async {
        guard let client else { return }
        do { try await client.revokeEnrollment(bindingId: id) } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func useLocalDirectory(_ path: String, npub: String) async {
        guard !busy, let client, selectedAgent?.agentNpub == npub else { return }
        busy = true
        defer { busy = false }
        lastError = nil
        do { try await client.setDefaultDirectory(path) } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func setUnrestrictedAccess(_ enabled: Bool, for npub: String) async {
        guard let client, state?.health.agentNpub == npub else { return }
        do { try await client.setUnrestrictedAccess(enabled) } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func setFolders(_ folders: [FolderGrant]) async {
        guard let client else { return }
        do { try await client.setFolders(folders) } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func chooseFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Allow agent"; panel.message = "Choose a folder the local agent may read and change."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var grants = state?.folders ?? []
        guard !grants.contains(where: { $0.canonicalPath == canonicalFilesystemPath(url.path) }) else { return }
        grants.append(FolderGrant(path: url.path, mode: .readWrite))
        await setFolders(grants)
    }

    func setInternet(_ mode: InternetPermissionMode) async {
        guard let client else { return }
        do { _ = try await client.setInternet(mode); lastError = nil } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func revokeInternet() async {
        guard let client else { return }
        do { _ = try await client.revokeInternet(); lastError = nil } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func updateClaudeToken(_ token: String?, for npub: String) async {
        guard !busy, let client, agentNpub == npub, selectedAgent?.agentNpub == npub else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.updateClaudeToken(token)
            lastError = nil
        } catch {
            lastError = "Could not update the Claude subscription token. Check the token and helper version."
        }
        await refresh()
    }

    func clearOpenRouterKey() async {
        guard let client else { return }
        do { try await client.clearOpenRouterKey(); lastError = nil } catch { lastError = Self.describe(error) }
        await refresh()
    }

    /// The first useful task: a real Pi Durable (or installed CLI) run inside a granted folder. The outcome shown is the
    /// host's recorded job status and result, including its exact error when inference is not configured.
    func runTask(prompt: String, folder: String) async {
        guard let client, !taskRunning else { return }
        taskRunning = true; lastError = nil
        defer { taskRunning = false }
        let selected = selectedAgentId
        do { _ = try await client.runLocalTask(prompt: prompt, folderPath: folder, wait: false) }
        catch { if selected == selectedAgentId { lastError = Self.describe(error) } }
        await refresh()
    }

    func cancelTask(_ id: String) async {
        guard let client else { return }
        do { try await client.cancelJob(id) } catch { lastError = Self.describe(error) }
        await refresh()
    }

    // Reading settings never provisions access.
    private(set) var spendingStatus: String?
    private(set) var creditScope: String?

    func checkRelay(model: AppModel) async {
        guard let scope = model.selectedWorkspaceBoundary, let npub = agentNpub,
              let provider = state?.provider else { return }
        let key = scope.id + npub
        creditScope = key
        relayAccount = nil
        spendingStatus = nil
        canRenewSpending = false
        do {
            let payer = try await model.relayClient()
            let origin = ManagedRelayPayerClient.origin
            let account = try ManagedRelayAccount.parse(try await payer.account(origin: origin), payer: scope.signerNpub)
            guard creditScope == key, !Task.isCancelled else { return }
            relayAccount = account
            guard provider.tinfoilPayerAccountId == nil || provider.tinfoilPayerAccountId == account.accountId else {
                spendingStatus = "Payer changed. Approve spending again."
                return
            }
            guard provider.tinfoilGrantId != nil, provider.spendingRevoked != true else { return }
            guard provider.managedBoundary == nil || provider.managedBoundary == scope.id else {
                spendingStatus = "Payer or workspace changed. Approve again."
                return
            }
            let row = try RelayGrantRecord.resolve(try await payer.grants(origin: origin), account: account,
                payer: scope.signerNpub, agent: npub, workspace: scope.workspaceId, config: provider,
                rolledBack: AppModel.rolledBackGrants(provider, npub: npub, scope: scope))
            guard creditScope == key, !Task.isCancelled else { return }
            canRenewSpending = true
            if let until = provider.spendingUntil ?? row?.expiry, provider.spendingTerm != .forever {
                spendingStatus = "Approved until " + until.formatted()
            } else { spendingStatus = "Approved forever" }
        } catch {
            if creditScope == key, !Task.isCancelled {
                canRenewSpending = (error as? SpendingFailure) == .expired
                spendingStatus = error.localizedDescription
            }
        }
    }

    func changeSpending(_ term: SpendingTerm?, model: AppModel, key: String, expected: ProviderConfiguration) async {
        guard let client, let state, let scope = model.selectedWorkspaceBoundary, !busy,
              selectedAgent?.agentNpub == state.health.agentNpub, state.provider == expected,
              scope.id + state.health.agentNpub == key else { return }
        busy = true
        defer { busy = false }
        relayError = nil
        do {
            try await model.updateSpending(client, state: state, scope: scope, term: term)
        } catch { relayError = error.localizedDescription }
        await refresh()
    }

    static let managedModel = ProviderConfiguration.managedDefault.modelId

    // MARK: Errors

    private static func describe(_ error: Error) -> String { error.localizedDescription }

    private static func describeEnrolment(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.contains("agent_workspace_membership_required") {
            return "Only the workspace owner can add the local agent to this workspace (agent_workspace_membership_required)."
        }
        if text.contains("fresh_operation_unsupported") {
            return "This workspace's NStack does not offer the generic membership route the local agent needs (fresh_operation_unsupported)."
        }
        return text
    }
}

extension MacLocalAgentBridge {
    func trustAuthors(_ keys: [String], binding: WorkspaceEnrollmentBinding,
                      boundary: WorkspaceBoundary, model: AppModel) async {
        for key in keys {
            guard !Task.isCancelled, !busy, let live = state?.bindings.first(where: {
                $0.id == binding.id && $0.agentNpub == binding.agentNpub
            }) else { return }
            if live.trustedAuthors.contains(key) { continue }
            await changeAuthor(key, allow: true, binding: live, boundary: boundary, model: model)
            guard lastError == nil,
                  state?.bindings.contains(where: { $0.id == binding.id && $0.trustedAuthors.contains(key) }) == true
            else {
                lastError = lastError ?? "Group update interrupted. Review the trusted authors before retrying."
                return
            }
        }
    }

    func changeAuthor(_ key: String, allow: Bool, binding: WorkspaceEnrollmentBinding,
                      boundary: WorkspaceBoundary, model: AppModel) async {
        guard !busy, let client, let sync = model.sync, let store = model.store,
              let nonce = binding.authorNonce else { return }
        busy = true
        defer { busy = false }
        lastError = nil
        notice = nil
        func current() -> Bool {
            model.isUnlocked && model.selectedWorkspaceBoundary == boundary &&
            model.selectedWorkspace?.ownerNpub == boundary.signerNpub &&
            model.connection?.signerNpub == boundary.signerNpub &&
            binding.trustedAuthors.first == boundary.signerNpub &&
            binding.origin == boundary.origin && binding.workspaceId == boundary.workspaceId &&
            binding.appNpub == boundary.appNpub && binding.agentNpub == agentNpub &&
            selectedAgent?.agentNpub == binding.agentNpub && binding.enabled &&
            state?.bindings.contains(where: { $0.id == binding.id && $0.authorNonce == nonce }) == true
        }
        do {
            guard current() else { throw IdentityError.locked }
            if allow {
                let members = try await store.reader.members(workspaceId: boundary.workspaceId)
                guard members.contains(where: { $0.npub == key }) else {
                    throw LocalAgentError.message("This author is no longer in the workspace directory.")
                }
            }
            try await sync.identity.requireSigner(npub: boundary.signerNpub)
            guard current() else { throw IdentityError.locked }
            let tags = AuthorChange.tags(binding, nonce: nonce, author: key, allow: allow)
            let event = try await sync.identity.sign(AmbulandoCore.NostrEventTemplate(
                kind: AuthorChange.kind, tags: tags, content: "", createdAt: Int(Date().timeIntervalSince1970)))
            guard current() else { throw IdentityError.locked }
            let proof = try JSONDecoder().decode(AmbulandoLocalAgent.NostrEvent.self, from: JSONEncoder().encode(event))
            _ = try await client.changeAuthor(AuthorChange(bindingId: binding.id, author: key, allow: allow, proof: proof))
        } catch { lastError = Self.describe(error) }
        await refresh()
    }
}
