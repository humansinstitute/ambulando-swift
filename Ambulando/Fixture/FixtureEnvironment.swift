import AmbulandoCore
import Foundation
import ImageIO
import Observation
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers

/// Local sample data for UI automation and demos, mandatory in Test builds and opt-in in Debug
/// with `-AmbulandoUITestFixture`. Every app code path (identity vault, signing, store, sync engine,
/// outbox) runs for real; only the network transport is replaced by an in-process stand-in for Tower, so nothing
/// leaves the device. The identity is a throwaway key generated on first fixture launch, never a user's key.
/// The UI labels this mode on every screen; it is not evidence of live Tower behaviour.
@MainActor
@Observable
final class FixtureEnvironment {
    static var requested: Bool {
        #if AMBULANDO_TEST
        true
        #else
        (Bundle.main.bundleIdentifier?.hasSuffix(".test") == true) || ProcessInfo.processInfo.arguments.contains("-AmbulandoUITestFixture")
        #endif
    }
    nonisolated static let origin = "https://fixture.ambulando.invalid"
    nonisolated static let pin = "135790"
    let studioWorkspaceId = FixtureTower.studio
    let directory: URL
    let tower: FixtureTower
    let secrets: VaultSecretStore
    /// Test builds use fixture files; opt-in normal Debug fixtures retain their existing credential stores.
    let backgroundCredentials: BackgroundCredentialStore
    /// Synthetic trusted-device session; Test builds never use Keychain.
    let sessionKeys: SessionKeyStore
    /// In-process stand-in for the SSE route, fed from the fixture's event log.
    let events: EventStreamTransport
    /// Sample public profiles and avatars, served without any relay or picture host.
    let profileSource: ProfileSource
    let avatarTransport: AvatarTransport
    private let live: Bool
    /// Diagnostic only (`-AmbulandoDiagnosticPlainKeyboard`): turns off autocorrection/predictive text in the composer
    /// to attribute stalls to system text input. Never used for the budget runs.
    let plainKeyboard = ProcessInfo.processInfo.arguments.contains("-AmbulandoDiagnosticPlainKeyboard")
    private let simulateBackground: Bool
    /// Result of the simulated background refresh (`-AmbulandoFixtureSimulateBackgroundRefresh`), shown on screen.
    private(set) var backgroundSimulation: String?
    private let startLocked: Bool
    private let storm: Bool
    /// Control run for the storm check: same typing and probe window, no database writes.
    private let stormControl: Bool
    private(set) var stormStatus: String?
    /// `-AmbulandoFixtureSlowContextRestore`: reading the saved context takes a second, so a workspace list stored
    /// meanwhile is seen before the launch restore finishes (makes the launch-order check deterministic).
    let slowContextRestore = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureSlowContextRestore")

    var offline: Bool {
        get { access(keyPath: \.offline); return tower.offline }
        set { withMutation(keyPath: \.offline) { tower.offline = newValue } }
    }
    var failScopes: Bool {
        get { access(keyPath: \.failScopes); return tower.failScopes }
        set { withMutation(keyPath: \.failScopes) { tower.failScopes = newValue } }
    }
    var rejectNextSend: Bool {
        get { access(keyPath: \.rejectNextSend); return tower.rejectNext }
        set { withMutation(keyPath: \.rejectNextSend) { tower.rejectNext = newValue } }
    }

    private init(directory: URL, startLocked: Bool, storm: Bool, stormControl: Bool, offline: Bool, live: Bool = false, simulateBackground: Bool = false) {
        self.directory = directory
        self.live = live
        self.simulateBackground = simulateBackground
        self.startLocked = startLocked
        self.storm = storm || stormControl
        self.stormControl = stormControl
        tower = FixtureTower(file: directory.appendingPathComponent("fixture-tower.json"))
        tower.offline = offline
        tower.failScopes = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureScopesFail")
        #if AMBULANDO_TEST
        secrets = FixtureVaultStore(file: directory.appendingPathComponent("test-vault.json"))
        backgroundCredentials = FixtureBackgroundStore(file: directory.appendingPathComponent("test-background.json"))
        sessionKeys = FixtureSessionStore(file: directory.appendingPathComponent("test-session.json"))
        #elseif DEBUG && os(macOS)
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacThreadRegression") {
            secrets = MacRegressionVaultStore()
            backgroundCredentials = MacRegressionBackgroundStore()
            sessionKeys = MacRegressionSessionStore()
        } else {
            secrets = KeychainVaultSecretStore(service: KeychainServices.named("studio.otherstuff.ambulando.native.fixture-vault.v1"))
            backgroundCredentials = KeychainBackgroundCredentialStore(service: Self.backgroundService)
            sessionKeys = KeychainSessionKeyStore(service: Self.sessionService)
        }
        #else
        secrets = KeychainVaultSecretStore(service: KeychainServices.named("studio.otherstuff.ambulando.native.fixture-vault.v1"))
        backgroundCredentials = KeychainBackgroundCredentialStore(service: Self.backgroundService)
        sessionKeys = KeychainSessionKeyStore(service: Self.sessionService)
        #endif
        events = FixtureEventStream(tower: tower)
        profileSource = FixtureProfileSource(tower: tower)
        avatarTransport = FixtureAvatarTransport(tower: tower)
    }

    nonisolated static let backgroundService = KeychainServices.named("studio.otherstuff.ambulando.native.fixture-background.v1")
    nonisolated static let sessionService = KeychainServices.named("studio.otherstuff.ambulando.native.fixture-session.v1")

    /// `-AmbulandoFixtureLive`: another member posts in #general every few seconds (≤ 5 messages), delivered through
    /// the event log and the SSE stand-in, so live updates are visible while the user types.
    func startLiveIfRequested() {
        guard live else { return }
        let tower = tower
        Task.detached(priority: .utility) {
            for n in 1...5 {
                try? await Task.sleep(for: .seconds(3))
                tower.postAsMember(channel: FixtureTower.generalChannel, body: "Live update \(n) from Ana")
            }
        }
    }

    /// `-AmbulandoFixtureAgentActivity`: Rick works on the "Native chat review" conversation, publishing public
    /// commentary through the event log every few seconds with a short (20 s) lease, then replies and completes.
    /// `-AmbulandoFixtureAgentActivityStall` stops after three lines without a terminal state, so the turn shows
    /// "Stopped responding" once its lease plus grace passes. Labelled sample data only.
    func startAgentActivityIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        let stall = arguments.contains("-AmbulandoFixtureAgentActivityStall")
        guard stall || arguments.contains("-AmbulandoFixtureAgentActivity") else { return }
        let tower = tower
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            let channel = FixtureTower.generalChannel, thread = FixtureTower.threadReview
            let id = tower.surfaces.seedActivity(channel: channel, scope: FixtureTower.scopeAmbulando, thread: thread, agent: FixtureTower.rick,
                                                 state: "accepted", label: "Accepted", leaseSeconds: 20, turnId: "fixture-turn-\(UUID().uuidString.prefix(8))",
                                                 triggerMessageId: FixtureTower.uuid(39, "f1c7aaaa"))
            let lines = ["Reading the conversation", "Checking the outbox retry states", "Comparing request ids across retries",
                         "Running the focused outbox tests", "Writing up the answer"]
            for (n, line) in lines.enumerated() {
                if stall && n == 3 { return }
                if let payload = tower.surfaces.publishActivity(id, state: "working", label: "Working", body: line, leaseSeconds: 20) {
                    tower.emitAgentActivity(channel: channel, rowId: id, payload: payload)
                }
                try? await Task.sleep(for: .seconds(4))
            }
            tower.postAsAgent(channel: channel, threadId: thread, body: "Retry states are consistent: every retry reuses the same request id.")
            if let payload = tower.surfaces.publishActivity(id, state: "completed", label: "Completed") {
                tower.emitAgentActivity(channel: channel, rowId: id, payload: payload)
            }
        }
    }

    /// `-AmbulandoFixtureSimulateBackgroundRefresh`: runs the same pipeline a BGAppRefreshTask runs (the simulator
    /// cannot be granted real background windows on demand). Labelled as a simulation in the UI.
    func simulateBackgroundRefreshIfRequested(_ model: AppModel) async {
        guard simulateBackground, backgroundSimulation == nil, let sync = model.sync, let connection = model.connection,
              let workspace = await model.resolvedWorkspace() else { return }
        backgroundSimulation = "simulated background refresh: running"
        // As in the real transition: the foreground stream closes, then a change happens elsewhere, then iOS grants a window.
        await model.liveStream?.stop()
        _ = try? await sync.catchUpEventsAndWait(connection, workspace)
        await sync.engine.waitUntilIdle()
        tower.postAsMember(channel: FixtureTower.generalChannel, body: "Posted while the app was in the background")
        let report = await model.runBackgroundRefresh(budget: .seconds(20))
        backgroundSimulation = "simulated background refresh: \(report.result.rawValue) events=\(report.events)"
    }

    static func fromLaunchArguments() -> FixtureEnvironment? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        #if AMBULANDO_TEST
        // Fault injection verifies that mandatory fixture failure cannot fall back to production.
        #if os(macOS)
        let expectedBundle = "studio.otherstuff.ambulando.mac.test"
        #else
        let expectedBundle = Product.testBundleIdentifier
        #endif
        guard Bundle.main.bundleIdentifier == expectedBundle,
              !args.contains("-AmbulandoTestMissingFixture") else { return nil }
        #else
        // A misconfigured Test bundle must never initialize the legacy Keychain-backed fixture.
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") != true,
              args.contains("-AmbulandoUITestFixture") else { return nil }
        #endif
        #if os(iOS) && !targetEnvironment(simulator)
        // On a physical iPhone a sample-data process looks like a different account to whoever opens the app next, so it
        // needs a second, deliberate flag (a designated test device only, never someone's everyday phone).
        guard args.contains("-AmbulandoFixtureOnDevice") else { return nil }
        #endif
        var cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #if AMBULANDO_TEST
        // Explicit namespace also isolates ad-hoc/unsandboxed launches from normal Debug fixtures.
        cacheRoot = cacheRoot.appendingPathComponent("AmbulandoTest", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "unconfigured-test", isDirectory: true)
        #endif
        var directory = cacheRoot.appendingPathComponent("AmbulandoFixture", isDirectory: true)
        #if os(macOS)
        if args.contains("-AmbulandoMacThreadRegression") {
            // Each in-process interaction run is disposable, including its credentials.
            #if AMBULANDO_TEST
            if args.contains("-AmbulandoMacRuntimeV3Check"), let at = args.firstIndex(of: "-AmbulandoWidgetRun"),
               args.indices.contains(at + 1), UUID(uuidString: args[at + 1]) != nil {
                directory = directory.appendingPathComponent("desktop-widgets-" + args[at + 1], isDirectory: true)
            } else if args.contains("-AmbulandoMacMultiWorkspaceCheck"), let at = args.firstIndex(of: "-AmbulandoWorkspaceRun"), args.indices.contains(at + 1), UUID(uuidString: args[at + 1]) != nil {
                directory = directory.appendingPathComponent("workspace-switch-" + args[at + 1], isDirectory: true)
            } else if args.contains("-AmbulandoMacCachedContentCheck"), let at = args.firstIndex(of: "-AmbulandoCacheRun"), args.indices.contains(at + 1), UUID(uuidString: args[at + 1]) != nil {
                directory = directory.appendingPathComponent("cached-content-" + args[at + 1], isDirectory: true)
            } else if args.contains("-AmbulandoMacAddWorkspaceCheck"), let at = args.firstIndex(of: "-AmbulandoAddWorkspaceRun"), args.indices.contains(at + 1), UUID(uuidString: args[at + 1]) != nil {
                // The relaunch half of the Add workspace check reopens the same disposable run.
                directory = directory.appendingPathComponent("add-workspace-" + args[at + 1], isDirectory: true)
            } else if args.contains("-AmbulandoMacStartupThreadCheck") {
                // Dedicated Test-only namespace permits a real quit/relaunch without touching ordinary fixtures.
                directory = directory.appendingPathComponent("startup-thread-regression", isDirectory: true)
            } else {
                directory = directory.appendingPathComponent("thread-regression-" + UUID().uuidString, isDirectory: true)
            }
            #else
            directory = directory.appendingPathComponent("thread-regression-" + UUID().uuidString, isDirectory: true)
            #endif
        }
        #endif
        if args.contains("-AmbulandoFixtureReset") {
            #if AMBULANDO_TEST
            UserDefaults.standard.removePersistentDomain(forName: expectedBundle)
            #endif
            try? FileManager.default.removeItem(at: directory)
            #if !AMBULANDO_TEST
            if !args.contains("-AmbulandoMacThreadRegression") {
                try? KeychainBackgroundCredentialStore(service: backgroundService).delete()
                try? KeychainSessionKeyStore(service: sessionService).delete()
            }
            #endif
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return FixtureEnvironment(directory: directory, startLocked: args.contains("-AmbulandoFixtureLocked"),
                                  storm: args.contains("-AmbulandoFixtureStorm"), stormControl: args.contains("-AmbulandoFixtureStormControl"),
                                  offline: args.contains("-AmbulandoFixtureOffline"), live: args.contains("-AmbulandoFixtureLive"),
                                  simulateBackground: args.contains("-AmbulandoFixtureSimulateBackgroundRefresh"))
        #else
        return nil
        #endif
    }

    /// First launch: create the throwaway identity and connect through the normal descriptor/discovery path.
    func prepare(identity: IdentityService, sync: WorkspaceSync, store: LocalStore) async throws {
        if case .none = await identity.state {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { throw IdentityError.keychainUnavailable }
            try await identity.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: Data(bytes)), pin: Self.pin)
            await identity.lock()
        }
        // `-AmbulandoFixtureLocked` starts as after Lock now (no session resume); otherwise unlock with the PIN.
        // `-AmbulandoFixtureNoAutoUnlock` leaves the state to the session resume (stay-unlocked tests).
        let autoUnlock = !ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureNoAutoUnlock")
        if startLocked { await identity.lock() } else if autoUnlock, case .locked = await identity.state { try await identity.unlock(pin: Self.pin) }
        if let npub = await identity.state.npub { tower.actorNpub = npub; tower.work.actorNpub = npub; tower.labWork.actorNpub = npub }
        tower.seedWorkIfNeeded()
        tower.seedSurfacesIfNeeded()
        if try await store.reader.connections().isEmpty, case .unlocked = await identity.state {
            let connection = try await sync.connect(origin: try TowerOrigin(Self.origin))
            try await store.writer.setState("selected.connection", connection.id)
            // Production stores a workspace choice only when the switcher is used, so most phones have none
            // (`-AmbulandoFixtureNoWorkspaceChoice`), or one Tower no longer lists (`-AmbulandoFixtureStaleWorkspaceChoice`).
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-AmbulandoFixtureStaleWorkspaceChoice") {
                try await store.writer.setState("selected.workspace:\(connection.id)", FixtureTower.removedWorkspace)
            } else if !args.contains("-AmbulandoFixtureNoWorkspaceChoice") {
                try await store.writer.setState("selected.workspace:\(connection.id)", FixtureTower.studio)
            }
            await sync.discover(connection, priority: .visible, force: true)
            await sync.engine.waitUntilIdle()
        }
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacRetainedSchemaCheck"),
           let connection = try await store.reader.connections().first,
           let workspace = try await store.reader.workspaces(connectionId: connection.id).first(where: { $0.id == FixtureTower.studio }) {
            let schema = try CoreApplicationSchema.bundled()
            guard var raw = try JSONSerialization.jsonObject(with: workspace.raw) as? [String: Any],
                  var identity = raw["identity"] as? [String: Any] else { throw FreshCoreError("invalid_fixture_workspace") }
            identity["app_npub"] = schema.appNpub; raw["identity"] = identity
            let retained = try WorkspaceRecord(raw: JSONSerialization.data(withJSONObject: raw))
            let workspaces = try await store.reader.workspaces(connectionId: connection.id)
            try await store.writer.replaceWorkspaces(connectionId: connection.id, workspaces.filter { $0.id != retained.id } + [retained])
            let boundary = try WorkspaceBoundary(connection: connection, workspace: retained)
            let encodedBoundary = try JSONSerialization.jsonObject(with: JSONEncoder().encode(boundary))
            let mode = try JSONSerialization.data(withJSONObject: ["boundary": encodedBoundary,
                "serviceNpub": connection.towerNpub ?? FixtureTower.appNpub, "manifestVersion": 1,
                "manifestSha256": ProcessInfo.processInfo.arguments.contains("-AmbulandoMacUnsupportedSchema")
                    ? String(repeating: "a", count: 64) : "3c4629a17273f92b199f5657d9b081dbd5bc59ecfc405093fab2daf2bbd01113"])
            try await store.writer.setState(CoreWorkspaceMode.key(boundary), String(decoding: mode, as: UTF8.self))
            try await store.writer.saveDraft(ChatTarget(connectionId: connection.id, workspaceId: retained.id, channelId: FixtureTower.generalChannel),
                                             Draft(text: "Retained startup draft", mentions: []))
            let all = workspaces.filter { $0.id != retained.id } + [retained]
            let ids = try all.map { try WorkspaceBoundary(connection: connection, workspace: $0).id }
            let prefs = WorkspacePreferences(enabled: ids, order: ids)
            try await store.writer.setState("native.workspace-preferences.v1:" + WorkspaceBoundary.digest([connection.signerNpub]),
                                             String(decoding: JSONEncoder().encode(prefs), as: UTF8.self))
        }
    }

    /// Sync storm for the responsiveness check: 20,000 messages materialised into another channel of the visible
    /// workspace in 500-row transactions (as catch-up would), while the main-actor probe samples latency.
    func startStormIfRequested(store: LocalStore, workspaceId: String) {
        keystrokes.append(ContinuousClock.now)
        guard storm, stormStatus == nil else { return }
        stormStatus = "storm: running"
        stormStarted = ContinuousClock.now
        frames.start()
        Task { [weak self] in
            let result = await Self.runStorm(store: store, workspaceId: workspaceId, writes: !(self?.stormControl ?? false))
            guard let self else { return }
            self.frames.stop()
            self.stormStatus = result.text + " " + self.attribution(result.timeline)
        }
    }

    private let frames = FrameMonitor()
    private var keystrokes: [ContinuousClock.Instant] = []
    private var stormStarted: ContinuousClock.Instant?

    /// Frame pacing and the three worst main-actor stalls, each with the distance to the nearest keystroke, so a stall
    /// can be attributed to input handling, rendering or sync (compare with the no-write control).
    private func attribution(_ samples: [MainActorProbe.Sample]) -> String {
        let f = frames.summary()
        let origin = stormStarted ?? .now
        let keys = keystrokes.map { ($0 - origin).milliseconds }
        let worst = samples.sorted { $0.latency > $1.latency }.prefix(3).map { sample -> String in
            let nearest = keys.min { abs($0 - sample.at) < abs($1 - sample.at) }.map { $0 - sample.at } ?? .nan
            return String(format: "t%.0f:%.1fms(key%+.0fms)", sample.at, sample.latency, nearest)
        }
        let firstKeyStall = samples.filter { $0.at < (keys.dropFirst().first ?? 0) }.map(\.latency).max() ?? 0
        let afterFirst = samples.filter { $0.at >= (keys.dropFirst().first ?? 0) }.map(\.latency)
        let typing = LatencyReport(samples: afterFirst)
        return String(format: "frames=%d maxFrame=%.1fms hitches=%d hitchRatio=%.1fms/s firstKeyMax=%.1fms afterFirstKey p99=%.2fms max=%.2fms keys=%d stalls=[%@]",
                      f.frames, f.maxGap, f.hitches, f.hitchRatio, firstKeyStall, typing.percentile(99), typing.max, keystrokes.count,
                      worst.joined(separator: " "))
    }

    nonisolated private static func runStorm(store: LocalStore, workspaceId: String, writes: Bool) async -> (text: String, timeline: [MainActorProbe.Sample]) {
        await Task.detached(priority: .utility) {
            // The probe covers exactly the storm window (which overlaps typing), not launch or navigation.
            let done = StormFlag()
            async let timeline = MainActorProbe.timeline { await done.value }
            let clock = ContinuousClock(), start = clock.now
            for batch in 0..<40 {
                let rows = (0..<500).map { i -> MessageRecord in
                    let n = batch * 500 + i
                    return MessageRecord(workspaceId: workspaceId, id: UUID().uuidString.lowercased(), channelId: FixtureTower.designChannel,
                                         threadId: nil, body: "Storm message \(n) " + String(repeating: "lorem ipsum ", count: 12),
                                         senderNpub: FixtureTower.ana,
                                         createdAt: String(format: "2026-10-01T%02d:%02d:%02d.%03dZ", (n / 3600) % 24, (n / 60) % 60, n % 60, n % 1000))
                }
                if writes { _ = try? await store.writer.upsertMessages(rows) }
                try? await Task.sleep(for: .milliseconds(50))   // paced like network pages, so the storm lasts while typing
            }
            let elapsed = clock.now - start
            await done.set()
            let samples = await timeline
            let probe = LatencyReport(samples: samples.map(\.latency))
            let text = String(format: "storm: done rows=%d window=%.0fms probe n=%d p99=%.2fms max=%.2fms", writes ? 20000 : 0,
                              elapsed.milliseconds, probe.count, probe.percentile(99), probe.max)
            return (text, samples)
        }.value
    }
}

