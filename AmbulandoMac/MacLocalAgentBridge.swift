import AmbulandoCore
import AmbulandoLocalAgent
import AppKit
import Foundation
import ServiceManagement

/// WP1 -> WP6 bridge inside the sandboxed Mac app: registers the bundled companion host (`SMAppService.agent`), finds its
/// authenticated loopback endpoint, and mirrors its persisted state (connection, grants, provider, enrolments, jobs) for the
/// Settings "Local agent" section. The app holds no agent keys, provider secrets or run state of its own; it only asks the host.
@MainActor
@Observable
final class MacLocalAgentBridge {
    static let launchAgentPlistName = "studio.otherstuff.ambulando.mac.agent-host.plist"
    /// Remembers that the owner turned the agent on, so launch re-registers the helper if macOS dropped it. Explicit Stop is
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
    private(set) var notice: String?
    private(set) var busy = false
    private(set) var taskRunning = false
    private(set) var lastTask: LocalAgentJob?

    /// Development preview relay (no checkout, no hosted subscription): the live managed relay in test billing mode.
    static let previewRelayDefault = "https://ambulando-ai.a.otherstuff.ai"
    static let relayOriginKey = "localAgent.relayOrigin"
    private(set) var relayStatus: String?
    private(set) var relayAccount: ManagedRelayAccount?
    private(set) var relayError: String?

    var relayOrigin: String { UserDefaults.standard.string(forKey: Self.relayOriginKey) ?? Self.previewRelayDefault }

    private var rootClient: LocalAgentHostClient?
    private var clientPort: UInt16 = 0
    /// Every agent-scoped action addresses the selected agent; nil is the original Mac agent (Settings > Local agent).
    private(set) var selectedAgentId: String?
    private(set) var agents: [LocalAgentSummary] = []
    private(set) var device: LocalDeviceIdentity?
    private var client: LocalAgentHostClient? { rootClient?.scoped(to: selectedAgentId) }
    private var pollTask: Task<Void, Never>?

    init() { refreshRegistrationStatus() }

    var optedIn: Bool { UserDefaults.standard.bool(forKey: Self.optedInKey) }
    var agentNpub: String? { state?.health.agentNpub }

    // MARK: Registration

    func refreshRegistrationStatus() {
        switch SMAppService.agent(plistName: Self.launchAgentPlistName).status {
        case .notRegistered: registrationStatus = .notRegistered
        case .enabled: registrationStatus = .enabled
        case .requiresApproval: registrationStatus = .requiresApproval
        case .notFound: registrationStatus = .notFound
        @unknown default: registrationStatus = .unknown
        }
    }

    /// Opt in: register the bundled helper, wait for it to publish its endpoint, then clear any earlier Stop.
    func turnOn() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        UserDefaults.standard.set(true, forKey: Self.optedInKey)
        lastError = nil; notice = nil
        registerHelperIfNeeded()
        guard registrationStatus == .enabled else {
            if registrationStatus == .requiresApproval {
                notice = "Allow Ambulando in System Settings > General > Login Items & Extensions, then come back here."
            } else if registrationStatus == .notFound {
                lastError = "The agent helper is missing from this build of Ambulando. Rebuild with scripts/mac-install.sh, which bundles it."
            }
            startPolling()
            return
        }
        await waitForHost(seconds: 12)
        if let client {
            do { _ = try await client.start() } catch { lastError = Self.describe(error) }
        }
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