actor StormFlag {
    var value = false
    func set() { value = true }
}

/// In-process stand-in for the Tower chat routes used by this app, persisted to the fixture directory.
/// It follows the route contracts (forward cursor paging, `create_thread`, `client_request_id` replay,
/// kind 33358 content/tag checks) closely enough for UI automation; it is not Tower.
final class FixtureTower: HTTPTransport, @unchecked Sendable {
    static let studio = "f1c70000-0000-4000-8000-000000000001"
    static let lab = "f1c70000-0000-4000-8000-000000000002"
    /// A workspace this identity no longer belongs to (never listed).
    static let removedWorkspace = "f1c70000-0000-4000-8000-0000000000ff"
    static let scopeAmbulando = "f1c70000-0000-4000-8000-0000000000a1"
    static let scopeOps = "f1c70000-0000-4000-8000-0000000000a2"
    static let scopeDMs = "f1c70000-0000-4000-8000-0000000000a9"
    static let scopeResearch = "f1c70000-0000-4000-8000-0000000000a3"
    static let generalChannel = "f1c70000-0000-4000-8000-0000000000c1"
    /// The seeded "Native chat review" conversation in #general (root #39, with replies).
    static var threadReview: String { uuid(39, "f1c7bbbb") }
    static let designChannel = "f1c70000-0000-4000-8000-0000000000c2"
    static let deploysChannel = "f1c70000-0000-4000-8000-0000000000c3"
    static let notesChannel = "f1c70000-0000-4000-8000-0000000000c4"
    static let ana = Bech32.encode(hrp: "npub", data: Data(repeating: 0xA1, count: 32))
    static let rick = Bech32.encode(hrp: "npub", data: Data(repeating: 0xB2, count: 32))
    static let brick = Bech32.encode(hrp: "npub", data: Data(repeating: 0xB5, count: 32))
    /// A member without a workspace name: the app names her from her (sample) public profile.
    static let bea = Bech32.encode(hrp: "npub", data: Data(repeating: 0xC4, count: 32))
    /// Someone who posted but is no longer listed and has no profile: shown by npub and initials.
    static let former = Bech32.encode(hrp: "npub", data: Data(repeating: 0xD5, count: 32))
    static let appNpub = Bech32.encode(hrp: "npub", data: Data(repeating: 0xC3, count: 32))

    private let lock = NSLock()
    private let file: URL
    /// Tasks, documents, files, storage, inbox and reactions (shared with the core tests).
    let work: SampleWorkTower
    /// The second sample workspace has no tasks, documents or files (empty lists, not errors).
    let labWork: SampleWorkTower
    /// Context Tree, canvases, boards, agents, Toolbox and pins (shared with the core tests); the lab workspace has none.
    let surfaces: SampleSurfaceTower
    /// The sample identity's private Goals space, only with `-AmbulandoFixtureGoals` (Home and Goals checks).
    let goals: SampleGoalsTower?
    let briefing = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacBriefingCheck")
        ? SampleBriefingTower(workspace: FixtureTower.studio, scope: "b11ef000-0000-4000-8000-000000000010", author: FixtureTower.rick, app: FixtureTower.appNpub) : nil
    let labSurfaces: SampleSurfaceTower
    /// The Studio workspace's App Data v5 routes with release 2 of the manifest activated (`-AmbulandoFixtureAppData`): the personal inbox
    /// then travels as generic row CAS writes, which the check reads back here.
    /// The typed Inbox check runs the sample identity as the workspace owner (the manager) unless `-AmbulandoMacTypedInboxMember` asks for a plain member.
    static let typedInboxOwner = (ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTypedInboxCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCosTablesRowCheck")) && !ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTypedInboxMember")
    let appData: SampleAppDataTower? = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureAppData")
        ? SampleAppDataTower(workspaceId: FixtureTower.studio, appNpub: FixtureTower.appNpub) : nil
    /// Board File versions (list, read, save with a stale-base check) and their canvas projection.
    let trustNapplet = NappletTrustFixture()
    let genericNapplet = GenericNappletFixture()
    let runtimeNapplet = NappletRuntimeFixture()
    let boards: SampleBoardTower
    /// The Studio workspace's notification inbox (the Lab workspace has none: Tower answers 404, "backend not supported").
    let notifications: SampleNotificationTower
    let administration: SampleAdministrationTower
    private var posted: [[String: Any]] = []
    /// Edits and deletions of messages, by id (persisted with the posted messages).
    private var revised: [String: [String: Any]] = [:]
    private var requests: [String: [String: Any]] = [:]
    /// Tower outbox event log (`GET /events`, the SSE stand-in), persisted with the posted messages.
    private var eventLog: [[String: Any]] = []
    /// Scope and channel management (created, renamed, reordered, archived; personal order), persisted like the messages.
    /// Writes to the Operations scope and its channels are refused with 403, as for a member without Manage access.
    private var managed: [String: Any] = [:]
    private let manageFile: URL
    /// The next scope-order save meets an edit from another session (`-AmbulandoFixtureScopeOrderConflict`).
    var scopeOrderConflict = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureScopeOrderConflict")
    private var _offline = false, _rejectNext = false
    private var _actor = ""

    var offline: Bool { get { lock.withLock { _offline } } set { lock.withLock { _offline = newValue } } }
    /// Scope lists answer HTTP 500 as Tower does for an internal error (`-AmbulandoFixtureScopesFail`).
    var failScopes: Bool { get { lock.withLock { _failScopes } } set { lock.withLock { _failScopes = newValue } } }
    private var _failScopes = false
    private var missingEventResources: [String: String] = [:]
    /// Event reads answer 403 after membership was confirmed (authority withdrawn during catch-up).
    var denyEvents: Bool { get { lock.withLock { _denyEvents } } set { lock.withLock { _denyEvents = newValue } } }
    private var _denyEvents = false
    var rejectNext: Bool { get { lock.withLock { _rejectNext } } set { lock.withLock { _rejectNext = newValue } } }
    var actorNpub: String { get { lock.withLock { _actor } } set { lock.withLock { _actor = newValue } } }

    init(file: URL) {
        self.file = file
        administration = SampleAdministrationTower(workspace: Self.studio, file: file.deletingLastPathComponent().appendingPathComponent("fixture-administration.json"))
        manageFile = file.deletingLastPathComponent().appendingPathComponent("fixture-manage.json")
        if let data = try? Data(contentsOf: manageFile), let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { managed = saved }
        work = SampleWorkTower(workspaceId: Self.studio, towerOrigin: FixtureEnvironment.origin,
                               file: file.deletingLastPathComponent().appendingPathComponent("fixture-work.json"))
        labWork = SampleWorkTower(workspaceId: Self.lab, towerOrigin: FixtureEnvironment.origin, objectHost: "objects-lab.sample.invalid",
                                  file: file.deletingLastPathComponent().appendingPathComponent("fixture-work-lab.json"))
        surfaces = SampleSurfaceTower(workspaceId: Self.studio, file: file.deletingLastPathComponent().appendingPathComponent("fixture-surfaces.json"))
        labSurfaces = SampleSurfaceTower(workspaceId: Self.lab, file: file.deletingLastPathComponent().appendingPathComponent("fixture-surfaces-lab.json"))
        boards = SampleBoardTower(workspaceId: Self.studio, file: file.deletingLastPathComponent().appendingPathComponent("fixture-boards.json"))
        notifications = SampleNotificationTower(workspaceId: Self.studio, file: file.deletingLastPathComponent().appendingPathComponent("fixture-notifications.json"))
        goals = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureGoals")
            ? SampleGoalsTower(workspaceId: Self.studio, scopeId: Self.uuid(1, "f1c7a0a1"), channelId: Self.uuid(2, "f1c7a0a1"), agentNpub: Self.rick, owner: { "" })
            : nil
        // The sample Tower stamps its records in October 2026. With the personal inbox on, Deck and Home apply the five-day window against
        // Tower's clock, so the fixture reports that same moment as server time; otherwise every sample card is outside the window.
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureInbox"), let sampleServerTime = ISO8601DateFormatter().date(from: Self.sampleServerTime) {
            ServerClock.shared.observe(origin: FixtureEnvironment.origin, serverTime: sampleServerTime, roundTrip: 0, resolution: 0)
        }
        // Pins and references resolve against the sample tasks, documents and channels the other routes serve.
        let work = work
        boards.objectBytes = { id in work.completedObjectBytes(id) }
        boards.externalSaveBeforeNextPublish = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureBoardConflict")
        work.externalSaveBeforeNextDocBodySave = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDocConflict")
        for _ in 0..<max(0, UserDefaults.standard.integer(forKey: "AmbulandoFixtureFailImageDownloads")) {
            work.inject(.status(500, "internal_error"), matching: "/content")
        }
        surfaces.recordLookup = { id in
            if let t = work.task(id) { return ["title": t["title"] ?? "", "channel_id": t["channel_id"] ?? NSNull(), "scope_id": t["scope_id"] ?? NSNull()] }
            if let d = work.doc(id) { return ["title": d["title"] ?? "", "channel_id": d["channel_id"] ?? NSNull(), "scope_id": d["scope_id"] ?? NSNull()] }
            if let f = work.file(id) { return ["title": f["display_name"] ?? "", "channel_id": f["channel_id"] ?? NSNull(), "scope_id": f["scope_id"] ?? NSNull()] }
            let channels = [Self.generalChannel: Self.scopeAmbulando, Self.designChannel: Self.scopeAmbulando, Self.deploysChannel: Self.scopeOps]
            if let scope = channels[id] { return ["title": "channel", "channel_id": id, "scope_id": scope] }
            if id.hasPrefix("f1c7bbbb") { return ["title": "Conversation", "channel_id": Self.generalChannel, "scope_id": Self.scopeAmbulando] }
            return nil
        }
        if let goals {
            goals.owner = { [unowned self] in self.actorNpub }
            goals.objectBytes = { id in work.completedObjectBytes(id) }
            Self.seedGoals(goals)
        }
        if let data = try? Data(contentsOf: file), let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            posted = (saved["posted"] as? [[String: Any]]) ?? []
            eventLog = (saved["events"] as? [[String: Any]]) ?? []
            revised = (saved["revised"] as? [String: [String: Any]]) ?? [:]
            for row in posted { if let id = row["client_request_id"] as? String { requests[id] = row } }
        }
    }

    private func persist() {
        if let data = try? JSONSerialization.data(withJSONObject: ["posted": posted, "revised": revised, "events": eventLog]) { try? data.write(to: file, options: .atomic) }
    }

    static func uuid(_ n: Int, _ prefix: String) -> String { String(format: "\(prefix)-0000-4000-8000-%012d", n) }

    /// Five generic goals: three ranked (in focus), two unranked, with dated checkpoints for the briefing.
    static func seedGoals(_ tower: SampleGoalsTower) {
        func goal(_ name: String, _ description: String, start: String? = nil, target: String? = nil, rank: String? = nil,
                  _ checkpoints: [(String, String?, Bool)] = []) -> Goal {
            var g = Goal(name: name, description: description, startDate: start, targetDate: target,
                         checkpoints: checkpoints.enumerated().map { GoalCheckpoint(id: "cp-\($0.offset + 1)", title: $0.element.0, date: $0.element.1, reached: $0.element.2) })
            if let rank { g.extra = .object([(GoalFocus.field, .string(rank))]) }
            return g
        }
        tower.seed(goal("Ship Ambulando", "Make Ambulando the place I use every day to talk with my agents and move work forward.",
                        start: "2026-11-26", target: "2026-12-18", rank: "V",
                        [("Agree on the first version", "2026-11-26", true), ("Use it daily on Android", "2026-12-05", false), ("Ready for the first users", "2026-12-18", false)]),
                   id: uuid(11, "f1c7a0a1"))
        tower.seed(goal("Run a half marathon", "Build up steadily and finish feeling strong.", start: "2026-11-01", target: "2027-04-12", rank: "l",
                        [("Run 10 km", "2026-11-20", false), ("Run 15 km", "2027-01-31", false), ("Race day", "2027-04-12", false)]),
                   id: uuid(12, "f1c7a0a1"))
        tower.seed(goal("Learn to sail", "Complete a beginner course and a first day trip.", start: "2027-03-01", target: "2027-06-30", rank: "t",
                        [("Book the course", "2027-03-05", true), ("Pass the theory test", nil, false), ("Sail a day trip", nil, false)]),
                   id: uuid(13, "f1c7a0a1"))
        tower.seed(goal("Read twelve books", "One book a month, mostly fiction.", target: "2027-11-30"), id: uuid(14, "f1c7a0a1"))
        tower.seed(goal("Tidy the garden", "Clear the beds and plant for spring."), id: uuid(15, "f1c7a0a1"))
        // A deleted goal: never listed, and a mention of it must not open as a goal.
        tower.seed(goal("Old plan", "Replaced by newer goals."), id: uuid(16, "f1c7a0a1"))
        tower.softDelete(uuid(16, "f1c7a0a1"))
    }
    /// Seeded history spans three days (general #1–13, #14–26, the rest), so chat shows its date separators.
    private static func time(_ n: Int) -> String {
        let day = n <= 13 ? 21 : n <= 26 ? 22 : 23
        return String(format: "2026-10-%02dT%02d:%02d:00.000Z", day, 8 + n / 60, n % 60)
    }

    /// Seeded history: general has 40 conversations (one with replies), design/deploys/notes a few each.
    private var seeded: [[String: Any]] {
        var rows: [[String: Any]] = []
        func add(_ n: Int, _ workspace: String, _ channel: String, _ body: String, sender: String, label: String?, thread: String? = nil) {
            let id = Self.uuid(n, "f1c7aaaa")
            let threadId = thread ?? Self.uuid(n, "f1c7bbbb")
            let source = thread == nil ? id : Self.uuid(Int(thread!.suffix(12))!, "f1c7aaaa")
            rows.append(["id": id, "workspace_id": workspace, "channel_id": channel, "thread_id": threadId, "thread_source_message_id": source,
                         "body": body, "client_request_id": NSNull(), "record_state": "active", "row_version": 1, "sender_npub": sender,
                         "created_by_actor_label": label.map { $0 as Any } ?? NSNull(), "created_at": Self.time(n), "updated_at": Self.time(n)])
        }
        let topics = ["Walkthrough notes for the passage screens", "Theme tokens are synced with the web app", "Who owns the deploy checklist?",
                      "Draft agenda for Thursday", "Sync storm results look good", "Native chat review", "Docs index needs a refresh",
                      "Files upload uses storage prepare", "Inbox counts mentions and tasks", "Release notes for build 2"]
        for n in 1...40 {
            let ana = n % 3 != 0
            var body = "\(topics[(n - 1) % topics.count]) (#\(n))"
            if n == 38 { body = "@[Rick](mention:agent:\(Self.rick)) can you check the outbox retry states?" }
            if n == 40, ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureChannelLink") {
                body = "Open @[design](mention:channel:\(Self.designChannel)) for channel options."
            }
            add(n, Self.studio, Self.generalChannel, body, sender: ana ? Self.ana : Self.rick, label: ana ? "Ana" : "Rick")
        }
        let thread = Self.uuid(39, "f1c7bbbb")
        for (i, text) in ["Looks right on my phone", "Retry kept the same request id", "Ship it"].enumerated() {
            add(100 + i, Self.studio, Self.generalChannel, text, sender: i % 2 == 0 ? Self.rick : Self.ana, label: i % 2 == 0 ? "Rick" : "Ana", thread: thread)
        }
        add(198, Self.studio, Self.designChannel, "Shared the colour swatches for the new surfaces", sender: Self.bea, label: nil)
        add(199, Self.studio, Self.designChannel, "Dark mode keeps the same purple highlight", sender: Self.bea, label: nil)
        add(200, Self.studio, Self.designChannel, "Passage mark stays on its white backing", sender: Self.ana, label: "Ana")
        add(202, Self.studio, Self.designChannel, Self.richMessage, sender: Self.rick, label: "Rick")
        add(201, Self.studio, Self.deploysChannel, "Staging is green", sender: Self.rick, label: "Rick")
        add(205, Self.studio, Self.deploysChannel, "Handing the deploy rota over", sender: Self.former, label: nil)
        // A long conversation (60 replies of mixed length, some rich) for opening, reading back and reopening a thread.
        add(210, Self.studio, Self.deploysChannel, "Deploy rota handover, the long version", sender: Self.rick, label: "Rick")
        for n in 211...270 {
            let i = n - 210
            let body = i % 9 == 0 ? Self.richMessage
                : i % 4 == 0 ? "Rota note \(i): " + String(repeating: "the checklist moves with the rota and the pager. ", count: 2 + i % 5)
                : "Rota reply \(i)"
            add(n, Self.studio, Self.deploysChannel, body, sender: i % 2 == 0 ? Self.rick : Self.ana, label: i % 2 == 0 ? "Rick" : "Ana",
                thread: Self.uuid(210, "f1c7bbbb"))
        }
        add(300, Self.lab, Self.notesChannel, "Lab workspace notes live here", sender: Self.ana, label: "Ana")
        return rows
    }

    private func allMessages() -> [[String: Any]] {
        (seeded + posted).map { revised[$0["id"] as? String ?? ""] ?? $0 }.sorted { (($0["created_at"] as! String), ($0["id"] as! String)) < (($1["created_at"] as! String), ($1["id"] as! String)) }
    }

    /// The routes that carry a file's BYTES: the Files preview/download reads `GET …/files/:id/object` (base64 object); attachments and thumbnails read `GET /api/v4/storage/:id/content`.
    /// (An earlier version of the preview checks matched only `/content`, which the preview never calls, so its failure and delay were never applied.)
    static func isFileBytes(_ path: String) -> Bool { path.hasSuffix("/content") || (path.contains("/files/") && path.hasSuffix("/object")) }
    /// While true every file-bytes download fails like a dead network (request-count independent).
    nonisolated(unsafe) static var contentFails = false
    /// Milliseconds a file-bytes download waits (a deterministic slow load for the preview checks); 0 = none.
    nonisolated(unsafe) static var contentDelayMs = 0
    private nonisolated(unsafe) static var bytesLog: [String] = []
    private static let bytesLock = NSLock()
    /// Every file-bytes request and what the fixture did to it, oldest first (for failure diagnostics).
    static var fileBytesLog: [String] { bytesLock.withLock { bytesLog } }
    private static func note(_ path: String, _ outcome: String) { bytesLock.withLock { bytesLog.append("\(outcome) …\(path.suffix(46))"); if bytesLog.count > 40 { bytesLog.removeFirst() } } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        #if os(macOS) && DEBUG
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSidebarCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSelfDeckCheck") { MacSelfDeckFixture.reads.record(request) }
        #endif
        if let path = request.url?.path, Self.isFileBytes(path) {
            if Self.contentFails { Self.note(path, "FAILED"); throw URLError(.networkConnectionLost) }
            if Self.contentDelayMs > 0 { Self.note(path, "DELAYED \(Self.contentDelayMs)ms"); try await Task.sleep(for: .milliseconds(Self.contentDelayMs)) } else { Self.note(path, "served") }
        }
        #if os(macOS) && DEBUG
        if MacHTMLFixture.enabled, request.url?.path.hasSuffix("/storage/prepare") == true {
            try await Task.sleep(for: .seconds(1))
        }
        if MacRoutineFixture.enabled, let response = try MacRoutineFixture.response(request, viewer: actorNpub) { return response }
        if let response = try await MacInstanceFixture.response(request) { return response }
        if let response = try await MacFreshCoreFixture.response(request) { return response }
        if let status = MacGoalMentionFixture.fileStatus.load(),
           request.url?.path.hasSuffix("/channels/\(FixtureTower.generalChannel)/files") == true {
            return (try JSONSerialization.data(withJSONObject: ["code": "unavailable"]), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if MacGoalMentionFixture.slowFiles.load() == true, request.url?.path.hasSuffix("/files") == true {
            try await Task.sleep(for: .seconds(3))
        }
        if MacTransportFixture.slowTransport.load() == true { try await Task.sleep(for: .milliseconds(1500)) }
        #endif
        let delayedSecondDescriptor = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMultiWorkspaceCheck")
            && request.url?.host == "fixture-second.ambulando.invalid" && request.url?.path == "/.well-known/nstack.json"
        try await Task.sleep(for: .milliseconds(delayedSecondDescriptor ? 300 : 40))
        let original = try route(request)
        let (status, body) = try briefing?.response(request, owner: actorNpub, fallback: original) ?? original
        var result = body
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMultiWorkspaceCheck"),
           request.url?.host == "fixture-second.ambulando.invalid" {
            func rewrite(_ value: Any) -> Any {
                if var object = value as? [String:Any] {
                    for (key,child) in object { object[key] = rewrite(child) }
                    if object["tower_base_url"] != nil { object["tower_base_url"] = "https://fixture-second.ambulando.invalid" }
                    if object["tower_service_npub"] != nil { object["tower_service_npub"] = Self.rick }
                    if object["tower_npub"] != nil { object["tower_npub"] = Self.rick }
                    if object["endpoint"] as? String == FixtureEnvironment.origin { object["endpoint"] = "https://fixture-second.ambulando.invalid" }
                    return object
                }
                if let array = value as? [Any] { return array.map(rewrite) }
                return value
            }
            result = rewrite(body)
        }
        let data = try (result as? Data) ?? JSONSerialization.data(withJSONObject: result)
        let mime: String? = (NappletRuntimeFixture.enabled && request.url!.path.hasSuffix("/bundle") ? "application/octet-stream" : nil) ?? genericNapplet.mime(request.url!.path) ?? (NappletTrustFixture.enabled && result is Data && request.url!.path.hasSuffix("/object")
            ? (request.url!.path.contains(NappletTrustFixture.codeId) ? "text/html" : "application/json") : nil)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: mime.map { ["Content-Type": $0] })!)
    }

    private func route(_ request: URLRequest) throws -> (Int, Any) {
        let path = request.url!.path
        #if os(macOS) && DEBUG
        if PrivateSiteFixture.enabled && (PrivateSiteFixture.links || PrivateSiteFixture.localInstall),
           request.value(forHTTPHeaderField: "Authorization") != nil {
            let base = "/api/v4/flightdeck-pg/workspaces/\(FixtureTower.studio)"
            if path == base + "/encryption/state" { return (200, ["workspace_id": FixtureTower.studio, "mode": "standard"]) }
            if path == base + "/sync-encryption" { return (200, ["identity": ["workspace_id": FixtureTower.studio, "app_npub": FixtureTower.appNpub], "enabled": false, "protocol": NSNull(), "epoch": NSNull()]) }
        }
        #endif
        if path.hasSuffix("/sync-encryption") { return (200, ["enabled": false]) }
        if path.hasPrefix("/api/v5/") { return appData?.handle(request) ?? (404, ["code": "unavailable"]) }
        if path.hasSuffix("/events"), lock.withLock({ _denyEvents }) { return (403, ["code": "forbidden"]) }
        if let code = lock.withLock({ missingEventResources[request.url!.lastPathComponent] }) {
            return (400, ["code": code])
        }
        if path == "/.well-known/nstack.json" {
            return (200, ["schema": "org.wingman.nstack.services", "schema_version": 1, "stack": ["tower_npub": Self.appNpub],
                          "services": [["id": "tower", "kind": "tower", "endpoint": FixtureEnvironment.origin, "protocols": ["https", "nip-98"],
                                        "availability": ["status": "available (local fixture)"]]]])
        }
        if request.url?.host == work.objectHost || request.url?.host == labWork.objectHost {
            // Presigned object-store upload: never signed (SampleWorkTower records any credential that arrives).
            if offline { throw URLError(.notConnectedToInternet) }
            return try work.handle(request) ?? labWork.handle(request) ?? (404, ["code": "not_found"])
        }
        guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true else { return (401, ["code": "unauthorized"]) }
        if offline { throw URLError(.notConnectedToInternet) }
        if let goals, let handled = try goals.handle(request) { return handled }
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureAdmin") {
            administration.seedMembers([member(actorNpub, "You (sample identity)", "human"), member(Self.ana, "Ana", "human"), member(Self.rick, "Rick", "agent")])
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureGroups") {
                let ana = member(Self.ana, "Ana Lima · Product & Operations", "human")
                let rick = member(Self.rick, "Rick · Workspace Research Agent", "agent")
                administration.seedGroups([
                    ["group_id": "10000000-0000-4000-8000-000000000001", "name": "Product & customer operations", "kind": "custom", "members": [ana], "child_group_ids": ["10000000-0000-4000-8000-000000000002"]],
                    ["group_id": "10000000-0000-4000-8000-000000000002", "name": "Research & delivery agents", "kind": "custom", "members": [rick]],
                    ["group_id": "10000000-0000-4000-8000-000000000003", "name": "Workspace", "kind": "system", "members": [ana, rick]],
                    ["group_id": "10000000-0000-4000-8000-000000000004", "name": "Launch planning · Australia & Europe", "kind": "custom", "members": []]
                ])
            }
            if let handled = try administration.handle(request) { return handled }
        }
        #if DEBUG && !GRANDPARENT_CHAT
        if let handled = try NSiteInstallFixture.handle(request) { return handled }
        #endif
        if let handled = try runtimeNapplet.handle(request,actor:actorNpub) { return handled }
        if let handled = try genericNapplet.handle(request,actor:actorNpub) { return handled }
        if NappletTrustFixture.enabled, let handled = try trustNapplet.handle(request, actor: actorNpub) { return handled }
        #if os(macOS) && DEBUG
        if let handled = try PrivateSiteFixture.handle(request) { return handled }
        if let handled = MacWorkspaceLinksFixture.handle(request) { return handled }
        if let handled = try MacHTMLFixture.handle(request) { return handled }
        if let handled = MacThreadArtefactFixture.handle(request) { return handled }
        #endif
        // The sample File list and HTML projection share one immutable revision.
        if request.httpMethod == "GET", path.hasSuffix("/html"),
           ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureArtefacts"),
           let file = work.files().first(where: { row in
               guard let id = row["id"] as? String else { return false }
               return path == "/api/v4/flightdeck-pg/workspaces/\(Self.studio)/files/\(id)/html"
           }), let id = file["id"] as? String, let object = file["storage_object_id"] as? String,
           let record = try? FileRecord(raw: JSONSerialization.data(withJSONObject: file)),
           ArtefactType.file(record) == .html, let bytes = work.completedObjectBytes(object),
           let html = String(data: bytes, encoding: .utf8) {
            let version = Self.uuid(1, "f1c7feed")
            let content: [String: Any] = ["html": html, "version_id": version, "version_number": 1,
                                          "current_version_id": version, "current_version_number": 1]
            return (200, ["workspace_id": Self.studio, "source": ["id": id, "type": "html"], "content": content])
        }
        // Surface routes first: their ownership is exact (board versions live under `/files/:f/versions/:v/object`).
        if let handled = try notifications.handle(request) {
            if request.httpMethod == "PATCH" || request.httpMethod == "POST" { lock.withLock { emitLocked(workspace: Self.studio, channel: nil, type: "notification_item", id: nil, rowVersion: nil, operation: "state"); persist() } }
            return handled
        }
        if let handled = try boards.handle(request) ?? surfaces.handle(request) ?? labSurfaces.handle(request) ?? work.handle(request) ?? labWork.handle(request) {
            if request.httpMethod == "GET", path.hasSuffix("/resource-view-states"),
               var result = handled.1 as? [String: Any], let states = result["states"] as? [[String: Any]] {
                result["states"] = states.map { state in
                    var row = state
                    row["channel_mentions_only"] = notifications.mentionsOnly(row["channel_id"] as? String ?? "")
                    return row
                }
                return (handled.0, result)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoCommentAvatarCheck"),
               request.httpMethod == "POST", path.hasSuffix("/comments"),
               var body = handled.1 as? [String: Any], var comment = body["comment"] as? [String: Any] {
                comment.removeValue(forKey: "sender_npub")
                comment.removeValue(forKey: "created_by_actor_npub")
                comment["created_by_actor_id"] = "f1c70000-0000-4000-8000-0000000000e1"
                body["comment"] = comment
                return (handled.0, body)
            }
            return boards.project(handled, for: request)
        }
        let base = "/api/v4/flightdeck-pg/workspaces"
        if path == base {
            return (200, ["workspaces": [workspace(Self.studio, "Studio (sample)"), workspace(Self.lab, "Lab (sample)")], "next_cursor": NSNull()])
        }
        let parts = path.replacingOccurrences(of: base + "/", with: "").split(separator: "/").map(String.init)
        guard let w = parts.first, [Self.studio, Self.lab].contains(w) else { return (404, ["code": "not_found"]) }
        let rest = Array(parts.dropFirst())
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { query.first { $0.name == name }?.value }
        switch (request.httpMethod ?? "GET", rest.count, rest.first) {
        case ("GET", 1, "scopes") where failScopes:
            return (500, ["error": "Internal error", "code": "internal_error", "status": 500])
        case ("GET", 1, "scopes"):
            return lock.withLock { (200, ["scopes": scopeRows(w), "next_cursor": NSNull()]) }
        case ("GET", 3, "scopes") where rest[2] == "channels":
            return lock.withLock { (200, ["channels": channelRows(w, scope: rest[1]), "next_cursor": NSNull()]) }
        case ("GET", 1, "me"):
            let reader = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureReader")
            return (200, ["actor": ["actor_id": "f1c70000-0000-4000-8000-0000000000e1", "npub": actorNpub], "membership": ["role": "member"],
                          "permissions": reader ? ["channel.read", "workspace.read"] : ["channel.create", "channel.manage", "channel.read", "channel.write", "scope.create", "workspace.read"]])
        case ("POST", 3, "channels") where ["move-preview", "move"].contains(rest[2]):
            return try fixtureChannelMove(request, workspace: w, rest: rest)
        case ("POST", 3, "scopes") where rest[2] == "channels", ("POST", 1, "scopes"), ("PATCH", 2, "scopes"), ("DELETE", 2, "scopes"),
             ("PATCH", 2, "channels"), ("DELETE", 2, "channels"), ("POST", 3, "channels") where rest.last == "reorder" || rest.count == 2,
             ("PUT", 2, "me"):
            return try manage(request, workspace: w, rest: rest)
        case ("GET", 1, "members"):
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDMDirectoryFail") { return (503, ["code": "unavailable"]) }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDMDirectoryEmpty") { return (200, ["members": [], "next_cursor": NSNull()]) }
            let me = actorNpub
            return (200, ["members": [member(me, "You (sample identity)", "human"), member(Self.ana, "Ana", "human"), member(Self.rick, "Rick", "agent"),
                                      member(Self.bea, nil, "human")],
                          "next_cursor": NSNull()])
        case ("GET", 2, "me"):
            return lock.withLock { (200, ["scope_order": scopeOrder(w)]) }
        case ("GET", 3, "channels") where rest[2] == "messages":
            return lock.withLock {
                let all = allMessages().filter { $0["workspace_id"] as? String == w && $0["channel_id"] as? String == rest[1]
                    && (q("thread_id") == nil || $0["thread_id"] as? String == q("thread_id")) }
                let start = q("cursor").flatMap { Int(String(decoding: Data(base64Encoded: $0) ?? Data(), as: UTF8.self)) } ?? 0
                let limit = min(200, Int(q("limit") ?? "50") ?? 50)
                let page = Array(all.dropFirst(start).prefix(limit))
                let next: Any = start + page.count < all.count ? Data(String(start + page.count).utf8).base64EncodedString() : NSNull()
                return (200, ["messages": page, "next_cursor": next])
            }
        case ("GET", 3, "channels") where rest[2] == "threads":
            return lock.withLock {
                let roots = allMessages().filter { $0["channel_id"] as? String == rest[1] && $0["id"] as? String == $0["thread_source_message_id"] as? String }
                return (200, ["threads": roots.map { thread(for: $0) }, "next_cursor": NSNull()])
            }
        case ("GET", 2, "threads"):
            return lock.withLock {
                guard let root = allMessages().first(where: { $0["thread_id"] as? String == rest[1] && $0["id"] as? String == $0["thread_source_message_id"] as? String })
                else { return (404, ["code": "thread_not_found"]) }
                return (200, ["thread": thread(for: root)])
            }
        case ("PATCH", 2, "threads"):
            return renameThread(rest[1], request)
        case ("POST", 3, "channels") where rest[2] == "messages":
            return try post(request, workspace: w, channel: rest[1])
        case ("GET", 1, "events"):
            guard let after = Self.eventRow(q("cursor")) else { return (400, ["code": "validation_error"]) }
            let page = events(workspace: w, after: after, limit: min(200, Int(q("limit") ?? "50") ?? 50))
            let next: Any = (page.last?["cursor"] as? String) ?? q("cursor") ?? NSNull()
            return (200, ["events": page, "next_cursor": next])
        case ("GET", 1, "sync"):
            return (200, ["mode": "snapshot", "through_cursor": Self.eventCursor(eventHead), "channel_bundles": []])
        case ("GET", 2, "messages"):
            return lock.withLock { allMessages().first { $0["id"] as? String == rest[1] }.map { (200, ["message": $0]) } ?? (404, ["code": "message_not_found"]) }
        case ("PATCH", 2, "messages"), ("DELETE", 2, "messages"):
            return try revise(request, id: rest[1], query: query)
        default:
            return (404, ["code": "not_found"])
        }
    }

    // MARK: Scope and channel management (caller holds `lock` for the *Rows helpers)

    private func manageList(_ key: String) -> [[String: Any]] { managed[key] as? [[String: Any]] ?? [] }
    private func manageMap(_ key: String) -> [String: [String: Any]] { managed[key] as? [String: [String: Any]] ?? [:] }
    private var archived: Set<String> { Set(managed["archived"] as? [String] ?? []) }
    private func persistManaged() { if let data = try? JSONSerialization.data(withJSONObject: managed) { try? data.write(to: manageFile, options: .atomic) } }

    private func scopeRows(_ w: String) -> [[String: Any]] {
        var base = w == Self.studio ? [scope(Self.scopeAmbulando, w, "Ambulando"), scope(Self.scopeOps, w, "Operations")]
                                    : [scope(Self.scopeResearch, w, "Research")]
        if w == Self.studio, ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureLongSidebar") {
            base += (1...24).map { scope(Self.uuid($0, "f1c7b001"), w, "Project \($0)") }
        }
        if w == Self.studio, let goals { base.append(goals.scopeRow) }
        // Direct messages live in their own scope (kind dm) on a Tower that provisions one; opt-in so other checks keep their layout.
        if w == Self.studio, ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDMs") || NappletTrustFixture.enabled {
            var dm = scope(Self.scopeDMs, w, "DMs"); dm["kind"] = "dm"; base.append(dm)
        }
        let edits = manageMap("scopeEdits")
        return (base + manageList("scopes").filter { $0["workspace_id"] as? String == w })
            .filter { !archived.contains($0["id"] as? String ?? "") }
            .map { row in
                var row = row
                let id = row["id"] as? String ?? ""
                for (k, v) in edits[id] ?? [:] { row[k] = v }
                row["can_manage"] = id != Self.scopeOps || ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureChannelMove")
                return row
            }
    }

    private func channelRows(_ w: String, scope s: String) -> [[String: Any]] {
        let base: [[String: Any]] = w == Self.studio
            ? [channel(Self.generalChannel, w, Self.scopeAmbulando, "general", 1),
               channel(Self.designChannel, w, Self.scopeAmbulando, "design", 2),
               channel(Self.deploysChannel, w, Self.scopeOps, "deploys", 1)]
            : [channel(Self.notesChannel, w, Self.scopeResearch, "notes", 1)]
        let edits = manageMap("channelEdits"), gone = archived
        let created: [[String: Any]] = manageList("channels").filter { $0["workspace_id"] as? String == w }
        var rows: [[String: Any]] = []
        for original in base + created {
            let id = original["id"] as? String ?? ""
            guard !gone.contains(id) else { continue }
            var row = original
            for (k, v) in edits[id] ?? [:] { row[k] = v }
            if row["scope_id"] as? String == s { rows.append(row) }
        }
        func key(_ row: [String: Any]) -> (Double, String) { ((row["position"] as? Double) ?? 0, (row["id"] as? String) ?? "") }
        return rows.sorted { key($0) < key($1) }
    }

    private func scopeOrder(_ w: String) -> [String: Any] {
        if let saved = (managed["scopeOrder"] as? [String: Any])?[w] as? [String: Any] { return saved }
        return ["scope_ids": w == Self.studio ? [Self.scopeOps, Self.scopeAmbulando] : [], "row_version": 1]
    }

    private func channelScope(_ w: String, _ id: String) -> String? {
        for scope in scopeRows(w) { if let s = scope["id"] as? String, channelRows(w, scope: s).contains(where: { $0["id"] as? String == id }) { return s } }
        return nil
    }

    private func editChannel(_ id: String, _ values: [String: Any]) {
        var edits = manageMap("channelEdits")
        var row = edits[id] ?? [:]
        for (k, v) in values { row[k] = v }
        row["updated_at"] = ISO8601DateFormatter.fixture.string(from: Date())
        edits[id] = row
        managed["channelEdits"] = edits
    }

    /// Explicit sample-only move contract for native interaction coverage; never reaches a live Tower.
    private func fixtureChannelMove(_ request: URLRequest, workspace w: String, rest: [String]) throws -> (Int, Any) {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        return lock.withLock {
            guard ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureChannelMove") else { return (403, ["code": "forbidden"]) }
            let c = rest[1], destination = body["destination_scope_id"] as? String ?? ""
            guard let source = channelScope(w, c), scopeRows(w).contains(where: { $0["id"] as? String == destination }) else { return (404, ["code": "not_found"]) }
            if rest[2] == "move-preview" {
                return (200, ["preview": ["channel_id": c, "source_scope_id": source, "destination_scope_id": destination,
                    "confirmation_token": "sample-move-token", "access_changes": ["gained": [], "lost": [],
                        "retained": [["label": "Sample member", "permissions": ["channel.read"]]], "direct_grants_preserved": true,
                        "direct_grant_count": 1, "source_scope_access": [], "destination_scope_access": []],
                    "warnings": ["Scope grants do not confer channel content access."]]])
            }
            guard body["confirmation_token"] as? String == "sample-move-token", UUID(uuidString: body["mutation_id"] as? String ?? "") != nil else { return (409, ["code": "stale_preview"]) }
            editChannel(c, ["scope_id": destination, "row_version": 2])
            persistManaged()
            return (200, ["channel": channelRows(w, scope: destination).first { $0["id"] as? String == c }!])
        }
    }

    private func manage(_ request: URLRequest, workspace w: String, rest: [String]) throws -> (Int, Any) {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let method = request.httpMethod ?? "GET"
        let forbidden: (Int, Any) = (403, ["code": "forbidden", "error": "Permission denied"])
        return lock.withLock {
            defer { persistManaged() }
            let now = ISO8601DateFormatter.fixture.string(from: Date())
            switch (method, rest.count, rest.first) {
            case ("POST", 3, "scopes"):
                let s = rest[1]
                if body["kind"] as? String == "dm", ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDMCreateFail") { return forbidden }
                guard scopeRows(w).contains(where: { $0["id"] as? String == s }) else { return (404, ["code": "scope_not_found"]) }
                if s == Self.scopeOps { return forbidden }
                let name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return (400, ["code": "validation_error", "details": ["fields": [["message": "name must be a non-empty string"]]]]) }
                if channelRows(w, scope: s).contains(where: { $0["name"] as? String == name }) { return (409, ["code": "duplicate_channel"]) }
                var row = channel(UUID().uuidString.lowercased(), w, s, name, Double(channelRows(w, scope: s).count + 1))
                row["kind"] = body["kind"] ?? "channel"; row["metadata"] = body["metadata"] ?? [:]
                row["description"] = body["description"] ?? NSNull(); row["participant_npubs"] = body["participant_npubs"] ?? NSNull()
                row["updated_at"] = now
                managed["channels"] = manageList("channels") + [row]
                return (201, ["channel": row])
            case ("POST", 1, "scopes"):
                let name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if scopeRows(w).contains(where: { $0["name"] as? String == name }) { return (409, ["code": "duplicate_scope"]) }
                var row = scope(UUID().uuidString.lowercased(), w, name)
                row["description"] = body["description"] ?? NSNull(); row["updated_at"] = now
                managed["scopes"] = manageList("scopes") + [row]
                return (201, ["scope": row])
            case ("PATCH", 2, "scopes"), ("DELETE", 2, "scopes"):
                let s = rest[1]
                guard var row = scopeRows(w).first(where: { $0["id"] as? String == s }) else { return (404, ["code": "scope_not_found"]) }
                if s == Self.scopeOps { return forbidden }
                if method == "DELETE" { managed["archived"] = Array(archived.union([s])); return (200, ["scope": row]) }
                var edits = manageMap("scopeEdits")
                edits[s] = ["name": body["name"] ?? row["name"]!, "description": body["description"] ?? NSNull(), "updated_at": now]
                managed["scopeEdits"] = edits
                for (k, v) in edits[s]! { row[k] = v }
                return (200, ["scope": row])
            case ("PATCH", 2, "channels"), ("DELETE", 2, "channels"), ("POST", 3, "channels"):
                let c = rest[1]
                guard let s = channelScope(w, c), let row = channelRows(w, scope: s).first(where: { $0["id"] as? String == c }) else {
                    return (404, ["code": "channel_not_found"])
                }
                if s == Self.scopeOps { return forbidden }
                if method == "DELETE" { managed["archived"] = Array(archived.union([c])); return (200, ["channel": row]) }
                if method == "POST" {
                    var siblings = channelRows(w, scope: s)
                    let moved = siblings.remove(at: siblings.firstIndex { $0["id"] as? String == c }!)
                    siblings.insert(moved, at: min(max(0, ((body["position"] as? Int) ?? 1) - 1), siblings.count))
                    for (i, sibling) in siblings.enumerated() { editChannel(sibling["id"] as! String, ["position": Double(i + 1)]) }
                    return (200, ["channel": channelRows(w, scope: s).first { $0["id"] as? String == c }!, "changed": true])
                }
                var values: [String: Any] = [:]
                if let name = body["name"] as? String {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if channelRows(w, scope: s).contains(where: { $0["name"] as? String == trimmed && $0["id"] as? String != c }) { return (409, ["code": "duplicate_channel"]) }
                    values["name"] = trimmed
                }
                if let metadata = body["metadata"] as? [String: Any] {
                    values["metadata"] = ((row["metadata"] as? [String: Any]) ?? [:]).merging(metadata) { $1 }
                }
                editChannel(c, values)
                return (200, ["channel": channelRows(w, scope: s).first { $0["id"] as? String == c }!])
            case ("PUT", 2, "me"):
                var order = scopeOrder(w)
                var version = order["row_version"] as? Int ?? 1
                if scopeOrderConflict {
                    scopeOrderConflict = false
                    version += 1
                    order = ["scope_ids": [Self.scopeAmbulando, Self.scopeOps], "row_version": version]
                    var all = managed["scopeOrder"] as? [String: Any] ?? [:]; all[w] = order; managed["scopeOrder"] = all
                }
                guard body["expected_row_version"] as? Int == version else { return (409, ["code": "scope_order_conflict"]) }
                order = ["scope_ids": body["scope_ids"] as? [String] ?? [], "row_version": version + 1]
                var all = managed["scopeOrder"] as? [String: Any] ?? [:]; all[w] = order; managed["scopeOrder"] = all
                return (200, ["scope_order": order])
            default:
                return (404, ["code": "not_found"])
            }
        }
    }

    private func post(_ request: URLRequest, workspace w: String, channel c: String) throws -> (Int, Any) {
        let object = (try JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let body = (object["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let event = ((object["message_signature"] as? [String: Any])?["nostr_event"] as? [String: Any]) ?? [:]
        let attachmentCount = (((object["metadata"] as? [String: Any])?["attachments"]) as? [Any])?.count ?? 0
        guard !body.isEmpty || attachmentCount > 0 else { return (400, ["code": "validation_error", "details": ["fields": [["message": "body must be non-empty"]]]]) }
        guard event["kind"] as? Int == 33358, event["content"] as? String == body else {
            return (400, ["code": "validation_error", "details": ["fields": [["message": "message_signature does not match body"]]]])
        }
        return lock.withLock {
            if _rejectNext {
                _rejectNext = false
                return (400, ["code": "validation_error", "details": ["fields": [["message": "sample rejection requested in Settings"]]]])
            }
            let requestId = object["client_request_id"] as? String
            if let requestId, let prior = requests[requestId] { return (200, ["message": prior, "replayed": true, "created": false]) }
            let id = UUID().uuidString.lowercased()
            let threadId = (object["thread_id"] as? String) ?? UUID().uuidString.lowercased()
            let source: Any = object["thread_id"] == nil ? id
                : (allMessages().first { $0["thread_id"] as? String == threadId && $0["id"] as? String == $0["thread_source_message_id"] as? String }?["id"] ?? NSNull())
            let now = ISO8601DateFormatter.fixture.string(from: Date())
            let attachments = ((object["metadata"] as? [String: Any])?["attachments"] as? [[String: Any]]) ?? []
            let row: [String: Any] = ["id": id, "workspace_id": w, "channel_id": c, "thread_id": threadId, "thread_source_message_id": source,
                                      "body": body, "client_request_id": requestId ?? NSNull(), "record_state": "active", "row_version": 1,
                                      "sender_npub": _actor, "created_by_actor_label": "You (sample identity)", "created_at": now, "updated_at": now,
                                      "attachments": attachments, "mentions": object["mentions"] ?? [],
                                      "metadata": object["metadata"] as? [String: Any] ?? [:]]
            posted.append(row)
            if let requestId { requests[requestId] = row }
            emitLocked(workspace: w, channel: c, type: "message", id: id, rowVersion: 1)
            persist()
            var reply = row
            reply["thread_source_message_id"] = nil   // like Tower's create reply
            return (201, ["message": reply, "created": true, "replayed": false])
        }
    }

    static func eventCursor(_ row: Int) -> String { Data("fixture-event:\(row)".utf8).base64EncodedString() }
    static func eventRow(_ cursor: String?) -> Int? {
        guard let cursor else { return 0 }
        guard let text = Data(base64Encoded: cursor).map({ String(decoding: $0, as: UTF8.self) }), text.hasPrefix("fixture-event:") else { return nil }
        return Int(text.dropFirst("fixture-event:".count))
    }

    /// Appends an event; the caller holds `lock`.
    private func emitLocked(workspace: String, channel: String?, type: String, id: String?, rowVersion: Int?, operation: String = "created",
                            payload: [String: Any] = [:]) {
        let row = eventLog.count + 1
        eventLog.append(["id": UUID().uuidString.lowercased(), "cursor": Self.eventCursor(row), "row_version": row, "workspace_id": workspace,
                         "scope_id": NSNull(), "channel_id": channel ?? NSNull(), "entity_type": type, "entity_id": id ?? NSNull(),
                         "operation": operation, "entity_row_version": rowVersion ?? NSNull(), "payload": payload, "event_type": "flightdeck_pg.\(type).\(operation)"])
    }

    /// A file hint as Tower emits it: the entity is the FILE whatever changed (a comment arrives as `entity_type=file`, operation `updated`).
    func touchFile(_ id: String, channel: String) {
        lock.withLock {
            emitLocked(workspace: Self.studio, channel: channel, type: "file", id: id, rowVersion: nil, operation: "updated")
            persist()
        }
    }

    /// A file edit as Tower emits it: the row version moves, then the file hint follows.
    func editFile(_ id: String, channel: String) {
        work.editFile(id)
        touchFile(id, channel: channel)
    }

    /// An agent's lifecycle write as Tower emits it (`flightdeck_pg.agent_activity.snapshot` with the serialized row).
    func emitAgentActivity(channel: String, rowId: String, payload: [String: Any]) {
        lock.withLock {
            emitLocked(workspace: Self.studio, channel: channel, type: "agent_activity", id: rowId, rowVersion: nil, operation: "updated", payload: payload)
            persist()
        }
    }

    /// Historical events may name a resource already removed. Tower's authorization
    /// layer returns 400/resource-not-found before the record route can return 404.
    func emitMissingResource(workspace: String, channel: String, type: String) {
        lock.withLock {
            let id = UUID().uuidString.lowercased()
            missingEventResources[id] = "resource-not-found"
            emitLocked(workspace: workspace, channel: channel, type: type, id: id, rowVersion: 2)
        }
    }

    /// An event names a record whose route keeps failing with a 400 the client does not classify as "gone".
    /// Event catch-up cannot finish, yet membership is fine: sending must not depend on it.
    func emitUnreadableResource(workspace: String, channel: String, type: String) {
        lock.withLock {
            let id = UUID().uuidString.lowercased()
            missingEventResources[id] = "validation_error"
            emitLocked(workspace: workspace, channel: channel, type: type, id: id, rowVersion: 2)
        }
    }

    /// Rick replies in a conversation (the durable final message of an agent turn).
    func postAsAgent(channel: String, threadId: String, body: String) {
        lock.withLock {
            let source = allMessages().first { $0["thread_id"] as? String == threadId && $0["id"] as? String == $0["thread_source_message_id"] as? String }?["id"] as? String
            let id = UUID().uuidString.lowercased()
            let now = ISO8601DateFormatter.fixture.string(from: Date())
            posted.append(["id": id, "workspace_id": Self.studio, "channel_id": channel, "thread_id": threadId, "thread_source_message_id": source ?? id,
                           "body": body, "client_request_id": NSNull(), "record_state": "active", "row_version": 1,
                           "sender_npub": Self.rick, "created_by_actor_label": "Rick", "created_at": now, "updated_at": now])
            emitLocked(workspace: Self.studio, channel: channel, type: "message", id: id, rowVersion: 1)
            persist()
        }
    }

    func events(workspace: String, after row: Int, limit: Int) -> [[String: Any]] {
        lock.withLock { Array(eventLog.filter { ($0["workspace_id"] as? String) == workspace && ($0["row_version"] as! Int) > row }.prefix(limit)) }
    }

    var eventHead: Int { lock.withLock { eventLog.count } }

    /// Another member (Ana) posts a conversation or a reply, as if from another device.
    func postAsMember(channel: String, body: String, threadId: String? = nil, count: Int = 1, workspaceId: String? = nil, at: Date = Date()) {
        let workspace = workspaceId ?? Self.studio
        lock.withLock {
            let source = threadId.flatMap { thread in allMessages().first { $0["thread_id"] as? String == thread && $0["id"] as? String == $0["thread_source_message_id"] as? String }?["id"] as? String }
            for index in 0..<count {
                let id = UUID().uuidString.lowercased()
                let now = ISO8601DateFormatter.fixture.string(from: at)
                posted.append(["id": id, "workspace_id": workspace, "channel_id": channel, "thread_id": threadId ?? UUID().uuidString.lowercased(),
                               "thread_source_message_id": source ?? id, "body": count == 1 ? body : "\(body) \(index + 1)",
                               "client_request_id": NSNull(), "record_state": "active", "row_version": 1,
                               "sender_npub": Self.ana, "created_by_actor_label": "Ana", "created_at": now, "updated_at": now])
                emitLocked(workspace: workspace, channel: channel, type: "message", id: id, rowVersion: 1)
            }
            persist()
        }
    }

    /// Seed a thread root written by the signed-in sample identity whose thread title differs from its body, with a reply so the
    /// thread row shows its title label and reply bar. Returns the thread id. Isolated alignment regression only.
    @discardableResult
    func postOwnRoot(channel: String, body: String, title: String, workspaceId: String? = nil) -> String {
        let workspace = workspaceId ?? Self.studio
        let thread = UUID().uuidString.lowercased(), id = UUID().uuidString.lowercased()
        lock.withLock {
            let now = ISO8601DateFormatter.fixture.string(from: Date())
            posted.append(["id": id, "workspace_id": workspace, "channel_id": channel, "thread_id": thread, "thread_source_message_id": id, "body": body,
                           "client_request_id": NSNull(), "record_state": "active", "row_version": 1,
                           "sender_npub": _actor, "created_by_actor_label": "You", "created_at": now, "updated_at": now])
            var edits = manageMap("threadTitles")
            edits[thread] = ["title": title, "row_version": 2, "updated_at": now, "metadata": [String: Any]()]
            managed["threadTitles"] = edits
            persistManaged()
            emitLocked(workspace: workspace, channel: channel, type: "message", id: id, rowVersion: 1)
            persist()
        }
        return thread
    }

    /// Seed prior attachment metadata for the isolated native editing regression, never a production transport.
    func seedMessageAttachments(id: String, attachments: [[String: Any]]) {
        lock.withLock {
            guard var row = allMessages().first(where: { $0["id"] as? String == id }) else { return }
            row["attachments"] = attachments
            var metadata = row["metadata"] as? [String: Any] ?? [:]
            metadata["attachments"] = attachments
            row["metadata"] = metadata
            revised[id] = row
            persist()
        }
    }

    /// Author-only edit (row_version and a kind 33358 revision signature with `message_id` and `revision`), and delete.
    private func revise(_ request: URLRequest, id: String, query: [URLQueryItem]) throws -> (Int, Any) {
        let object = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        return lock.withLock {
            guard var row = allMessages().first(where: { $0["id"] as? String == id }), row["record_state"] as? String != "deleted" else {
                return (404, ["code": "message_not_found"])
            }
            let version = row["row_version"] as? Int ?? 1
            if request.httpMethod == "DELETE" {
                if let q = query.first(where: { $0.name == "row_version" })?.value, Int(q) != version { return (409, ["code": "stale_row_version"]) }
                row["record_state"] = "deleted"; row["body"] = ""; row["row_version"] = version + 1
            } else {
                guard row["sender_npub"] as? String == _actor else { return (403, ["code": "message_author_required"]) }
                guard object["row_version"] as? Int == version else { return (409, ["code": "stale_row_version"]) }
                let body = (object["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let event = ((object["message_signature"] as? [String: Any])?["nostr_event"] as? [String: Any]) ?? [:]
                let tags = (event["tags"] as? [[String]]) ?? []
                guard event["kind"] as? Int == 33358, event["content"] as? String == body, tags.contains(["message_id", id]),
                      tags.contains(["revision", String(version + 1)]) else {
                    return (400, ["code": "validation_error", "details": ["fields": [["message": "message_signature does not match the revision"]]]])
                }
                // Keep revision authority in sample readback too, so native UI checks can verify the exact signed bytes.
                row["mentions"] = object["mentions"] ?? []
                var metadata = row["metadata"] as? [String: Any] ?? [:]
                metadata["mentions"] = object["mentions"] ?? []
                metadata["agent_instruction_signature"] = object["message_signature"]
                row["metadata"] = metadata
                row["body"] = body; row["row_version"] = version + 1
                row["updated_at"] = ISO8601DateFormatter.fixture.string(from: Date())
            }
            revised[id] = row
            persist()
            return (200, ["message": row])
        }
    }

    /// An agent-style reply with the Markdown the web renders: heading, list, code, table, link and a mention.
    static let richMessage = """
    ## Build checklist
    @[Ana](mention:person:\(FixtureTower.ana)) the **native** pass is _ready_:

    1. Open the channel
    2. Check `swift test`
       - nested item

    ```sh
    xcodebuild -scheme Ambulando test
    ```

    | Surface | State |
    | --- | --- |
    | Chat | Markdown |
    | Docs | Images |

    > Notes from [the web app](https://example.invalid/notes)
    """

    /// Sample tasks, documents, files and inbox items, created once per fixture directory.
    func seedWorkIfNeeded() {
        guard !work.seeded() else { return }
        let me = actorNpub, w = work
        let general = Self.generalChannel, design = Self.designChannel, deploys = Self.deploysChannel
        let a = Self.scopeAmbulando, ops = Self.scopeOps
        let review = w.seedTask(scope: a, channel: general, title: "Review the native inbox", description: "Check read and done behave like the web inbox.",
                                state: "review", priority: "rock", assignee: me, creator: Self.ana)
        w.seedTask(scope: a, channel: general, title: "Write release notes for build 3", state: "in_progress", priority: "pebble", assignee: Self.rick, creator: Self.ana)
        w.seedTask(scope: a, channel: design, title: "Passage mark spacing", description: "Keep the white backing.", state: "ready", creator: Self.rick)
        w.seedTask(scope: a, channel: design, title: "Dark mode contrast pass", state: "new", creator: me)
        w.seedTask(scope: ops, channel: deploys, title: "Rotate staging certificates", state: "blocked", priority: "rock", creator: Self.rick)
        w.seedTask(scope: a, channel: general, title: "Archive old sync notes", state: "done", creator: Self.ana)
        w.seedTaskComment(task: review, body: "Assigned to you for the phone pass.", sender: Self.ana)

        let rich = Self.richDocument()
        let plan = w.seedDoc(scope: a, channel: general, title: "Native app plan", body: rich, contentType: DocumentBody.envelopeContentType)
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoCommentAvatarFallback") {
            w.seedDocComment(doc: plan, body: "Broken image keeps the recorded author", sender: Self.rick)
        }
        // Debug sample switch: another member holds the plan's edit lease.
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureDocLeaseHeld") { w.holdLease(doc: plan, by: Self.rick) }
        w.seedDoc(scope: a, channel: design, title: "Theme notes (Markdown)", body: Data("# Theme notes\n\nThe primary colour is **deep purple**.\n\n- Light\n- Dark".utf8),
                  contentType: "text/markdown")
        let folder = w.seedFolder(channel: general, scope: a, title: "Reports")
        w.seedFile(channel: general, scope: a, name: "sync-results.txt", bytes: Data("Sync storm: 20,000 rows, no dropped keystrokes.\n".utf8), contentType: "text/plain")
        w.seedFile(channel: general, scope: a, name: "q3-summary.csv", bytes: Data("week,tasks\n1,12\n2,9\n".utf8), contentType: "text/csv", folder: folder)
        if let png = Self.samplePNG() {
            w.seedFile(channel: design, scope: a, name: "palette.png", bytes: png, contentType: "image/png")
            // A Markdown document with a stored image (served by the sample storage route, loaded like any other object).
            let image = w.seedObject(png, contentType: "image/png", name: "board.png")
            let markdown = "# Release board\n\nThe palette as it ships:\n\n![Palette board](storage://\(image))\n\n| Step | Owner |\n| --- | --- |\n| Build | Rick |\n| Review | Ana |\n"
            w.seedDoc(scope: a, channel: design, title: "Release board (Markdown)", body: Data(markdown.utf8), contentType: "text/markdown")
        }

        if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureWiki") { seedWikiDocuments(w) }
        // Whiteboard and HTML artefacts, for the Docs table's mixed list (`-AmbulandoFixtureArtefacts`).
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureArtefacts") {
            func descriptor(_ kind: String) -> [String: Any] {
                ["artefact": ["schema_version": 1, "format_version": 1, "type": kind, "editor_id": "builtin.\(kind)"]]
            }
            w.seedFile(channel: general, scope: a, name: "Launch sketch", bytes: Data("{}".utf8), contentType: "application/json", metadata: descriptor("excalidraw"))
            let page = w.seedFile(channel: design, scope: a, name: "Release page", bytes: Data("<h1>Release</h1>".utf8), contentType: "text/html", metadata: descriptor("html"))
            // Exercise a cross-channel reference using the same File identity as the Docs row.
            lock.withLock {
                let id = Self.uuid(40, "f1c7aaaa")
                guard var message = allMessages().first(where: { $0["id"] as? String == id }) else { return }
                message["body"] = "Open @[Release page](mention:file:\(page))"
                revised[id] = message
                persist()
            }
        }

        seedNotificationsIfNeeded(task: review, doc: plan)
        // `-AmbulandoFixtureInbox`: the sample Tower serves the viewer's personal inbox state (capability `pg_resource_inbox_state`).
        let inbox = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureInbox")
        w.seedViewState(type: "task", resource: review, scope: a, channel: general, activity: 3, viewed: 1, attention: 3, inbox: inbox)
        w.seedViewState(type: "document", resource: plan, scope: a, channel: general, activity: 2, viewed: 1, inbox: inbox)
        w.seedViewState(type: "thread", resource: Self.uuid(39, "f1c7bbbb"), scope: a, channel: general, activity: 4, viewed: 2, mention: ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureUnreadMention") ? 3 : 0, inbox: inbox)
        w.markSeeded()
    }

    /// Tower time the sample records are stamped around (`SampleWorkTower`, `SampleNotificationTower`).
    static let sampleServerTime = "2026-10-26T12:00:00Z"

    static let wikiTarget = "f1c70000-0000-4000-8000-0000000000d1"
    static let wikiHub = "f1c70000-0000-4000-8000-0000000000d2"

    /// Disposable documents for wiki-link checks (`-AmbulandoFixtureWiki`): a hub that links to an existing page by its stable id,
    /// to a missing page, to a title two pages share, and has the same text inside code; a page in another scope; a markdown hub.
    func seedWikiDocuments(_ w: SampleWorkTower) {
        let a = Self.scopeAmbulando, ops = Self.scopeOps, general = Self.generalChannel, design = Self.designChannel, deploys = Self.deploysChannel
        func t(_ s: String, _ marks: [String] = []) -> JSONValue {
            var pairs: [(String, JSONValue)] = [("type", .string("text")), ("text", .string(s))]
            if !marks.isEmpty { pairs.append(("marks", .array(marks.map { .object([("type", .string($0))]) }))) }
            return .object(pairs)
        }
        func para(_ content: [JSONValue]) -> JSONValue { .object([("type", .string("paragraph")), ("content", .array(content))]) }
        func rich(_ blocks: [JSONValue]) -> Data {
            let state = JSONValue.object([("type", .string("doc")), ("content", .array(blocks))])
            return JSONValue.object([("format", .string(DocumentBody.envelopeFormat)),
                                     ("content_model", .object(ProseMirrorMarkdown.contentModelFields(state)))]).serialized()
        }
        func plain(_ text: String) -> Data { rich([para([t(text)])]) }
        w.seedDoc(id: Self.wikiTarget, scope: a, channel: general, title: "Wiki target", body: plain("The page the stable link points at."), contentType: DocumentBody.envelopeContentType)
        w.seedDoc(scope: a, channel: design, title: "Twin", body: plain("First twin."), contentType: DocumentBody.envelopeContentType)
        w.seedDoc(scope: a, channel: design, title: "Twin", body: plain("Second twin."), contentType: DocumentBody.envelopeContentType)
        w.seedDoc(scope: ops, channel: deploys, title: "Ops runbook", body: plain("Lives in another scope."), contentType: DocumentBody.envelopeContentType)
        let link = JSONValue.object([("type", .string("fdWikiLink")), ("attrs", .object([("documentId", .string(Self.wikiTarget)), ("title", .string("Old target name"))]))])
        w.seedDoc(id: Self.wikiHub, scope: a, channel: design, title: "Wiki hub", body: rich([
            para([t("Open "), link, t(".")]),
            para([t("Create [[Fresh page]] from here.")]),
            para([t("Pick one of [[Twin]].")]),
            para([t("Keep "), t("[[Literal in code]]", ["code"]), t(" as it is.")]),
        ]), contentType: DocumentBody.envelopeContentType)
        // Starts with a marked record link, matching the iPhone Return regression without using a real document.
        let mention = JSONValue.object([("type", .string("text")), ("text", .string("Wiki target")),
            ("marks", .array([.object([("type", .string("fdMention")), ("attrs", .object([
                ("label", .string("Wiki target")), ("mentionType", .string("doc")), ("mentionId", .string(Self.wikiTarget))
            ]))])]))])
        w.seedDoc(scope: a, channel: design, title: "Return before link", body: rich([para([mention])]), contentType: DocumentBody.envelopeContentType)
        w.seedDoc(scope: a, channel: design, title: "Wiki hub (Markdown)", body: Data("Open [Old target name](wiki:\(Self.wikiTarget)) and [[Fresh markdown page]] and `[[Literal in code]]`.".utf8), contentType: "text/markdown")
    }

    /// A realistic inbox: a mention in a conversation (three updates), an assignment, a document comment tag, a direct message,
    /// an object from another app (no screen here: generic detail) and one already read. Inbox "started" with these.
    func seedNotificationsIfNeeded(task: String, doc: String) {
        guard !notifications.seeded else { return }
        let general = Self.generalChannel, thread = Self.uuid(39, "f1c7bbbb")
        notifications.add(category: "chat_thread", title: "New replies in a conversation", body: "Native chat review", kind: .thread(channel: general, thread: thread), read: true)
        notifications.add(category: "comment_tag", title: "Ana tagged you in a comment", body: "Native app plan", kind: .doc(doc))
        notifications.add(category: "dm", title: "Ana sent you a message", body: "Can you look at the outbox states?", kind: .thread(channel: general, thread: Self.uuid(38, "f1c7bbbb")))
        notifications.add(category: "task_assignment", title: "Ana assigned you a task", body: "Review the native inbox", kind: .task(task))
        notifications.add(category: "capture_delivery_failed", title: "Blinkers needs attention", body: "Capture delivery failed", kind: .appObject(app: "blinkers", label: "Blinkers"))
        notifications.add(category: "mention", title: "Ana mentioned you", body: "Native chat review", kind: .thread(channel: general, thread: thread), updates: 3)
        notifications.markSeeded()
    }

    /// Another member mentions the signed-in person (a live notification, with its event hint).
    func simulateNotification() {
        let general = Self.generalChannel, thread = Self.uuid(39, "f1c7bbbb")
        lock.withLock {
            notifications.add(category: "mention", title: "Rick mentioned you", body: "Live mention \(notifications.head)", kind: .thread(channel: general, thread: thread))
            emitLocked(workspace: Self.studio, channel: nil, type: "notification_item", id: nil, rowVersion: nil, operation: "created")
            persist()
        }
    }

    static let canvasDoc = "f1c70000-0000-4000-8000-0000000000d7"
    static let canvasTask = "f1c70000-0000-4000-8000-0000000000e7"
    static let boardFile = "f1c70000-0000-4000-8000-0000000000f7"
    static let boardVersion = "f1c70000-0000-4000-8000-0000000000f8"
    static let lockedFile = "f1c70000-0000-4000-8000-0000000000f9"

    /// Sample Context Tree, canvases (with every naplet kind, a board and a locked item), agents, WApps and pins, created
    /// once per fixture directory. Shapes follow Tower's serializers; it is still sample data, never evidence of Tower.
    func seedSurfacesIfNeeded() {
        let s = surfaces
        s.seedInstalledNapplet(app: Self.appNpub, owner: Self.ana, tower: Self.appNpub)
        guard !s.seeded() else { return }
        let a = Self.scopeAmbulando, general = Self.generalChannel, design = Self.designChannel
        let thread = Self.uuid(39, "f1c7bbbb")
        // Records the surfaces point at, in the sample task/document routes too.
        let notes = "# Build 7 launch notes\n\nContext Tree, Canvas, agents and the Toolbox are native on iPhone.\n\n- Pins sync with the web\n- Boards are read only"
        work.seedDoc(id: Self.canvasDoc, scope: a, channel: general, title: "Build 7 launch notes", body: Data(notes.utf8), contentType: "text/markdown")
        let channelLink = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureChannelLink")
            ? "Open @[design](mention:channel:\(design)) for channel options." : nil
        work.seedTask(id: Self.canvasTask, scope: a, channel: general, title: "Ship build 7 to TestFlight-free phone", description: channelLink,
                      state: "ready", priority: "rock", creator: Self.ana)
        s.seedRecord(id: Self.canvasDoc, type: "document", title: "Build 7 launch notes", channel: general, scope: a)
        s.seedRecord(id: Self.canvasTask, type: "task", title: "Ship build 7 to TestFlight-free phone", channel: general, scope: a)
        s.seedRecord(id: thread, type: "thread", title: "Native chat review", channel: general, scope: a)
        s.seedRecord(id: design, type: "channel", title: "design", channel: design, scope: a)
        s.seedRecord(id: Self.lockedFile, type: "file", title: "Board-only budget", channel: design, scope: a)
        s.deny(record: Self.lockedFile)

        // Context Tree for the Ambulando scope.
        let root = s.seedComponent(scope: a, title: "Native iPhone app", sortOrder: 0)
        let sync = s.seedComponent(scope: a, title: "Sync and storage", parent: root, sortOrder: 0)
        let surfacesNode = s.seedComponent(scope: a, title: "Workspace surfaces", parent: root, sortOrder: 1)
        s.seedComponent(scope: a, title: "Release", sortOrder: 1)
        s.seedReference(component: sync, type: "doc", recordId: Self.canvasDoc, sortOrder: 0)
        s.seedReference(component: surfacesNode, type: "task", recordId: Self.canvasTask, sortOrder: 0)
        s.seedReference(component: surfacesNode, type: "file", recordId: Self.lockedFile, sortOrder: 1)
        s.seedReference(component: surfacesNode, type: "artifact", artifact: ["origin": "https://artifacts.sample.invalid", "project": "Wingman_Suite",
                                                                            "artifact": "wingman-suite-arch", "page": "index.html", "version_policy": "latest"], sortOrder: 2)

        // Canvas with every naplet kind this app draws, a board and a locked item.
        let launch = s.seedCanvas(title: "Launch board", position: 1, viewport: ["x": 0, "y": 0, "scale": 1])
        s.seedCanvas(title: "Retro", position: 2)
        s.seedNaplet(canvas: launch, sourceType: "document", sourceId: Self.canvasDoc, title: "Build 7 launch notes",
                     layout: ["x": 40, "y": 80, "width": 360, "height": 260, "z": 1],
                     content: ["title": "Build 7 launch notes", "body": notes, "updated_at": "2026-10-24T09:00:00.000Z"])
        s.seedNaplet(canvas: launch, sourceType: "task_list", sourceId: general, title: "General tasks",
                     layout: ["x": 440, "y": 80, "width": 320, "height": 260, "z": 2],
                     content: ["tasks": [["id": Self.canvasTask, "title": "Ship build 7 to TestFlight-free phone", "state": "ready"]]])
        s.seedNaplet(canvas: launch, sourceType: "chat_thread", sourceId: thread, title: "Native chat review",
                     layout: ["x": 40, "y": 380, "width": 360, "height": 280, "z": 3],
                     content: ["messages": [["id": Self.uuid(100, "f1c7aaaa"), "author": "Rick", "body": "Looks right on my phone", "created_at": Self.time(100)],
                                            ["id": Self.uuid(101, "f1c7aaaa"), "author": "Ana", "body": "Retry kept the same request id", "created_at": Self.time(101)]]])
        let board = Self.sampleBoard()
        let projection = s.seedBoardVersion(fileId: Self.boardFile, versionId: Self.boardVersion, versionNumber: 2, bytes: board)
        boards.seed(fileId: Self.boardFile, bytes: board, canWrite: true, author: Self.ana)
        s.seedNaplet(canvas: launch, sourceType: "task_tree", sourceId: general, title: "Task Tree",
                     layout: ["x": 40, "y": 740, "width": 820, "height": 440, "z": 9],
                     content: ["channel_id": general, "scope_id": a, "channel_title": "general", "can_create": true])
        s.seedNaplet(canvas: launch, sourceType: "excalidraw", sourceId: Self.boardFile, title: "Architecture sketch",
                     layout: ["x": 440, "y": 380, "width": 420, "height": 300, "z": 4], content: projection)
        s.seedNaplet(canvas: launch, sourceType: "document", sourceId: Self.lockedFile, title: "Budget",
                     layout: ["x": 900, "y": 80, "width": 240, "height": 180, "z": 5], content: ["body": "not for this viewer"])
        s.seedNaplet(canvas: launch, sourceType: "html", sourceId: UUID().uuidString.lowercased(), title: "Status page",
                     layout: ["x": 900, "y": 300, "width": 260, "height": 200, "z": 6],
                     content: ["html": "<h1>Status</h1><p>All green.</p><p id='bridge'></p><script>document.getElementById('bridge').textContent = 'Sandbox nostr: ' + typeof window.nostr;</script><a href='https://browser.sample.invalid/naplet' target='_blank'>Open signed browser</a>", "version_number": 1])
        s.seedElement(canvas: launch, kind: "text", layout: ["x": 40, "y": 20, "width": 400, "height": 40, "z": 7], data: ["text": "Build 7 launch", "fontSize": 28])
        s.seedElement(canvas: launch, kind: "arrow", layout: ["x": 400, "y": 200, "width": 40, "height": 10, "z": 8], data: ["start": [0, 5], "end": [40, 5]])
        s.seedElement(canvas: launch, kind: "rectangle", layout: ["x": 20, "y": 60, "width": 860, "height": 640, "z": 0], data: [:])

        // Agents and their activity in #general.
        s.seedAgent(npub: Self.rick, name: "Rick", sortOrder: 1)
        // A second launcher agent, so the Mac Deck's My Agents stack has a card behind the top one.
        s.seedAgent(npub: Self.brick, name: "Brick", sortOrder: 2, avatarURL: FixtureProfileSource.host + "brick.png")
        // A turn that stopped reporting an hour ago (lease lapsed): listed under Not responding, never shown as working.
        s.seedActivity(channel: general, scope: a, thread: thread, agent: Self.rick, state: "working", label: "Checking the outbox retry states", leaseSeconds: -3600)
        s.seedActivity(channel: general, scope: a, thread: thread, agent: Self.rick, state: "completed", label: "Answered the theme question")

        // Toolbox and pins.
        // Launcher logos: a cached sample image, a missing one (favicon fallback that fails) and one that is not an image.
        s.seedWapp(title: "Timesheets", launchURL: "https://timesheets.sample.invalid/", description: "Log time against tasks",
                   iconURL: FixtureProfileSource.host + "timesheets.png", sortOrder: 1, owner: Self.ana)
        s.seedWapp(title: "Legacy tool", launchURL: "http://legacy.sample.invalid/", description: "Served without HTTPS", sortOrder: 2, owner: Self.ana)
        // Served from memory by the browser's sample page (`browserSample`), so launching it can use `window.nostr` offline.
        s.seedWapp(title: "Sample Artifacts", launchURL: "https://browser.sample.invalid/apps/artifacts", description: "A Nostr web app", sortOrder: 3, owner: Self.rick)
        s.seedWapp(title: "Field Notes", launchURL: "https://fieldnotes.sample.invalid/", description: "Notes from site visits",
                   iconURL: FixtureProfileSource.host + "broken.png", sortOrder: 4, owner: Self.ana)
        s.externalPin(type: "thread", resource: thread, pinned: true)
        s.externalPin(type: "channel", resource: design, pinned: true)
        s.markSeeded()
    }

    /// A small Excalidraw scene: three boxes, arrows, text and one embeddable (listed as not drawn).
    static func sampleBoard() -> Data {
        func element(_ id: String, _ type: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["id": id, "type": type, "x": x, "y": y, "width": w, "height": h, "angle": 0, "strokeColor": "#1e1e1e", "backgroundColor": "transparent",
             "fillStyle": "solid", "strokeWidth": 2, "strokeStyle": "solid", "roughness": 1, "opacity": 100, "version": 1, "isDeleted": false].merging(extra) { _, b in b }
        }
        let elements: [[String: Any]] = [
            element("tower", "rectangle", 0, 0, 180, 80, ["backgroundColor": "#d0bfff", "roundness": ["type": 3]]),
            element("tower-text", "text", 20, 28, 140, 25, ["text": "Tower", "fontSize": 20, "textAlign": "center", "containerId": "tower"]),
            element("sync", "rectangle", 260, 0, 180, 80, ["backgroundColor": "#a5d8ff", "fillStyle": "hachure"]),
            element("sync-text", "text", 280, 28, 140, 25, ["text": "Sync engine", "fontSize": 20, "textAlign": "center", "containerId": "sync"]),
            element("store", "ellipse", 260, 160, 180, 90, ["backgroundColor": "#b2f2bb"]),
            element("store-text", "text", 280, 192, 140, 25, ["text": "SQLite", "fontSize": 20, "textAlign": "center", "containerId": "store"]),
            element("a1", "arrow", 180, 40, 80, 0, ["points": [[0, 0], [80, 0]], "endArrowhead": "arrow"]),
            element("a2", "arrow", 350, 80, 0, 80, ["points": [[0, 0], [0, 80]], "endArrowhead": "triangle", "strokeStyle": "dashed"]),
            element("note", "text", 0, 120, 220, 50, ["text": "Screens read only\nfrom SQLite", "fontSize": 16]),
            element("embed", "embeddable", 0, 200, 200, 100, ["link": "https://example.invalid/video"]),
        ]
        let scene: [String: Any] = ["type": "excalidraw", "version": 2, "source": "wingman-ambulando", "elements": elements, "appState": [:], "files": [:]]
        return (try? JSONSerialization.data(withJSONObject: scene, options: [.sortedKeys])) ?? Data()
    }

    /// A web-format document (ProseMirror authoritative) with marks, a task list, a link, a table and a node this app
    /// does not know, so the reader and editor are exercised on real structure.
    static func richDocument() -> Data {
        func t(_ s: String, _ marks: [String] = []) -> JSONValue {
            var pairs: [(String, JSONValue)] = [("type", .string("text")), ("text", .string(s))]
            if !marks.isEmpty { pairs.append(("marks", .array(marks.map { .object([("type", .string($0))]) }))) }
            return .object(pairs)
        }
        func block(_ type: String, _ id: String, _ content: [JSONValue], attrs: [(String, JSONValue)] = []) -> JSONValue {
            .object([("type", .string(type)), ("attrs", .object([("fdBlockId", .string(id))] + attrs)), ("content", .array(content))])
        }
        func para(_ content: [JSONValue]) -> JSONValue { .object([("type", .string("paragraph")), ("content", .array(content))]) }
        let link = JSONValue.object([("type", .string("text")), ("text", .string("web inbox")),
                                     ("marks", .array([.object([("type", .string("link")), ("attrs", .object([("href", .string("https://browser.sample.invalid/document"))]))])]))])
        let task: (Bool, String) -> JSONValue = { checked, label in
            .object([("type", .string("taskItem")), ("attrs", .object([("checked", .bool(checked))])), ("content", .array([para([t(label)])]))])
        }
        let cell: (String) -> JSONValue = { .object([("type", .string("tableCell")), ("content", .array([para([t($0)])]))]) }
        let state = JSONValue.object([("type", .string("doc")), ("content", .array([
            block("heading", "pm_plan_h1", [t("Native app plan")], attrs: [("level", .int(1))]),
            block("paragraph", "pm_plan_p1", [t("Every screen reads from "), t("local storage", ["bold"]), t(", and sync runs "), t("off the main thread", ["italic"]), t(".")]),
            block("paragraph", "pm_plan_p2", [t("Compare with the "), link, t(" before release.")]),
            block("taskList", "pm_plan_tl", [task(true, "Chat and outbox"), task(false, "Tasks, docs, files and inbox")]),
            block("table", "pm_plan_tb", [.object([("type", .string("tableRow")), ("content", .array([cell("Surface"), cell("State")]))]),
                                          .object([("type", .string("tableRow")), ("content", .array([cell("Docs"), cell("Native")]))])]),
            .object([("type", .string("fdCalloutWidget")), ("attrs", .object([("fdBlockId", .string("pm_plan_w1")), ("tone", .string("info"))]))]),
            block("paragraph", "pm_plan_p3", [t("Edit this paragraph on the phone.")]),
        ]))])
        let model = JSONValue.object(ProseMirrorMarkdown.contentModelFields(state))
        return JSONValue.object([("format", .string(DocumentBody.envelopeFormat)), ("content_model", model)]).serialized()
    }

    static func samplePNG() -> Data? {
        #if os(macOS)
        return png(width: 96, height: 64) { context in
            context.setFillColor(CGColor(red: 0.17, green: 0.11, blue: 0.24, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
            context.setFillColor(CGColor(red: 0.75, green: 0.30, blue: 0.05, alpha: 1)); context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        }
        #else
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 64))
        let image = renderer.image { context in
            UIColor(red: 0.17, green: 0.11, blue: 0.24, alpha: 1).setFill(); context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
            UIColor(red: 0.75, green: 0.30, blue: 0.05, alpha: 1).setFill(); context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        }
        return image.pngData()
        #endif
    }

    /// A PNG drawn with Core Graphics (the Mac build's stand-in for UIGraphicsImageRenderer; origin bottom-left).
    static func png(width: Int, height: Int, draw: (CGContext) -> Void) -> Data? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(context)
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private func workspace(_ id: String, _ label: String) -> [String: Any] {
        ["identity": WorkspaceReportFixture.enabled && id == Self.studio ? WorkspaceReportFixture.identity : (NappletRuntimeFixture.enabled ? ["workspace_id":id,"app_npub":Self.appNpub,"workspace_owner_npub":Self.ana,"tower_service_npub":Self.appNpub,"workspace_service_npub":Self.appNpub] : ["workspace_id": id, "app_npub": Self.appNpub, "workspace_owner_npub": (briefing != nil || Self.typedInboxOwner) && id == Self.studio ? actorNpub : Self.ana]), "label": label, "slug": label.lowercased(),
         "metadata": ["feature_flags": ["canvas": ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureCanvas")]],
         "tower_base_url": FixtureEnvironment.origin, "membership": ["role": "member"]]
    }
    private func scope(_ id: String, _ w: String, _ name: String) -> [String: Any] {
        ["id": id, "workspace_id": w, "name": name, "kind": "project", "row_version": 1, "updated_at": "2026-10-01T00:00:00.000Z"]
    }
    private func channel(_ id: String, _ w: String, _ s: String, _ name: String, _ position: Double) -> [String: Any] {
        ["id": id, "workspace_id": w, "scope_id": s, "name": name, "kind": "channel", "position": position, "row_version": 1, "updated_at": "2026-10-01T00:00:00.000Z"]
    }
    private func member(_ npub: String, _ name: String?, _ kind: String) -> [String: Any] {
        ["actor": ["actor_id": goals?.actorId(for: npub) ?? (ProcessInfo.processInfo.arguments.contains("-AmbulandoCommentAvatarCheck") && npub == actorNpub ? "f1c70000-0000-4000-8000-0000000000e1" : UUID().uuidString.lowercased()), "npub": npub, "kind": kind, "display_name": name.map { $0 as Any } ?? NSNull()]]
    }
    private func thread(for root: [String: Any]) -> [String: Any] {
        let edit = manageMap("threadTitles")[root["thread_id"] as? String ?? ""]
        return ["id": root["thread_id"]!, "workspace_id": root["workspace_id"]!, "channel_id": root["channel_id"]!, "source_message_id": root["id"]!,
                "title": (edit?["title"] as? String) ?? MentionCodec.plain(root["body"] as? String ?? ""), "record_state": "active",
                "row_version": (edit?["row_version"] as? Int) ?? 1, "updated_at": (edit?["updated_at"] as? String) ?? root["updated_at"]!,
                "metadata": edit?["metadata"] as? [String: Any] ?? [:]]
    }

    /// `PATCH …/threads/:t` as Tower answers it: a title change guarded by `row_version` (a stale one is a 409
    /// `stale_row_version`), and a refusal for a title containing "deny" so the sample can show the permission message.
    private func renameThread(_ id: String, _ request: URLRequest) -> (Int, Any) {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        return lock.withLock {
            guard let root = allMessages().first(where: { $0["thread_id"] as? String == id && $0["id"] as? String == $0["thread_source_message_id"] as? String })
            else { return (404, ["code": "thread_not_found"]) }
            let existing = thread(for: root)
            let title = (body["title"] as? String ?? existing["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if body["metadata"] != nil {
                guard body["metadata"] is [String: Any], let version = body["row_version"] as? Int, version > 0 else { return (400, ["code": "validation_error"]) }
            }
            guard !title.isEmpty, title.count <= 120 else { return (400, ["code": "validation_error"]) }
            if title.lowercased().contains("deny") { return (403, ["code": "forbidden", "error": "Permission denied"]) }
            let current = thread(for: root)["row_version"] as? Int ?? 1
            if title == "Simulate title conflict" {
                var edits = manageMap("threadTitles")
                edits[id] = ["title": "Title from another editor", "row_version": current + 1, "updated_at": ISO8601DateFormatter.fixture.string(from: Date())]
                managed["threadTitles"] = edits
                persistManaged()
                return (409, ["code": "stale_row_version"])
            }
            if let sent = body["row_version"] as? Int, sent != current { return (409, ["code": "stale_row_version"]) }
            var edits = manageMap("threadTitles")
            edits[id] = ["title": title, "row_version": current + 1, "updated_at": ISO8601DateFormatter.fixture.string(from: Date()),
                         "metadata": body["metadata"] as? [String: Any] ?? existing["metadata"] as? [String: Any] ?? [:]]
            managed["threadTitles"] = edits
            persistManaged()
            return (200, ["thread": thread(for: root)])
        }
    }
}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let fixture: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// SSE stand-in for sample-data mode: speaks the same frames as Tower's `/events/stream` (connected, events with ids,
/// heartbeat comments), reading the fixture event log. Requests must be NIP-98 signed like the real route.
final class FixtureEventStream: EventStreamTransport, @unchecked Sendable {
    let tower: FixtureTower
    init(tower: FixtureTower) { self.tower = tower }

    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, EventChunks) {
        if tower.offline { throw URLError(.notConnectedToInternet) }
        let url = request.url!
        let authorized = request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true
        let parts = url.path.split(separator: "/").map(String.init)
        let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "cursor" }?.value
        let status = !authorized ? 401 : (parts.count >= 6 && parts.last == "stream" ? (FixtureTower.eventRow(cursor) == nil ? 400 : 200) : 404)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        let workspace = parts.count >= 5 ? parts[4] : ""
        let tower = self.tower
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                guard status == 200, var after = FixtureTower.eventRow(cursor) else { continuation.finish(); return }
                continuation.yield(Data("event: connected\ndata: {\"cursor\":\"\(cursor ?? "")\",\"poll_ms\":1000}\n\n".utf8))
                var beats = 0
                while !Task.isCancelled {
                    if tower.offline { continuation.finish(throwing: URLError(.networkConnectionLost)); return }
                    for event in tower.events(workspace: workspace, after: after, limit: 50) {
                        let data = (try? JSONSerialization.data(withJSONObject: event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        after = event["row_version"] as? Int ?? after
                        continuation.yield(Data("id: \(after)\nevent: flightdeck_pg.event\ndata: \(data)\n\n".utf8))
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    beats += 1
                    if beats % 20 == 0 { continuation.yield(Data(": heartbeat\n\n".utf8)) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (response, EventChunks(stream))
    }
}

/// Sample public profiles (sample-data mode only). Real profiles are signed relay events checked by
/// `ProfileEventFilter`; these are synthetic records for synthetic people, so there is nothing to verify.
final class FixtureProfileSource: ProfileSource, @unchecked Sendable {
    static let host = "https://avatars.sample.invalid/"
    let tower: FixtureTower
    init(tower: FixtureTower) { self.tower = tower }

    func profiles(pubkeys: [String]) async throws -> [ProfileRecord] {
        if tower.offline { throw URLError(.notConnectedToInternet) }
        try await Task.sleep(for: .milliseconds(150))
        let me = tower.actorNpub
        let people: [String: (display: String?, name: String?, picture: String?)] = [
            me: ("Sample Explorer", "explorer", Self.host + "you.png"),
            FixtureTower.ana: ("Ana Lima", "ana", Self.host + "ana.png"),
            FixtureTower.bea: ("Bea Ortiz", "bea", Self.host + "bea.png"),
            // A profile whose picture is not an image: the app keeps Rick's initials.
            FixtureTower.rick: (nil, "rick", Self.host + "broken.png"),
        ]
        let now = Date()
        return pubkeys.compactMap { pubkey in
            guard let npub = NostrKeys.npub(publicKeyHex: pubkey), let p = people[npub] else { return nil }
            return ProfileRecord(pubkey: pubkey, npub: npub, displayName: p.display, name: p.name, picture: p.picture,
                                 eventId: SHA256Hex.of(npub), eventCreatedAt: 1_792_800_000, status: .found, checkedAt: now)
        }
    }
}

/// Sample avatar host: draws a generic two-tone badge per name; `broken.png` answers bytes that are not an image.
final class FixtureAvatarTransport: AvatarTransport, @unchecked Sendable {
    let tower: FixtureTower
    init(tower: FixtureTower) { self.tower = tower }

    func fetch(_ url: URL, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        if tower.offline { throw URLError(.notConnectedToInternet) }
        guard url.host == "avatars.sample.invalid" else { throw URLError(.cannotFindHost) }
        try await Task.sleep(for: .milliseconds(120))
        let name = url.deletingPathExtension().lastPathComponent
        let data = name == "broken" ? Data("not an image".utf8) : Self.badge(name)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
        return (data, response)
    }

    static func badge(_ name: String) -> Data {
        #if os(macOS)
        let palette: [String: (CGColor, CGColor)] = [
            "you": (CGColor(red: 0.13, green: 0.36, blue: 0.52, alpha: 1), CGColor(red: 0.68, green: 0.82, blue: 0.94, alpha: 1)),
            "ana": (CGColor(red: 0.75, green: 0.30, blue: 0.05, alpha: 1), CGColor(red: 1.00, green: 0.80, blue: 0.62, alpha: 1)),
            "bea": (CGColor(red: 0.15, green: 0.38, blue: 0.24, alpha: 1), CGColor(red: 0.64, green: 0.82, blue: 0.71, alpha: 1)),
        ]
        let (dark, light) = palette[name] ?? (CGColor(gray: 0.33, alpha: 1), CGColor(gray: 0.67, alpha: 1))
        return FixtureTower.png(width: 256, height: 256) { context in
            context.setFillColor(dark); context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            context.setFillColor(light)
            context.fillEllipse(in: CGRect(x: 64, y: 256 - 40 - 128, width: 128, height: 128))
            context.fillEllipse(in: CGRect(x: 24, y: 256 - 168 - 176, width: 208, height: 176))
        } ?? Data()
        #else
        let palette: [String: (UIColor, UIColor)] = [
            "you": (UIColor(red: 0.13, green: 0.36, blue: 0.52, alpha: 1), UIColor(red: 0.68, green: 0.82, blue: 0.94, alpha: 1)),
            "ana": (UIColor(red: 0.75, green: 0.30, blue: 0.05, alpha: 1), UIColor(red: 1.00, green: 0.80, blue: 0.62, alpha: 1)),
            "bea": (UIColor(red: 0.15, green: 0.38, blue: 0.24, alpha: 1), UIColor(red: 0.64, green: 0.82, blue: 0.71, alpha: 1)),
        ]
        let (dark, light) = palette[name] ?? (.darkGray, .lightGray)
        let size = CGSize(width: 256, height: 256)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            dark.setFill(); context.fill(CGRect(origin: .zero, size: size))
            light.setFill(); context.cgContext.fillEllipse(in: CGRect(x: 64, y: 40, width: 128, height: 128))
            context.cgContext.fillEllipse(in: CGRect(x: 24, y: 168, width: 208, height: 176))
        }
        return image.pngData() ?? Data()
        #endif
    }
}