    /// Remove the helper from Login Items completely (also forgets the opt-in). The host's data and Keychain items remain.
    func removeHelper() async {
        UserDefaults.standard.set(false, forKey: Self.optedInKey)
        if let client { _ = try? await client.stop() }
        do { try await SMAppService.agent(plistName: Self.launchAgentPlistName).unregister(); lastError = nil }
        catch { lastError = Self.describe(error) }
        pollTask?.cancel(); pollTask = nil
        rootClient = nil; state = nil; agents = []; reachability = .notStarted
        refreshRegistrationStatus()
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private func registerHelperIfNeeded() {
        refreshRegistrationStatus()
        guard registrationStatus == .notRegistered || registrationStatus == .notFound else { return }
        do { try SMAppService.agent(plistName: Self.launchAgentPlistName).register(); lastError = nil }
        catch { lastError = Self.describe(error) }
        refreshRegistrationStatus()
    }

    // MARK: Observation

    /// Called when the app launches or Settings opens. Reconnects to an already-running helper and, if the owner opted in,
    /// makes sure it is registered; never registers anything before the owner has opted in.
    func activate() {
        refreshRegistrationStatus()
        if optedIn, registrationStatus == .notRegistered { registerHelperIfNeeded() }
        guard optedIn || registrationStatus == .enabled else { reachability = .notStarted; return }
        startPolling()
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }

    private func waitForHost(seconds: Int) async {
        for _ in 0..<(seconds * 4) {
            await refresh()
            if reachability == .connected { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func refresh() async {
        refreshRegistrationStatus()
        guard let descriptor = Self.loadDescriptor() else {
            rootClient = nil; clientPort = 0
            reachability = registrationStatus == .enabled ? .unreachable("The agent helper is registered but has not started yet.") : .notStarted
            return
        }
        if rootClient == nil || clientPort != descriptor.port {
            rootClient = LocalAgentHostClient(descriptor: descriptor); clientPort = descriptor.port
        }
        do {
            if let rootClient {
                agents = try await rootClient.agents()
                device = try await rootClient.device()
                if let selectedAgentId, !agents.contains(where: { $0.id == selectedAgentId }) { self.selectedAgentId = nil }
            }
            state = try await client?.state()
            reachability = .connected
        } catch {
            rootClient = nil; clientPort = 0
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
        state = nil; lastTask = nil; lastError = nil; notice = nil
        await refresh()
    }

    /// Creates an agent with its own identity and base folder on this computer (the host does the work), then selects it.
    func createAgent(name: String, baseFolder: String?) async -> Bool {
        guard let rootClient, !busy else { return false }
        busy = true; defer { busy = false }
        do {
            let created = try await rootClient.createAgent(name: name, baseFolder: baseFolder)
            selectedAgentId = created.id; state = nil; lastError = nil; notice = nil
            await refresh()
            return true
        } catch { lastError = Self.describe(error); return false }
    }

    func removeAgent(_ id: String) async {
        guard let rootClient, id != "primary" else { return }
        do { try await rootClient.removeAgent(id: id); if selectedAgentId == id { selectedAgentId = nil; state = nil } }
        catch { lastError = Self.describe(error) }
        await refresh()
    }

    // MARK: Setup actions

    /// Adds the host's public key as an agent member of the selected workspace (owner only), then enrols the host for that
    /// workspace's addressed notifications. Both steps report their exact failure.
    func enrol(model: AppModel) async {
        guard let client, let npub = agentNpub else { lastError = "Start the local agent first."; return }
        guard !busy else { return }
        busy = true; defer { busy = false }
        lastError = nil; notice = nil
        do {
            let target = try await model.addLocalAgentMember(agentNpub: npub)
            _ = try await client.enroll(origin: target.origin, workspaceId: target.workspaceId, appNpub: target.appNpub, trustedAuthors: [target.humanNpub])
            notice = "Enrolled. Mention the agent in this workspace to give it work."
        } catch { lastError = Self.describeEnrolment(error) }
        await refresh()
    }

    func revokeEnrolment(_ id: String) async {
        guard let client else { return }
        do { try await client.revokeEnrollment(bindingId: id) } catch { lastError = Self.describe(error) }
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

    func setProvider(_ config: ProviderConfiguration) async {
        guard let client else { return }
        do { try await client.setProvider(config); lastError = nil } catch { lastError = Self.describe(error) }
        await refresh()
    }

    func saveOpenRouterKey(_ key: String) async {
        guard let client else { return }
        do { try await client.setOpenRouterKey(key); lastError = nil } catch { lastError = Self.describe(error) }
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
        taskRunning = true; lastTask = nil; lastError = nil
        defer { taskRunning = false }
        do { lastTask = try await client.runLocalTask(prompt: prompt, folderPath: folder) }
        catch { lastError = Self.describe(error) }
        await refresh()
    }

    func cancelTask() async {
        guard let client else { return }
        _ = try? await client.cancelActiveJob()
    }

    // MARK: Managed preview (real signed grant and metered inference; no checkout, no automatic funding)

    /// Reads the relay's public health and, with the human's signature, the human's own balance. Reports exact failures.
    func checkRelay(model: AppModel) async {
        relayError = nil
        do {
            var request = URLRequest(url: URL(string: relayOrigin + "/health")!)
            request.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: request)
            let health = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let enabled = health["relay_enabled"] as? Bool == true
            let mode = health["payment_mode"] as? String ?? "unknown"
            relayStatus = (enabled ? "Relay enabled" : "Relay not enabled (no service key)") + ", payment mode \(mode)"
        } catch { relayStatus = nil; relayError = "Relay unreachable: \(Self.describe(error))"; return }
        do { relayAccount = try await model.managedRelayAccount(relayOrigin: relayOrigin) }
        catch { relayAccount = nil; relayError = "Account check failed: \(Self.describe(error))" }
    }

    /// Signs a bounded spending grant for this agent key, then points the host at the relay and that grant.
    func setUpManagedPreview(model: AppModel, days: Int) async {
        guard let client, let npub = agentNpub, let provider = state?.provider else { lastError = "Start the local agent first."; return }
        guard !busy else { return }
        busy = true; defer { busy = false }
        relayError = nil
        do {
            let account = try await model.managedRelayAccount(relayOrigin: relayOrigin)
            relayAccount = account
            let grant = try await model.createManagedRelayGrant(relayOrigin: relayOrigin, agentNpub: npub, accountId: account.accountId, days: days)
            var next = provider
            next.mode = .managedTinfoil
            next.modelId = Self.managedModel
            next.tinfoilRelayOrigin = relayOrigin
            next.tinfoilGrantId = grant.grantId
            next.tinfoilPayerAccountId = grant.accountId
            try await client.setProvider(next)
            notice = "Managed preview grant created for \(days) days."
        } catch { relayError = "Managed setup failed: \(Self.describe(error))" }
        await refresh()
    }

    static let managedModel = "gpt-oss-120b"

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
