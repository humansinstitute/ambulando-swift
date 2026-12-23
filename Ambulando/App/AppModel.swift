import AmbulandoCore
#if os(iOS)
import BackgroundTasks
#endif
import Foundation
import Network
import Observation
import os
#if os(iOS)
import UIKit
#endif

/// A place in chat navigation. Routes carry their workspace so a restored or stale path can never open a
/// conversation under a different workspace.
enum ChatRoute: Hashable, Codable {
    case channel(workspaceId: String, channelId: String)
    case thread(workspaceId: String, channelId: String, threadId: String)

    var workspaceId: String {
        switch self {
        case .channel(let w, _), .thread(let w, _, _): w
        }
    }
}

/// A record opened from the inbox, search or another tab. Like chat routes, it carries its workspace.
enum WorkRoute: Hashable {
    case task(workspaceId: String, taskId: String)
    case doc(workspaceId: String, docId: String)
    case file(workspaceId: String, fileId: String)
    case thread(workspaceId: String, channelId: String, threadId: String)
    case channel(workspaceId: String, channelId: String)
    /// A conversation known only by id (a pin or a canvas naplet); its channel is looked up or fetched first.
    case threadById(workspaceId: String, threadId: String)
    case canvas(workspaceId: String, canvasId: String)
    /// An Excalidraw board on a canvas, full screen.
    case board(workspaceId: String, canvasId: String, napletId: String)
    case contextComponent(workspaceId: String, scopeId: String, componentId: String)
    /// Publisher-owned web content in a labelled view.
    case webContent(workspaceId: String, source: WebContentSource)
    /// The personal Goals list, and one goal (a File in the owner's private Goals channel).
    case goals(workspaceId: String)
    case workspaceGoals(workspaceId: String)
    case loops(workspaceId: String)
    case goal(workspaceId: String, fileId: String)
    /// Searchable living topic reference owned by the active workspace's Chief of Staff private cohort.
    case chiefOfStaffTopics(workspaceId: String)
    /// The viewer's private Personal Inbox (`Inbox > <npub>`) in this workspace.
    case personalInbox(workspaceId: String)

    var workspaceId: String {
        switch self {
        case .task(let w, _), .doc(let w, _), .file(let w, _), .thread(let w, _, _), .channel(let w, _), .threadById(let w, _), .canvas(let w, _),
             .board(let w, _, _), .contextComponent(let w, _, _), .webContent(let w, _), .goals(let w), .workspaceGoals(let w), .loops(let w), .goal(let w, _), .chiefOfStaffTopics(let w), .personalInbox(let w): w
        }
    }
}


/// App-wide state on the main actor. It owns no network or database work itself: it forwards
/// intents to `WorkspaceSync`/`OutboxSender` via `SyncEngine` (sole network owner) and reads the store via `LiveQuery`.
@MainActor
@Observable
final class AppModel {
    #if os(iOS)
    var phonePrivateLinks: [String: [PrivateSiteLink]] = [:]
    #endif
    #if os(macOS)
    struct RoutineLinkTarget: Equatable, Sendable {
        let workspaceId: String
        let routineId: String
        var edit = false
    }
    var routineDraft: (WorkspaceBoundary, ChatTarget, String)?
    var pendingRoutineTarget: RoutineLinkTarget?
    #else
    var phoneRoutineID: String?
    var phoneEditRoutine = false
    #endif
    #if os(macOS)
    let dataRefresh = MacDataRefresh()
    @ObservationIgnored var macIdentityVault: MacIdentityVaultStore?
    #endif
    enum Phase: Equatable { case starting, failed(String), ready }

    private(set) var phase: Phase = .starting
    private(set) var workspaceIndexMessage: String?
    private(set) var workspaceIndexPending = false
    private(set) var pendingTowerWorkspaceChoice: String?
    private(set) var discoveredTowers = [String]()
    private(set) var towerDiscoveryBusy = false
    private(set) var towerDiscoveryError: String?
    @ObservationIgnored private var towerDiscoveryAccount: String?
    @ObservationIgnored private var pendingTowerConnection: ConnectionRecord?
    @ObservationIgnored private var pendingTowerEpoch = 0

    func discoverTowers() async {
        guard !Product.isGrandparentChat else { return } // Preserve the separate restricted family setup.
        if fixture != nil {
            discoveredTowers = [FixtureEnvironment.origin]
            towerDiscoveryError = nil
            return // Test/sample identities must never contact public relays.
        }
        guard !towerDiscoveryBusy, case .unlocked(let npub) = identity,
              let sync = catalogSync ?? sync else { return }
        towerDiscoveryBusy = true; towerDiscoveryError = nil
        defer { towerDiscoveryBusy = false }
        do {
            let found = try await sync.discoverTowerIndexes()
            guard identity.npub == npub, isUnlocked else { return }
            discoveredTowers = found
        } catch {
            guard identity.npub == npub else { return }
            towerDiscoveryError = "Couldn't look for NStacks. Try again or enter an address."
        }
    }
    private(set) var identity: IdentityState = .none {
        didSet {
            guard identity != oldValue else { return }
            #if os(macOS) || os(iOS)
            if identity.npub != oldValue.npub { fipsTransport.setUnlocked(false) }
            fipsTransport.setUnlocked(isUnlocked)
            #endif
            if !isUnlocked || identity.npub != oldValue.npub {
                #if os(macOS)
                clearSites()
                #else
                phonePrivateLinks.removeAll()
                nsites.request = nil
                nsites.opening = nil
                for tab in browser.tabs where tab.privateViewer != nil { browser.close(tab) }
                #endif
                cancelFreshCoreConnection()
                cancelPendingTowerSelection()
                chiefOfStaffModels.values.forEach { $0.clearDerivedState() }
                chiefOfStaffModels = [:]
            }
            clearFileNappletForContextLoss()
            clearMacRoutineTarget()
            wikiContextEpoch &+= 1
            // window.nostr follows the identity: locking cancels and refuses every request; removing it forgets sites.
            if identity.npub != oldValue.npub { taskListFilter = ""; browser.accountChanged() }
            browser.setLocked(!isUnlocked)
            if identity == .none, oldValue != .none { browser.reset() }
            if case .unlocked(let npub) = identity, towerDiscoveryAccount != npub {
                towerDiscoveryAccount = npub
                Task { await discoverTowers() }
            } else if identity.npub != oldValue.npub {
                discoveredTowers = []; towerDiscoveryAccount = nil; towerDiscoveryError = nil
            }
        }
    }
    /// Grandparent Chat's per-attempt send guard, shared by the outbox of every workspace runtime. Ambulando has none.
    @ObservationIgnored let outboxGuard: OutboxGuardSlot? = Product.isGrandparentChat ? OutboxGuardSlot(failClosed: true) : nil
    /// The in-app browser (full-screen tabs with `window.nostr`); see `BrowserModel`.
    var dailyMetricsPlacementRevision = 0
    @ObservationIgnored let browser = BrowserModel()
    /// Device-local private NSite installations (see `NSiteInstaller`).
    @ObservationIgnored let nsites = NSiteModel()
    #if os(macOS)
    @ObservationIgnored let publicSites = MacPublicSites()
    #endif
    /// Why an existing identity cannot be opened (sealed while the iPhone is locked, or a damaged file).
    private(set) var vaultProblem: VaultReadProblem?
    private(set) var connection: ConnectionRecord? {
        didSet { if connection != oldValue { taskListFilter = ""; clearFileNappletForContextLoss(); clearMacRoutineTarget(); wikiContextEpoch &+= 1 } }
    }
    private(set) var selectedWorkspaceId: String? {
        didSet { if selectedWorkspaceId != oldValue { taskListFilter = ""; searchPath = nil; chatInboxRoute = nil; clearFileNappletForContextLoss(); clearMacRoutineTarget(); wikiContextEpoch &+= 1 } }
    }

    private func clearMacRoutineTarget() {
        #if os(macOS)
        pendingRoutineTarget = nil
        #else
        phoneRoutineID = nil
        phoneEditRoutine = false
        #endif
    }
    /// Invalidates delayed wiki navigation even when an account/workspace switches away and back during a wait.
    @ObservationIgnored private(set) var wikiContextEpoch = 0 {
        didSet {
            linkRevision &+= 1
            #if os(iOS)
            for tab in browser.tabs where tab.privateViewer != nil { browser.close(tab) }
            #endif
        }
    }
    private(set) var syncStatus = SyncSnapshot() {
        didSet { if oldValue.errors != syncStatus.errors { syncErrors = syncStatus.errors } }
    }
    private var syncErrors: [String: String] = [:]
    /// Invalidates pending link resolutions even after a round trip to the same screen.
    @ObservationIgnored var linkRevision: UInt64 = 0
    var searchPath: [WorkRoute]? { didSet { linkRevision &+= 1 } }
    @ObservationIgnored weak var focusedEditor: MacThreadArtefacts?
    var threadPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }

    var chatPath: [WorkRoute] = [] {
        didSet {
            linkRevision &+= 1
            guard chatPath != oldValue else { return }
            if !restoringPath { pathEdits &+= 1 }
            persistChatPath()
        }
    }
    /// Mac: the New thread composer is open over the current section (a window-filling modal, like the focused thread).
    var composingThread = false
    var threadCreationFromChat = false
    var chatCreatedThread: ThreadFocus?
    /// Inline conversation open inside the Chat section (not persisted; cleared on back, context change or Chat tab reset).
    var chatInboxRoute: ChatRoute? { didSet { linkRevision &+= 1 } }
    /// Mac recovery: keep the saved conversation available without mounting its content during startup.
    /// This is presentation state only; the persisted route and every composer draft remain untouched.
    var restoredThread: ThreadFocus?
    /// Mac: a canvas to open in a window of its own (beside the main window, as the browser is). The main window opens
    /// it and clears this.
    var canvasWindowRequest: CanvasWindowRoute?
    /// The conversation shown in the focused thread view over the current section (see `ThreadFocus`); persisted per
    /// connection and workspace so relaunch reopens it. Sync never sets it.
    var focusedThread: ThreadFocus? {
        didSet {
            if focusedThread != oldValue { threadPath = []; focusedEditor = nil }
            guard focusedThread != oldValue, !restoringPath else { return }
            pathEdits &+= 1
            persistThreadFocus()
        }
    }
    /// Bumped by every context or Chat path change that is not a restore, so a restore that started earlier (a slow
    /// read, a workspace list stored late) never overwrites what the user opened in the meantime.
    @ObservationIgnored private var contextEdits: UInt64 = 0
    @ObservationIgnored private var pathEdits: UInt64 = 0
    /// Context restores applied since launch. Sample-data mode shows it so UI tests can check launch restores once.
    private(set) var contextRestores = 0
    /// The shared Workspace → Scope → Channel context chosen in the sidebar. Chat, tasks, documents and files read and
    /// write inside it; persisted per connection and workspace (see `WorkContext`).
    private(set) var context: WorkContext = .home {
        didSet { if oldValue != context { taskListFilter = "" } }
    }
    // Mac recreates the section view after a deliberate tab switch.
    var taskListFilter = ""
    /// Per-location Unified Deck filters and scroll position, restored when returning from a pushed record or tab switch.
    var deckMemories: [String: DeckViewMemory] = [:]
    /// Set when "View all →" opens the scoped Kanban board in Tasks; consumed once by TasksView.
    var pendingTasksBoard = false
    /// The sidebar drawer (workspace, scopes and channels), reachable from every mode.
    var sidebarOpen = false
    /// Navigation inside each section other than Chat (Chat keeps `chatPath`). Kept while the app runs, so switching
    /// sections returns to the same screen; a workspace switch or a new sidebar choice starts the context-bound ones over.
    var deckPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    /// Boundary id whose Personal Inbox should open its capture sheet once (the sidebar or a shortcut asked for +).
    var personalInboxCaptureRequest: String?
    /// What Deck's root shows on the Mac: the personal Home (globe, or Home in the sidebar) or the Deck dashboard (the
    /// Deck section). Both share `deckPath`, so Back from a record returns to the surface it was opened from.
    var deckSurface: DeckSurface = .home
    var tasksPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    var docsPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    var filesPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    var agentsPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    var contextPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    var toolboxPath: [WorkRoute] = [] { didSet { linkRevision &+= 1 } }
    /// The member's role and permissions in the selected workspace (`GET /me`), for showing management controls.
    var membership: WorkspaceMembership?
    @ObservationIgnored var membershipWorkspaceId: String?
    @ObservationIgnored private(set) var manager: ScopeChannelManager?
    /// The viewer's personal pins in the selected workspace (sidebar "Pinned").
    let pins = LiveQuery<PinsSnapshot>(initial: PinsSnapshot())
    /// The selected workspace's notification inbox state for the toolbar bell (unread count and whether Tower has one).
    let notificationBadge = LiveQuery<NotificationSnapshot>(initial: NotificationSnapshot())
    /// Read, dismiss and archive for notifications; goes through the durable write queue (see `NotificationActions`).
    @ObservationIgnored private(set) var notificationActions: NotificationActions?
    /// Alert enrolment (permission, device token, per-workspace registrations); nil in sample-data mode. See `AppModel+Push`.
    @ObservationIgnored private(set) var pushCoordinator: PushCoordinator?
    var pushStatus: PushStatus?
    /// A notification tap waiting for unlock; ids only, in memory only.
    @ObservationIgnored var pendingPushTap: PendingPushTap?
    /// A freshly fetched notification a tap could not open to a screen (another app's object): shown as a plain card.
    var tapDetail: NotificationItem?
    /// Why a tapped alert opened nothing (unavailable, could not be checked, not this connection); shown over any screen.
    var pushTapOutcome: PushTapOutcome?
    /// Viewer-local board positions by canvas, so returning to a board keeps where it was (never written to Tower).
    @ObservationIgnored var canvasViewports: [String: CanvasViewport] = [:]
    /// Excalidraw board sessions (drafts, saves) shared by the inline and full-screen editors.
    @ObservationIgnored let boards = BoardRegistry()
    /// Goals state per workspace boundary (see `GoalsModel`).
    @ObservationIgnored var goalModels: [String: GoalsModel] = [:]
    /// Chief of Staff assignment and private cohort state per workspace boundary (see `ChiefOfStaffModel`).
    @ObservationIgnored var openingSelfNotes: Set<String> = []
    @ObservationIgnored var chiefOfStaffModels: [String: ChiefOfStaffModel] = [:]
    /// Transient File napplet navigation gate. Never persisted; access/context loss always destroys the host.
    @ObservationIgnored var fileNappletNavigation: ((@escaping () -> Void) -> Bool)?
    @ObservationIgnored var fileNappletNavigationOwner: UUID?
    @ObservationIgnored var fileNappletContextLost: (() -> Void)?
    func clearFileNappletForContextLoss() {
        let cancel = fileNappletContextLost
        fileNappletNavigation = nil; fileNappletNavigationOwner = nil; fileNappletContextLost = nil
        cancel?()
    }
    /// The current section changes on explicit navigation, independently of linked records.
    var mode: AppMode = .deck {
        didSet {
            guard mode != oldValue else { return }
            linkRevision &+= 1
            if lockedView != mode { lockedView = nil }
        }
    }
    /// The section kept on sidebar choices (in memory, cleared when another section opens, as on the web).
    var lockedView: AppMode?
    /// Bumped when a sidebar choice opens Deck; Deck then shows its Inbox card.
    var deckInboxRequests = 0
    var notice: String?
    /// A document whose screen should open straight into Edit (a canvas document's Edit on the Mac).
    var docEditRequest: String?
    /// Set when the app runs on deterministic local sample data (UI automation); never a live Tower.
    private(set) var fixture: FixtureEnvironment?

    /// Public Nostr profiles (names and avatars) for the people of the selected workspace; see `AppModel+People`.
    @ObservationIgnored var profiles: ProfileSync?
    @ObservationIgnored var avatars: AvatarCenter?
    /// Settings › Nostr profiles: public relays and picture hosts may be contacted (on by default, as on the web).
    var publicProfilesEnabled = true
    /// The signed-in person as shown in the profile button and Settings (from the store; nil before it is read).
    let me = LiveQuery<AccountProfile?>(initial: nil)
    /// Members and agents of the selected workspace; a change schedules a profile refresh for them.
    @ObservationIgnored let profilePeople = LiveQuery<[String]>(initial: [])
    @ObservationIgnored var agentLabelRefresh: Task<Void, Never>?
    @ObservationIgnored var lastProfilePeople: [String]?

    @ObservationIgnored private(set) var store: LocalStore?
    @ObservationIgnored private(set) var sync: WorkspaceSync?
    @ObservationIgnored private(set) var outbox: OutboxSender?
    @ObservationIgnored private(set) var writes: WriteSender?
    @ObservationIgnored private(set) var saver: DocumentSaver?
    /// Images and files pasted into chat composers, uploading to workspace storage (see `ComposerUploads`).
    private(set) var transferQueue: TransferQueue?
    private(set) var uploads: ComposerUploads?
    /// Privacy-stripped images and files waiting to upload (Application Support, excluded from backup).
    @ObservationIgnored private(set) var staging: URL?
    /// Downloaded file and attachment content (Caches: the system may purge it; it is re-downloaded on demand).
    @ObservationIgnored private(set) var fileCache: FileCache?
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    #if os(macOS) || os(iOS)
    let fipsTransport = NativeFipsTransport()
    #endif

    #if os(iOS)
    @ObservationIgnored lazy var fipsVPN: IPhoneFipsVPN = {
        let vpn = IPhoneFipsVPN(transport: fipsTransport)
        vpn.onConnect = { [weak self] in self?.startLive() }
        return vpn
    }()
    #endif

    /// Foreground event stream for the selected workspace (stopped in the background and while locked).
    @ObservationIgnored private(set) var liveStream: LiveStream?
    /// System background session for presigned object-store transfers (nil in sample-data mode).
    @ObservationIgnored private(set) var transferBackend: URLSessionTransferBackend?
    @ObservationIgnored private(set) var transfers: BackgroundTransfers?
    @ObservationIgnored private(set) var isActive = false
    /// The user's choice to keep a read-only credential for refresh while locked (persisted; revoked by manual lock).
    private(set) var backgroundRefreshEnabled = false
    /// The read-only credential is loaded right now (enabled and not revoked by a manual lock since the last unlock).
    private(set) var canReadWhileLocked = false
    /// The last revocation could not delete the Keychain item (it stays blocked by the revocation marker).
    private(set) var backgroundRevocationIncomplete = false
    private(set) var lastBackgroundReport: BackgroundRefreshReport?
    private(set) var backgroundScheduleError: String?
    /// First frame → stored channel list on screen, measured once per launch (budget: ≤ 400 ms; signposted).
    private(set) var launchToCachedListMs: Double?
    @ObservationIgnored private var firstFrame: ContinuousClock.Instant?
    @ObservationIgnored private var launchInterval: OSSignpostIntervalState?
    @ObservationIgnored private static let signposter = OSSignposter(subsystem: "studio.otherstuff.ambulando.native", category: "launch")

    func markFirstFrame() {
        guard firstFrame == nil else { return }
        firstFrame = .now
        launchInterval = Self.signposter.beginInterval("launch-to-cached-list")
    }

    func markCachedListShown() {
        guard launchToCachedListMs == nil, let firstFrame else { return }
        let ms = (ContinuousClock.now - firstFrame).milliseconds
        launchToCachedListMs = ms
        if let launchInterval { Self.signposter.endInterval("launch-to-cached-list", launchInterval) }
        // Sample-data mode keeps a short history so device runs can be read back without UI automation.
        if fixture != nil, let store {
            Task {
                let previous = (try? await store.reader.state("fixture.launch-ms")) ?? nil
                let history = ((previous ?? "").split(separator: ",").suffix(9).map(String.init) + [String(format: "%.0f", ms)]).joined(separator: ",")
                try? await store.writer.setState("fixture.launch-ms", history)
            }
        }
    }
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    /// Whether the latest Tower request failed to get a response (timeout, dropped or missing network, gateway error).
    var connectionFailing = false
    @ObservationIgnored let health = ConnectionHealth()
    @ObservationIgnored private(set) var diagnostics: DiagnosticsLog?
    @ObservationIgnored var lastRecoveryTrigger = Date.distantPast
    @ObservationIgnored var probeTask: Task<Void, Never>?
    @ObservationIgnored var healthTask: Task<Void, Never>?
    /// The five probes of a lost connection were used; only a foreground, network-return or Retry trigger starts them again.
    @ObservationIgnored var probesSpent = false
    @ObservationIgnored private var restoringPath = false

    // The catalog owns connection/discovery metadata only. Content is always read from a boundary partition.
    @ObservationIgnored private(set) var catalogStore: LocalStore?
    @ObservationIgnored private var catalogSync: WorkspaceSync?
    @ObservationIgnored var freshCoreConnectionEpoch = 0
    /// Last failed FIPS attempt in Add workspace; kept until a later FIPS attempt succeeds, even after cancelling.
    var addWorkspaceFipsFailure: AddWorkspaceFipsFailure?
    /// Identity and transport for features that sign their own requests (invited onboarding).
    var signingSync: WorkspaceSync? { catalogSync ?? sync }
    @ObservationIgnored private var connectionDiscoveries: [String: WorkspaceSync] = [:]
    @ObservationIgnored private var storePool: WorkspaceStorePool?
    @ObservationIgnored private var sharedEngine: SyncEngine?
    @ObservationIgnored private var workspaceTransport: HTTPTransport?
    @ObservationIgnored private var workspaceProfileSource: ProfileSource?
    @ObservationIgnored private var workspaceEvents: EventStreamTransport?
    @ObservationIgnored private var workspaceCacheRoot: URL?
    private var documentOpeningModes: [String: DocumentOpeningMode] = [:]
    @ObservationIgnored private var preferences: WorkspacePreferences?
    @ObservationIgnored private var activeBoundaryId: String?
    @ObservationIgnored private var sectionMemories: [String: [AppMode: [WorkRoute]]] = [:]
    @ObservationIgnored private var modeMemories: [String: AppMode] = [:]
    /// Catalog observation can activate a workspace before restoreConnectionView. Only that first activation skips
    /// saved navigation; later workspace switches keep the normal in-session restoration behavior.
    @ObservationIgnored private var hasActivatedWorkspaceNavigation = false
    @ObservationIgnored private var catalogGeneration: UInt64 = 0
    @ObservationIgnored private let catalogListings = LiveQuery<[NativeWorkspaceListing]>(initial: [])
    private(set) var workspaceEntries: [EnabledWorkspaceEntry] = []
    var enabledWorkspaceEntries: [EnabledWorkspaceEntry] { workspaceEntries.filter(\.enabled) }
    var selectedWorkspaceBoundary: WorkspaceBoundary? {
        workspaceEntries.first { $0.connection.id == connection?.id && $0.workspace.id == selectedWorkspaceId && $0.enabled }?.boundary
    }
    private var selectedWorkspaceEntry: EnabledWorkspaceEntry? {
        workspaceEntries.first { $0.boundary == selectedWorkspaceBoundary }
    }

    let workspaces = LiveQuery<[WorkspaceRecord]>(initial: [])

    /// "0.1.0 (28)" as sent to Tower with an alert registration (diagnostic only).
    static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    static var dataDirectory: URL {
        ProductionStorage.dataDirectory(applicationSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    }

    #if os(iOS)
    let pushRefreshWindow = PushRefreshWindow()
    #endif

    static let backgroundPreferenceKey = "background.refresh-enabled"

    /// Opens the database and identity off the main actor, then shows cached data immediately. Safe to call from the
    /// scene, a background refresh launch and background URLSession event delivery: the work runs once.
    @ObservationIgnored private var pushOnlyStartup = false

    func start(pushOnly: Bool = false) async {
        if let startTask { await startTask.value; return }
        pushOnlyStartup = pushOnly && !isActive
        let task = Task { await performStart() }
        startTask = task
        await task.value
    }

    /// A start that failed (for example the store could not be opened while the iPhone was locked) is tried again
    /// when the app becomes active or protected data becomes available. Nothing is deleted or recreated to get past it.
    private func retryStartIfFailed() async {
        // Only a failure to open local storage is retried; later steps may already have started system services.
        guard case .failed = phase, store == nil, transfers == nil else { return }
        phase = .starting
        startTask = nil
        await start()
    }

    /// Reads the identity again. A launch while the iPhone was locked could not read the sealed vault or the
    /// trusted-device session; once it is unlocked both are available again and no PIN or import is needed.
    func refreshIdentityAvailability() async {
        guard let sync else { return }
        let state = await sync.identity.refreshAvailability()
        vaultProblem = await sync.identity.vaultProblem
        guard state != identity else { return }
        identity = state
        canReadWhileLocked = await sync.identity.canReadWhileLocked
        if case .unlocked = state {
            refresh(force: false)
            kickOutbox(force: true)
            startLive()
            #if os(iOS)
            catchUpAfterPushDeferral()
            #endif
            resumePendingPushTap()   // an alert tapped while the phone was still locked
        }
    }

    private func performStart() async {
        guard phase == .starting else { return }
        do {
            let fixture = FixtureEnvironment.fromLaunchArguments()
            guard !FixtureEnvironment.requested || fixture != nil else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "Ambulando Test requires local fixtures; production access refused."
                ])
            }
            let directory = fixture?.directory ?? Self.dataDirectory
            #if os(macOS)
            let macVault: MacIdentityVaultStore? = fixture == nil
                ? MacIdentityVaultStore(
                    vaultURL: ProductionStorage.macSecretsVaultURL(directory),
                    bundleIdentifier: Bundle.main.bundleIdentifier ?? "studio.otherstuff.ambulando.mac",
                    vaultSecretService: KeychainServices.named(ProductionStorage.vaultSecretService),
                    sessionService: KeychainServices.named(ProductionStorage.sessionService),
                    backgroundReadService: KeychainServices.named(ProductionStorage.backgroundReadService)
                )
                : nil
            self.macIdentityVault = macVault
            try WorkspaceVaultStorage.bind(macVault?.vault)
            let secrets: VaultSecretStore = fixture?.secrets ?? macVault!.vaultSecrets
            let background: BackgroundCredentialStore = fixture?.backgroundCredentials ?? macVault!.backgroundCredentials
            let session: SessionKeyStore = fixture?.sessionKeys ?? macVault!.sessionKeys
            #else
            let secrets = fixture?.secrets ?? KeychainVaultSecretStore(service: KeychainServices.named(ProductionStorage.vaultSecretService))
            let background = fixture?.backgroundCredentials
                ?? KeychainBackgroundCredentialStore(service: KeychainServices.named(ProductionStorage.backgroundReadService))
            let session = fixture?.sessionKeys ?? KeychainSessionKeyStore(service: KeychainServices.named(ProductionStorage.sessionService))
            #endif
            let (store, identity, macMigrationNotice) = try await Task.detached(priority: .userInitiated) {
                let store = try LocalStore(directory: ProductionStorage.storeDirectory(directory))
                var migrationNotice: String? = nil
                #if os(macOS)
                if let macVault {
                    let identityDir = ProductionStorage.vaultURL(directory).deletingLastPathComponent()
                    let report = macVault.migrateLegacyIfNeeded(identityDirectory: identityDir)
                    if let paused = report.pausedReason {
                        migrationNotice = paused
                    } else if let firstFailure = report.failedSlots.sorted(by: { $0.key < $1.key }).first?.value {
                        migrationNotice = "Local secret vault migration needs attention: \(firstFailure)"
                    }
                }
                #endif
                // Nothing is in flight at launch; an interrupted send is queued again (Tower replays by client_request_id),
                // and an interrupted write is reconciled before it is sent again.
                // Interrupted work is reset only in its migrated boundary partition, never in the legacy source.
                let identity = IdentityService(vaultURL: ProductionStorage.vaultURL(directory), secrets: secrets,
                                               background: background, session: session)
                // Trusted-device session: stays unlocked across relaunch until Lock now / remove / disconnect. The
                // Keychain item opens only while the iPhone is unlocked, so a background launch on a locked device stays
                // locked and can read only with the user-enabled background credential.
                await identity.resumeSession()
                await identity.loadBackgroundRead()
                #if os(macOS)
                if migrationNotice == nil, let macVault {
                    do {
                        try macVault.vault.checkCompatibility()
                        if macVault.vault.isInteractionDenied {
                            migrationNotice = LocalVaultError.keychainLocked.localizedDescription
                        }
                    } catch {
                        migrationNotice = error.localizedDescription
                    }
                }
                #endif
                return (store, identity, migrationNotice)
            }.value
            if let macMigrationNotice, await identity.state != .none, case .locked = await identity.state {
                self.notice = macMigrationNotice
            }
            let diagnostics = DiagnosticsLog(fileURL: directory.appendingPathComponent("Diagnostics", isDirectory: true).appendingPathComponent("connection-log.json"))
            self.diagnostics = diagnostics
            #if os(macOS) || os(iOS)
            let nativeHTTP: any HTTPTransport = Product.isGrandparentChat ? URLSessionTransport() : fipsTransport
            let nativeEvents: any EventStreamTransport = Product.isGrandparentChat ? URLSessionEventStreamTransport() : fipsTransport
            #else
            let nativeHTTP: any HTTPTransport = URLSessionTransport()
            let nativeEvents: any EventStreamTransport = URLSessionEventStreamTransport()
            #endif
            let transport: HTTPTransport = ObservedTransport(fixture?.tower ?? nativeHTTP, health: health, log: diagnostics)
            let engine = SyncEngine(maxConcurrent: 3, reservedForeground: 1)
            await engine.setEventHandler { event in
                let (outcome, note): (String, String) = switch event.kind {
                case .retryScheduled(let attempt, let of, let delayMs): ("retry-scheduled", "attempt \(attempt) of \(of) in \(delayMs)ms")
                case .retriesExhausted: ("gave-up", "automatic retries used up; waiting for foreground, network return or Retry")
                case .recovered(let failures): ("recovered", "after \(failures) failed \(failures == 1 ? "attempt" : "attempts")")
                }
                Task { await diagnostics.record(DiagnosticEntry(kind: "retry", endpoint: DiagnosticsRedactor.family(event.family), outcome: outcome, note: note)) }
            }
            if fixture == nil {
                // Recreated at every launch with the same identifier so iOS can deliver results of earlier transfers.
                let transferDirectory = directory.appendingPathComponent("Transfers", isDirectory: true)
                let backend = URLSessionTransferBackend(directory: transferDirectory)
                let transfers = BackgroundTransfers(directory: transferDirectory, backend: backend)
                await transfers.activate()
                await transfers.recover()
                transferBackend = backend
                self.transfers = transfers
            }
            let sync = WorkspaceSync(store: store, engine: engine, identity: identity, transport: transport, transfers: transfers)
            liveStream = LiveStream(sync: sync, transport: fixture?.events ?? nativeEvents)
            self.store = store
            self.sync = sync
            let staging = directory.appendingPathComponent("Staging", isDirectory: true)
            try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var stagingURL = staging
            try? stagingURL.setResourceValues(excluded)
            self.staging = staging
            self.fileCache = FileCache(root: fixture.map { $0.directory.appendingPathComponent("FileCache", isDirectory: true) }
                ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(ProductionStorage.fileCacheDirectoryName, isDirectory: true))
            self.outbox = OutboxSender(store: store, engine: engine, identity: identity, transport: transport, staging: staging, transfers: transfers,
                                       guardSlot: outboxGuard)
            self.writes = WriteSender(store: store, engine: engine, identity: identity, transport: transport, staging: staging, transfers: transfers,
                                      afterNotificationWrite: { connection, workspaceId in
                // The sync job is the only reader of the inbox: it picks up the item versions Tower produced.
                guard let workspace = try? await store.reader.workspaces(connectionId: connection.id).first(where: { $0.id == workspaceId }) else { return }
                await sync.refreshNotifications(connection, workspace, priority: .background)
            }, afterWikiCreate: { [weak self] connection, item, created in
                // "Create and link": the new page's id goes into its source document before the write is retired.
                try await self?.bindCreatedWikiPage(connection, item, created)
            })
            self.notificationActions = self.writes.map { NotificationActions(store: store, writes: $0) }
            #if os(iOS)
            if fixture == nil {
                // The environment is whatever this build was signed for; a token from one APNs host is refused by the other.
                let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }
                self.pushCoordinator = PushCoordinator(platform: SystemPushPlatform(), registrar: TowerPushRegistrar(transport: transport, signer: identity),
                                                       persistence: PushStatePersistence(store: store), bundleId: Bundle.main.bundleIdentifier ?? "",
                                                       environment: PushEnvironment.resolve(embeddedProfile: profile),
                                                       platformName: UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios",
                                                       appVersion: Self.versionLabel)
            }
            #endif
            self.saver = DocumentSaver(store: store, identity: identity, transport: transport)
            let pasted = ComposerUploadTransfer(engine: engine, identity: identity, transport: transport, transfers: transfers)
            self.uploads = ComposerUploads(store: store, staging: staging) { [weak self] job in
                // Signed by the connection the paste was made in; a different (or no) connection does not upload it.
                guard let connection = await MainActor.run(body: { self?.connection }) else { throw ComposerUploadError.otherConnection }
                return try await pasted.upload(job, connection: connection)
            }
            self.manager = ScopeChannelManager(store: store, identity: identity, transport: transport)
            // Debug test runs on a production store (the upgrade check) pass -AmbulandoNoPublicNetwork: no relay or
            // picture host is contacted.
            #if DEBUG
            let offlineProfiles = ProcessInfo.processInfo.arguments.contains("-AmbulandoNoPublicNetwork")
            #else
            let offlineProfiles = false
            #endif
            let publicProfiles: ProfileSource = offlineProfiles ? UnreachableProfiles() : RelayProfileSource()
            let publicPictures: AvatarTransport = offlineProfiles ? UnreachableProfiles() : URLSessionAvatarTransport()
            let profileSource = fixture?.profileSource ?? publicProfiles
            let avatarTransport = fixture?.avatarTransport ?? publicPictures
            self.profiles = ProfileSync(store: store, engine: engine, source: profileSource)
            self.workspaceProfileSource = profileSource
            let avatarRoot = fixture.map { $0.directory.appendingPathComponent("Avatars", isDirectory: true) }
                ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(ProductionStorage.avatarCacheDirectoryName, isDirectory: true)
            let avatarStore = AvatarStore(directory: avatarRoot, transport: avatarTransport)
            self.avatars = AvatarCenter(store: avatarStore)
            self.publicProfilesEnabled = await ProfileSync.isEnabled(store)
            if !publicProfilesEnabled { await avatarStore.setEnabled(false) }
            self.fixture = fixture
            if let fixture { try await fixture.prepare(identity: identity, sync: sync, store: store) }
            self.identity = await identity.state
            await browser.configure(store: store, signer: { [weak self] in await MainActor.run { self?.sync?.identity } }, locked: !isUnlocked)
            #if os(macOS)
            browser.resolveLocal = { [weak self] url in self?.resolveSite(url) }
            #elseif !GRANDPARENT_CHAT
            browser.resolveLocal = { [weak self] url in self?.resolveInstalledAlias(url) }
            #endif
            browser.samplePage = fixture?.browserSample
            vaultProblem = await identity.vaultProblem
            canReadWhileLocked = await identity.canReadWhileLocked
            backgroundRefreshEnabled = try await store.reader.state(Self.backgroundPreferenceKey) == "on"
            lastBackgroundReport = WorkspaceSync.decodeReport(try await store.reader.state(BackgroundRefreshReport.stateKey))
            let connections = try await store.reader.connections()
            #if os(macOS) || os(iOS)
            fipsTransport.setUnlocked(isUnlocked)
            if isUnlocked { for connection in connections where connection.signerNpub == currentSigner { if let origin = try? TowerOrigin(connection.origin) { fipsTransport.approve(origin) } } }
            #endif
            // Agents and Context are optional sections, off by default as on the web. An install upgraded from builds
            // 7–8 had both in its sidebar, so they stay visible there unless the user turns them off.
            // (Sample-data mode leaves the web default.)
            for key in [AppMode.agentsPreference, AppMode.contextPreference] where fixture == nil && UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(!connections.isEmpty, forKey: key)
            }
            let selected = try await store.reader.state("selected.connection")
            connection = connections.first { $0.id == selected } ?? connections.first
            try await bootstrapWorkspaces(catalog: store, shared: engine, identity: identity, transport: transport,
                                          events: fixture?.events ?? nativeEvents, directory: directory)
            if !pushOnlyStartup { try await restoreConnectionView() }
            statusTask = Task { [weak self] in
                // Sync status changes on every job start/finish; screens get at most 4 updates a second, and only
                // real changes (Observation would otherwise invalidate every reader on each assignment).
                for await _ in await engine.statusStream() {
                    guard let self else { return }
                    let boundary = self.selectedWorkspaceBoundary
                    var snapshot = await self.selectedWorkspaceEntry?.runtime?.engine.snapshot ?? SyncSnapshot()
                    if let connection = self.connection, let discovery = self.connectionDiscoveries[connection.id] {
                        let metadata = await discovery.engine.snapshot
                        snapshot.running.formUnion(metadata.running); snapshot.queued.formUnion(metadata.queued)
                        snapshot.scheduled.formUnion(metadata.scheduled); snapshot.retrying.formUnion(metadata.retrying)
                        snapshot.connectionFailures.formUnion(metadata.connectionFailures)
                        snapshot.errors.merge(metadata.errors, uniquingKeysWith: { a, _ in a })
                    }
                    guard boundary == self.selectedWorkspaceBoundary else { continue }
                    if snapshot != self.syncStatus { self.syncStatus = snapshot }
                    if !snapshot.connectionFailures.isEmpty { self.startProbes() }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            watchHealth()
            watchNetwork()
            observeProtectedData()
            phase = .ready
            if !pushOnlyStartup { reconcilePush() }
            #if AMBULANDO_TEST
            if let fixture {
                let readiness = "ready: sample transport; credential stores: \(type(of: fixture.secrets)), \(type(of: fixture.backgroundCredentials)), \(type(of: fixture.sessionKeys)); no Keychain"
                try readiness.write(to: fixture.directory.appendingPathComponent("test-readiness.txt"), atomically: true, encoding: .utf8)
            }
            #endif
            if canRead, !pushOnlyStartup { refresh(force: false); kickOutbox() }
            if isActive { startLive() }
            if let fixture { fixture.startLiveIfRequested(); fixture.startAgentActivityIfRequested(); await fixture.simulateBackgroundRefreshIfRequested(self) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// A cold push initializes the sync owner without launching view-driven work. Restore UI only on activation.
    private func restoreConnectionView() async throws {
        guard let catalogStore else { return }
        let savedConnection = try await catalogStore.reader.state("selected.connection")
        var target: EnabledWorkspaceEntry?
        if let savedConnection {
            let savedWorkspace = try await catalogStore.reader.state("selected.workspace:\(savedConnection)")
            target = enabledWorkspaceEntries.first { $0.connection.id == savedConnection && $0.workspace.id == savedWorkspace }
        }
        if let target = target ?? enabledWorkspaceEntries.first { await activateWorkspace(target, restoreSavedNavigation: false) }
        else { clearWorkspaceContent() }
    }

    /// Network return is a retry trigger for unsent messages (the outbox also retries on its own backoff).
    private func watchNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, !self.pushOnlyStartup else { return }
                self.kickOutbox(force: true)
                #if os(iOS)
                self.catchUpAfterPushDeferral()
                #endif
                self.recoverConnection(reason: "network-return")
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "studio.otherstuff.ambulando.native.path", qos: .utility))
    }

    private func observeWorkspaces(_ connection: ConnectionRecord) {
        guard let store = catalogStore ?? store else { return }
        let id = connection.id
        workspaceListGeneration &+= 1
        let generation = workspaceListGeneration
        workspaces.onLoad = { [weak self] listed in self?.workspacesDidLoad(listed, connectionId: id, generation: generation) }
        workspaces.start(store: store, matches: { $0.table == .workspaces }) { try await store.reader.workspaces(connectionId: id) }
    }

    /// Bumped when the observed workspace list is replaced or stopped, so a late list for an earlier connection is ignored.
    @ObservationIgnored private var workspaceListGeneration: UInt64 = 0

    /// The workspace list was stored (first discovery after connecting, every refresh, a workspace removed or access
    /// lost). Keeps a listed workspace shown and its sidebar reading; the same list stored again changes nothing.
    private func workspacesDidLoad(_ listed: [WorkspaceRecord], connectionId: String, generation: UInt64) {
        guard let store, connection?.id == connectionId, generation == workspaceListGeneration else { return }
        reconcilePush(workspaces: listed)
        if catalogStore != nil { return }
        guard listed.isEmpty else {
            applyWorkspaceChange(listed: listed, listComplete: true)
            return
        }
        // Empty: "not loaded yet" (keep showing saved data) unless Tower's answer was stored and really was empty.
        Task {
            let complete = ((try? await store.reader.state(WorkspaceSelection.listedKey(connectionId))) ?? nil) != nil
            guard connection?.id == connectionId, generation == workspaceListGeneration, workspaces.value.isEmpty else { return }
            applyWorkspaceChange(listed: [], listComplete: complete)
        }
    }

    private func applyWorkspaceChange(listed: [WorkspaceRecord], listComplete: Bool) {
        guard let connection else { return }
        switch WorkspaceSelection.change(selected: selectedWorkspaceId, navigationFor: navigationWorkspaceId, listed: listed, listComplete: listComplete) {
        case .none:
            return
        case .show(let id):
            showWorkspace(id, persist: false)
        case .startNavigation(let id):
            navigationWorkspaceId = id
            Task {
                await restoreContext()
                await restoreChatPath()
            }
            if let sync, canRead, let workspace = listed.first(where: { $0.id == id }) {
                Task { await sync.refreshWorkspace(connection, workspace, priority: .visible) }
            }
            startLive()
        case .clear:
            // Tower lists no workspace for this identity any more; nothing read for the old one stays on screen.
            selectedWorkspaceId = nil
            navigationWorkspaceId = nil
            navigation.stop()
            pins.stop()
            notificationBadge.stop()
            context = .home
            restoringPath = true; chatPath = []; focusedThread = nil; restoredThread = nil; restoringPath = false
            resetSectionPaths()
            membership = nil; membershipWorkspaceId = nil
            canvasViewports = [:]
            Task { await liveStream?.stop() }
        }
    }

    var selectedWorkspace: WorkspaceRecord? {
        if catalogStore != nil { return selectedWorkspaceEntry?.workspace }
        return workspaces.value.first { $0.id == selectedWorkspaceId } ?? workspaces.value.first
    }

    // MARK: Identity

    func importIdentity(nsec: String, pin: String) async {
        guard let sync else { return }
        // With a Tower connection on this iPhone only that connection's identity can be imported (never a replacement).
        do { identity = try await sync.identity.importIdentity(nsec: nsec, pin: pin, requiredNpub: connection?.signerNpub); notice = nil }
        catch { notice = error.localizedDescription }
    }

    /// Stores the backed-up key in the vault. On any failure the pending key stays in memory and nothing else starts.
    func commitNewIdentity(pin: String) async -> Bool {
        guard let sync, canCreateIdentity else { return false }
        do {
            identity = try await sync.identity.commitNewIdentity(pin: pin, requiredNpub: connection?.signerNpub)
            notice = nil
            return true
        } catch { notice = error.localizedDescription; return false }
    }

    func importIdentityBackup(ncryptsec: String, password: String, pin: String) async -> Bool {
        guard let sync, canImportBackup else { return false }
        do {
            identity = try await sync.identity.importBackup(ncryptsec: ncryptsec, password: password, pin: pin, requiredNpub: connection?.signerNpub)
            notice = nil
            return true
        } catch { notice = error.localizedDescription; return false }
    }

    func unlock(pin: String) async {
        guard let sync else { return }
        do {
            #if os(macOS)
            if let macVault = macIdentityVault {
                try macVault.vault.checkCompatibility()
                try await Task.detached(priority: .userInitiated) {
                    try macVault.vault.retryPersonalUnlock()
                }.value
                macVault.vault.resetMigrationCircuitBreaker()
                if macVault.vault.signingStatus().isReady,
                   (!macVault.vault.isMigrationComplete()
                    || (macVault.vault.storedBackend() == .loginKeychain && macVault.vault.signingStatus().isDataProtectionReady)) {
                    let identityDir = ProductionStorage.vaultURL(fixture?.directory ?? Self.dataDirectory).deletingLastPathComponent()
                    await Task.detached(priority: .userInitiated) {
                        _ = macVault.migrateLegacyIfNeeded(identityDirectory: identityDir)
                    }.value
                }
            }
            #endif
            identity = try await sync.identity.unlock(pin: pin)
            #if os(macOS) || os(iOS)
            fipsTransport.setUnlocked(true)
            for connection in try await (catalogStore ?? store)?.reader.connections() ?? [] where connection.signerNpub == currentSigner {
                if let origin = try? TowerOrigin(connection.origin) { fipsTransport.approve(origin) }
            }
            #endif
            notice = nil
            // A manual lock revoked the read-only credential; it is provisioned again only if the user enabled it.
            if backgroundRefreshEnabled { await provisionBackgroundRead() }
            canReadWhileLocked = await sync.identity.canReadWhileLocked
            refresh(force: false)
            kickOutbox(force: true)   // messages written while locked are signed only now
            startLive()
            reconcilePush()
            resumePendingPushTap()
            #if os(iOS)
            catchUpAfterPushDeferral()
            #endif
        } catch { notice = error.localizedDescription }
    }

    func lock() async {
        #if os(macOS) || os(iOS)
        fipsTransport.setUnlocked(false)
        #endif
        #if os(iOS)
        pushRefreshWindow.cancel()
        #endif
        guard let sync else { return }
        await pauseAllWorkspaces()
        await sharedEngine?.cancelAll()
        await liveStream?.stop()
        await sync.engine.cancelAll()
        await saver?.forgetAll()
        identity = await sync.identity.lock()   // also revokes the background credential (fail-closed marker + Keychain delete)
        #if os(macOS)
        macIdentityVault?.vault.clearCachedWrappingKey()
        #endif
        canReadWhileLocked = await sync.identity.canReadWhileLocked
        backgroundRevocationIncomplete = await sync.identity.revocationIncomplete
        boards.lock(canReadWhileLocked: canReadWhileLocked)
        deckMemories = [:]
    }

    /// Removes only this app's sealed identity and cancels sync. Cached workspace data stays until disconnect.
    func removeIdentity() async {
        #if os(macOS) || os(iOS)
        fipsTransport.setUnlocked(false)
        #endif
        #if os(iOS)
        pushRefreshWindow.cancel()
        #endif
        guard let sync else { return }
        await unbindPush()   // withdraw alerts while the signer still exists; a revocation that cannot be sent waits or expires with its lease
        await pauseAllWorkspaces()
        await sharedEngine?.cancelAll()
        await liveStream?.stop()
        await sync.engine.cancelAll()
        do { identity = try await sync.identity.remove() } catch { notice = error.localizedDescription }
        canReadWhileLocked = false
        boards.lock(canReadWhileLocked: false)
        await setBackgroundPreference(false)
    }

    // MARK: Connection

    func connectWorkspaceQr(_ envelope: String, mode: String) async throws {
        guard let sync = catalogSync ?? sync, let catalog = catalogStore ?? store, isUnlocked, let signer = currentSigner else { throw IdentityError.locked }
        let qr = try WorkspaceConnection.parse(envelope)
        let origin = try qr.origin(mode: mode)
        #if os(macOS) || os(iOS)
        fipsTransport.approve(origin)
        #endif
        let pinned = try await catalog.reader.connections().filter { $0.origin == origin.description }
        guard !pinned.contains(where: { $0.towerNpub != nil && $0.towerNpub != qr.service_npub }) else { throw AddWorkspaceError.serverIdentityDiffers(AddWorkspaceCopy.serverName(origin: origin.description)) }
        for connection in pinned where connection.signerNpub == signer {
            for workspace in try await catalog.reader.workspaces(connectionId: connection.id) where workspace.id == qr.workspace_id {
                let raw = try JSONSerialization.jsonObject(with: workspace.raw) as? [String: Any]
                let identity = raw?["identity"] as? [String: Any]
                if let authority = identity?["workspace_service_npub"] as? String, authority != qr.workspace_service_npub { throw TowerError.descriptor("this workspace code names a different workspace owner than the one already saved") }
            }
        }
        let api = TowerAPI(client: TowerClient(origin: origin, transport: sync.transport, signer: sync.identity))
        let workspace = try await api.connectionWorkspace(qr)
        let descriptor = try await sync.checkDescriptor(origin: origin)
        guard descriptor.stack?.tower_npub == qr.service_npub else { throw TowerError.descriptor("the server identity does not match this connection code") }
        guard currentSigner == signer, isUnlocked else { throw IdentityError.locked }
        if preferences == nil { preferences = WorkspacePreferences() }
        let connection = try await catalog.writer.saveConnection(ConnectionRecord(origin: origin, signerNpub: signer, towerNpub: qr.service_npub))
        let existing = try await catalog.reader.workspaces(connectionId: connection.id)
        try await catalog.writer.replaceWorkspaces(connectionId: connection.id,
            existing.filter { $0.id != workspace.id || $0.appNpub != workspace.appNpub } + [workspace])
        try await applyWorkspaceListings(try await readWorkspaceListings(catalog))
        guard let entry = workspaceEntries.first(where: { $0.connection.id == connection.id && $0.workspace.id == workspace.id && $0.workspace.appNpub == workspace.appNpub }) else { throw TowerError.malformed("selected workspace") }
        selectWorkspaceEntry(entry)
    }

    func checkDescriptor(_ origin: String) async throws -> NStackDescriptor {
        guard let sync, isUnlocked else { throw IdentityError.locked }
        let selected = try TowerOrigin(origin)
        #if os(macOS) || os(iOS)
        fipsTransport.approve(selected)
        #endif
        return try await sync.checkDescriptor(origin: selected)
    }

    func connectDiscoveredTower(_ origin: String) async {
        guard let sync = catalogSync ?? sync, isUnlocked, let account = currentSigner,
              let canonical = try? TowerOrigin(origin).description else {
            notice = "Unlock your identity, then enter an NStack address without a path."; return
        }
        #if os(macOS) || os(iOS)
        if let selected = try? TowerOrigin(canonical) { fipsTransport.approve(selected) }
        #endif
        pendingTowerEpoch += 1
        let epoch = pendingTowerEpoch
        pendingTowerWorkspaceChoice = canonical
        pendingTowerConnection = nil
        if preferences == nil { preferences = WorkspacePreferences() }
        do {
            let record = try await sync.connect(origin:try TowerOrigin(canonical))
            guard pendingTowerEpoch == epoch, currentSigner == account, isUnlocked else { return }
            pendingTowerConnection = record
            // Keep the active connection and its durable choice intact until a workspace is explicitly chosen.
            await refreshPendingTowerWorkspaces()
            if pendingTowerEpoch == epoch { notice = nil }
        } catch {
            guard pendingTowerEpoch == epoch, currentSigner == account else { return }
            notice = error.localizedDescription
            pendingTowerWorkspaceChoice = nil
            pendingTowerConnection = nil
        }
    }

    func cancelPendingTowerSelection() {
        pendingTowerEpoch += 1
        pendingTowerWorkspaceChoice = nil
        pendingTowerConnection = nil
    }

    func refreshPendingTowerWorkspaces() async {
        guard isUnlocked, let record = pendingTowerConnection,
              pendingTowerWorkspaceChoice == record.origin, record.signerNpub == currentSigner,
              let discovery = connectionDiscovery(record) else { return }
        await discovery.discover(record,priority:.visible,force:true)
    }

    func choosePendingWorkspace(_ entry: EnabledWorkspaceEntry) {
        guard isUnlocked, let record = pendingTowerConnection,
              record.signerNpub == currentSigner, pendingTowerWorkspaceChoice == record.origin,
              entry.connection.id == record.id,
              workspaceEntries.contains(where:{ $0.id == entry.id && $0.boundary == entry.boundary }) else { return }
        selectWorkspaceEntry(entry)
    }

    /// Creates a fresh sync-encrypted workspace on the server being added (optional; legacy workspaces are untouched),
    /// then refreshes the workspace list so it can be chosen like any other. The key is generated and kept on this device;
    /// NStack stores only a NIP-44 wrap and neutral structural names.
    func issuePrivateInvite(_ workspace: WorkspaceRecord, connection record: ConnectionRecord) async throws -> String {
        guard isUnlocked, connection?.id == record.id, selectedWorkspaceId == workspace.id,
              currentSigner == record.signerNpub, let identity = catalogSync?.identity,
              let transport = workspaceTransport else { throw IdentityError.signerMismatch }
        let client = TowerClient(origin: try TowerOrigin(record.origin), transport: transport, signer: identity)
        let invite = try await SyncInvite.issue(client: client, workspaceId: workspace.id, appNpub: workspace.appNpub,
                                                identity: identity, signerNpub: record.signerNpub)
        guard isUnlocked, currentSigner == record.signerNpub, selectedWorkspaceId == workspace.id,
              connection?.id == record.id else { throw IdentityError.signerMismatch }
        return try PrivateWorkspaceInvite(origin: record.origin, app: workspace.appNpub, workspace: workspace.id,
                                          id: invite.inviteId, secret: invite.secret).code()
    }

    func createEncryptedWorkspace(origin: TowerOrigin, account: String, invitation: PrivateWorkspaceInvite? = nil) async throws -> String {
        guard isUnlocked, currentSigner == account, let record = pendingTowerConnection,
              record.origin == origin.description, record.signerNpub == account,
              pendingTowerWorkspaceChoice == record.origin, let discovery = connectionDiscovery(record),
              let identity = catalogSync?.identity, let transport = workspaceTransport else { throw IdentityError.signerMismatch }
        let client = TowerClient(origin: origin, transport: transport, signer: identity)
        if let invitation {
            guard invitation.origin == origin.description else { throw IdentityError.signerMismatch }
            let value = SyncInvite.Invitation(workspaceId: invitation.workspace, inviteId: invitation.id, secret: invitation.secret)
            try await SyncInvite.redeem(value, client: client, appNpub: invitation.app, identity: identity, signerNpub: account)
            await discovery.discover(record, priority: .visible, force: true, includeTyped: true)
            return invitation.workspace
        }
        let created = try await SyncEncryptionAdmin.createWorkspace(client: client, appNpub: nil, identity: identity, signerNpub: account)
        await discovery.discover(record, priority: .visible, force: true, includeTyped: true)
        return created.workspaceId
    }

    func connect(_ origin: String) async {
        guard let sync = catalogSync ?? sync, let store = catalogStore ?? store else { return }
        do {
            let record = try await sync.connect(origin: try TowerOrigin(origin))
            try await store.writer.setState("selected.connection", record.id)
            connection = record
            if let discovery = connectionDiscovery(record) { await discovery.discover(record, priority: .visible, force: true) }
            notice = nil
        } catch { notice = error.localizedDescription }
    }

    func unsentCount() async -> Int {
        guard let store, let connection else { return 0 }
        return (try? await store.reader.outboxCount(connectionId: connection.id)) ?? 0
    }

    func disconnect() async {
        #if os(macOS)
        clearSites()
        #endif
        #if os(macOS) || os(iOS)
        fipsTransport.revoke(connection?.origin)
        #endif
        guard let connection, let catalogStore else { return }
        let removed = workspaceEntries.filter { $0.connection.id == connection.id }
        for entry in removed {
            entry.enabled = false; entry.runtime?.writeActivity.pause(); entry.runtime?.activity.pause()
        }
        do {
            for entry in removed {
                await entry.runtime?.pause()
                entry.query.stop()
                entry.runtime?.fileCache.purge(workspaceId: entry.workspace.id)
                try await entry.runtime?.store.writer.removeConnection(id: connection.id)
                preferences?.enabled.removeAll { $0 == entry.id }
            }
            try await storePool?.remove(connection: connection)
            try await catalogStore.writer.removeConnection(id: connection.id)
            workspaceEntries.removeAll { $0.connection.id == connection.id }
            await persistWorkspacePreferences()
            boards.removeAll(deletingDraftsOf: connection.id)
            goalModels = [:]
            deckMemories = [:]
            chiefOfStaffModels.values.forEach { $0.clearDerivedState() }
            chiefOfStaffModels = [:]
            clearWorkspaceContent()
            if let next = enabledWorkspaceEntries.first { await activateWorkspace(next) }
            else {
                self.connection = nil
                self.sync = catalogSync; self.store = catalogStore
                try await catalogStore.writer.setState("selected.connection", nil)
            }
        } catch { notice = error.localizedDescription }
    }

    /// The user chose a workspace in the switcher; the choice is remembered for this connection.
    func selectWorkspace(_ id: String) {
        guard let entry = workspaceEntries.first(where: { $0.connection.id == connection?.id && $0.workspace.id == id }) else { return }
        selectWorkspaceEntry(entry)
    }

    private func selectWorkspaceEntry(_ entry: EnabledWorkspaceEntry) {
        if !entry.enabled { setWorkspaceEnabled(entry, true) }
        openWorkspace(entry)
        cancelPendingTowerSelection()
        Task { await announceWorkspace(entry) }
    }

    private func indexPendingKey(_ entry: EnabledWorkspaceEntry) -> String {
        "workspace.index.pending." + WorkspaceBoundary.digest([entry.connection.signerNpub, entry.connection.origin, entry.workspace.appNpub, entry.workspace.id])
    }
    private func announceWorkspace(_ entry: EnabledWorkspaceEntry) async {
        guard !Product.isGrandparentChat else { return }
        if fixture != nil {
            workspaceIndexPending = false
            workspaceIndexMessage = "Sample mode: public relay publication is disabled."
            return
        }
        guard let sync = catalogSync ?? sync else { return }
        let account = currentSigner
        let pendingKey = indexPendingKey(entry)
        try? await catalogStore?.writer.setState(pendingKey, "1")
        workspaceIndexPending = true
        workspaceIndexMessage = "Publishing encrypted Tower recovery index…"
        do {
            try await sync.publishWorkspaceIndex(connection:entry.connection,workspace:entry.workspace)
            try? await catalogStore?.writer.setState(pendingKey, nil)
            guard currentSigner == account, connection?.id == entry.connection.id, selectedWorkspaceId == entry.workspace.id else { return }
            workspaceIndexPending = false
            workspaceIndexMessage = "Tower recovery index published and read back."
        } catch {
            guard currentSigner == account, connection?.id == entry.connection.id, selectedWorkspaceId == entry.workspace.id else { return }
            workspaceIndexMessage = "Recovery index pending. Your connection is retained; retry when online."
        }
    }
    func retryWorkspaceIndex() {
        guard let entry = workspaceEntries.first(where: { $0.connection.id == connection?.id && $0.workspace.id == selectedWorkspaceId }) else { return }
        Task { await announceWorkspace(entry) }
    }

    /// Switches every mode to `id`, starting at Home. `persist` is false for a default the user did not choose.
    private func showWorkspace(_ id: String, persist: Bool) {
        guard let store, let connection else { return }
        selectedWorkspaceId = id
        restoringPath = true; chatPath = []; focusedThread = nil; restoredThread = nil; restoringPath = false
        context = .home
        navigation.stop()
        pins.stop()
        notificationBadge.stop()
        stopPeople()
        navigationWorkspaceId = id
        canvasViewports = [:]
        resetSectionPaths()
        membership = nil; membershipWorkspaceId = nil
        Task {
            if persist { try? await store.writer.setState("selected.workspace:\(connection.id)", id) }
            await restoreContext()
            await restoreChatPath()
        }
        if let workspace = workspaces.value.first(where: { $0.id == id }), let sync, canRead {
            Task { await sync.refreshWorkspace(connection, workspace, priority: .visible) }
        }
        startLive()
    }

    /// Foreground refresh. `force` bypasses failure backoff (explicit pull-to-refresh).
    func refresh(force: Bool) {
        guard canRead, catalogSync != nil else { return }
        Task {
            let connections = (try? await catalogStore?.reader.connections()) ?? []
            for connection in connections where connection.signerNpub == currentSigner && enabledWorkspaceEntries.contains(where: { $0.connection.id == connection.id }) {
                // Discovery is metadata-only; it never schedules content for a paused workspace.
                if let discovery = connectionDiscovery(connection) {
                    await discovery.engine.resume()
                    if isUnlocked, fixture == nil {
                        Task.detached(priority:.background) {
                            do {
                                try await discovery.identity.requireSigner(npub:connection.signerNpub)
                                let apps = try PersonalAppStore(connection:connection,sync:discovery)
                                _ = try await apps.refresh()
                            } catch {
                                // The durable snapshot and pending operation remain available for the next refresh.
                            }
                        }
                    }
                    await discovery.discover(connection, priority: force ? .visible : .background, force: force)
                }
            }
            for entry in enabledWorkspaceEntries {
                Task { @MainActor in
                await resumeWorkspace(entry, force: force)
                guard let runtime = entry.runtime else { return }
                await runtime.sync.refreshWorkspace(entry.connection, entry.workspace, priority: .background, force: force)
                #if !GRANDPARENT_CHAT
                refreshPrivateSites(entry)
                #endif
                await runtime.sync.refreshPins(entry.connection, entry.workspace, priority: .background, force: force)
                await runtime.sync.refreshNotifications(entry.connection, entry.workspace, priority: .background, force: force)
                await runtime.sync.refreshInbox(entry.connection, entry.workspace, priority: .background, force: force)
                if force { await runtime.sync.catchUpEvents(entry.connection, entry.workspace, priority: .visible, force: true) }
                }
            }
        }
    }

    /// Reads can be signed: unlocked, or the user-enabled read-only credential is loaded.
    var canRead: Bool { isUnlocked || canReadWhileLocked }

    // MARK: Lifecycle

    /// Scene became active: resume live updates and retry anything unsent.
    func sceneDidBecomeActive() {
        #if os(iOS)
        if !Product.isGrandparentChat { Task { await fipsVPN.refresh() } }
        #endif
        isActive = true
        Task {
            await retryStartIfFailed()
            if pushOnlyStartup {
                pushOnlyStartup = false
                try? await restoreConnectionView()
            }
            await refreshIdentityAvailability()
            refresh(force: false)
            kickOutbox()
            startLive()
            #if os(iOS)
            catchUpAfterPushDeferral()
            #endif
            recoverConnection(reason: "foreground")
            reconcilePush()
        }
    }

    /// iOS made files with complete protection readable again (the iPhone was unlocked) while this process kept running.
    private func observeProtectedData() {
        #if os(iOS)
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                await self?.retryStartIfFailed()
                await self?.refreshIdentityAvailability()
            }
        }
        #endif
    }

    /// Scene went to the background: close the stream (iOS would suspend it anyway), give unsent work the short
    /// finishing time iOS grants, and ask for the next opportunistic refresh.
    func sceneDidEnterBackground() {
        isActive = false
        probeTask?.cancel(); probeTask = nil
        Task { for entry in workspaceEntries { await entry.runtime?.stopForeground() } }
        scheduleBackgroundRefresh()
        finishPendingWorkInBackground()
    }

    func startLive() {
        guard isActive, canRead else { return }
        Task {
            for entry in enabledWorkspaceEntries {
                Task { @MainActor in
                await resumeWorkspace(entry)
                guard isActive, entry.enabled, let runtime = entry.runtime, runtime.activity.isEnabled else { return }
                if runtime.coreRuntime == nil { await runtime.stream.start(entry.connection, entry.workspace) }
                else { runtime.startCorePolling() }
                }
            }
        }
    }

    /// The selected workspace, from the observed list or (before it has loaded) from the store.
    func resolvedWorkspace() async -> WorkspaceRecord? {
        if let selectedWorkspace { return selectedWorkspace }
        guard let store, let connection, let stored = try? await store.reader.workspaces(connectionId: connection.id) else { return nil }
        return stored.first { $0.id == selectedWorkspaceId } ?? stored.first
    }

    /// Requests a `BGAppRefreshTask` no earlier than 15 minutes from now. iOS decides whether and when it runs.
    func scheduleBackgroundRefresh() {
        #if os(iOS)
        guard fixture == nil else { return }
        let request = BGAppRefreshTaskRequest(identifier: Product.refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try BGTaskScheduler.shared.submit(request); backgroundScheduleError = nil }
        catch { backgroundScheduleError = (error as NSError).localizedDescription + " (\((error as NSError).domain) \((error as NSError).code))" }
        #endif
    }

    /// Runs the shared sync pipeline once for a background window (also used by the sample-data simulation).
    func runBackgroundRefresh(budget: Duration) async -> BackgroundRefreshReport {
        let started = Date()
        var report = BackgroundRefreshReport(result: canRead ? .completed : .skippedLocked, startedAt: started, finishedAt: started)
        guard canRead, let sharedEngine else { return report }
        // Rotate the starting boundary across OS windows; every enabled account gets a fair turn after expiry.
        let entries = enabledWorkspaceEntries
        guard !entries.isEmpty else { report.result = .skippedNoConnection; return report }
        let indexKey = "native.background-next-boundary"
        let offset = Int((try? await catalogStore?.reader.state(indexKey)) ?? "0") ?? 0
        let ordered = Array(entries.dropFirst(offset % entries.count)) + Array(entries.prefix(offset % entries.count))
        try? await catalogStore?.writer.setState(indexKey, String((offset + 1) % entries.count))
        let targets = Array(ordered.prefix(WorkspaceSync.backgroundWorkspaceLimit))
        report.workspaces = targets.count
        let workers = targets.map { entry in
            Task { @MainActor in
                await self.resumeWorkspace(entry)
                guard !Task.isCancelled, entry.enabled, let runtime = entry.runtime, runtime.activity.isEnabled else { return }
                await runtime.sync.catchUpEvents(entry.connection, entry.workspace, pages: WorkspaceSync.backgroundPageBudget, priority: .background)
                await runtime.sync.refreshInbox(entry.connection, entry.workspace, priority: .background)
                if self.isUnlocked, runtime.accessValidated {
                    await runtime.outbox.kick(entry.connection)
                    await runtime.writes.kick(entry.connection)
                    await runtime.personalInbox?.kickIfNeeded()
                }
            }
        }
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for worker in workers { await worker.value }
                await sharedEngine.waitUntilIdle()
                return !Task.isCancelled
            }
            group.addTask { try? await Task.sleep(for: budget); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            if !first {
                for worker in workers { worker.cancel() }
                await sharedEngine.cancelAll()
                for entry in targets { entry.runtime?.starting?.cancel() }
            }
            return first && !Task.isCancelled
        }
        report.result = completed ? .completed : .expired
        report.sentPending = isUnlocked && targets.contains { $0.runtime?.validated == true }
        report.finishedAt = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(report) {
            try? await catalogStore?.writer.setState(BackgroundRefreshReport.stateKey, String(decoding: data, as: UTF8.self))
        }
        lastBackgroundReport = report
        return report
    }

    /// Unsent messages and changes get the finishing time iOS allows after leaving the foreground (about 30 s).
    private func finishPendingWorkInBackground() {
        #if os(iOS)
        guard let sync, isUnlocked else { return }
        let application = UIApplication.shared
        var identifier = UIBackgroundTaskIdentifier.invalid
        let work = Task { @MainActor in
            kickOutbox()
            await sync.engine.waitUntilIdle()
            if identifier != .invalid { application.endBackgroundTask(identifier); identifier = .invalid }
        }
        identifier = application.beginBackgroundTask(withName: "ambulando.finish-sends") {
            work.cancel()
            Task { await self.sharedEngine?.cancelAll() }
            if identifier != .invalid { application.endBackgroundTask(identifier); identifier = .invalid }
        }
        #endif
    }

    // MARK: Background refresh preference

    /// Turns "refresh while locked" on (requires the unlocked identity) or off.
    func setBackgroundRefresh(_ enabled: Bool) async {
        guard let sync else { return }
        if enabled {
            guard isUnlocked else { notice = IdentityError.locked.errorDescription; return }
            await setBackgroundPreference(true)
            await provisionBackgroundRead()
        } else {
            do { try await sync.identity.disableBackgroundRead() } catch { notice = error.localizedDescription }
            await setBackgroundPreference(false)
        }
        canReadWhileLocked = await sync.identity.canReadWhileLocked
        backgroundRevocationIncomplete = await sync.identity.revocationIncomplete
    }

    private func setBackgroundPreference(_ on: Bool) async {
        backgroundRefreshEnabled = on
        try? await (catalogStore ?? store)?.writer.setState(Self.backgroundPreferenceKey, on ? "on" : nil)
    }

    private func provisionBackgroundRead() async {
        guard let sync, let connection, let origin = try? TowerOrigin(connection.origin) else { return }
        do { try await sync.identity.enableBackgroundRead(origin: origin, workspaceIds: workspaces.value.map(\.id)) }
        catch { notice = error.localizedDescription }
    }

    func liveStatus() async -> LiveStatus? {
        guard let sync, let workspace = await resolvedWorkspace() else { return nil }
        return await sync.live.feed(workspace.id).status
    }

    var lastSyncError: String? { syncStatus.errors.sorted { $0.key < $1.key }.first?.value }

    // MARK: Chat

    /// Resumes everything waiting to be sent: chat messages and other writes.
    func kickOutbox(force: Bool = false) {
        guard isUnlocked else { return }
        Task {
            for entry in enabledWorkspaceEntries {
                Task { @MainActor in
                await resumeWorkspace(entry, force: force)
                guard entry.enabled, let runtime = entry.runtime, runtime.accessValidated else { return }
                await runtime.outbox.kick(entry.connection, force: force)
                await runtime.writes.kick(entry.connection, force: force)
                await runtime.personalInbox?.kickIfNeeded(force: force)
                }
            }
        }
    }

    // MARK: Tasks, documents, files, inbox

    var isUnlocked: Bool { if case .unlocked = identity { true } else { false } }

    func withWorkspace(_ workspace: WorkspaceRecord, _ body: @escaping @Sendable (WorkspaceSync, ConnectionRecord) async -> Void) {
        guard let sync, let connection, canRead, workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return }
        Task { await body(sync, connection) }
    }

    func openTasks(_ workspace: WorkspaceRecord, scopeId: String?, channelId: String? = nil, reuseRecent: Bool = false, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshTasks(c, workspace, scopeId: scopeId, channelId: channelId, reuseRecent: reuseRecent, priority: .visible, force: force) }
    }

    func openTask(_ taskId: String, in workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in
            await sync.refreshTask(c, workspace, taskId: taskId, force: force)
            await sync.refreshTaskRelationships(c, workspace, taskId: taskId, force: force)
        }
    }

    func openDocs(_ workspace: WorkspaceRecord, scopeId: String?, channelId: String? = nil, reuseRecent: Bool = false, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshDocs(c, workspace, scopeId: scopeId, channelId: channelId, reuseRecent: reuseRecent, priority: .visible, force: force) }
    }

    func openDoc(_ docId: String, in workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshDoc(c, workspace, docId: docId, force: force) }
    }

    func openFiles(_ workspace: WorkspaceRecord, scopeId: String?, channelId: String? = nil, reuseRecent: Bool = false, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshFiles(c, workspace, scopeId: scopeId, channelId: channelId, reuseRecent: reuseRecent, priority: .visible, force: force) }
    }

    func openInbox(_ workspace: WorkspaceRecord, force: Bool = false) {
        withWorkspace(workspace) { sync, c in await sync.refreshInbox(c, workspace, priority: .visible, force: force, reuseBaseline: true) }
    }

    func download(_ file: FileRecord, in workspace: WorkspaceRecord) {
        guard let cache = fileCache else { return }
        withWorkspace(workspace) { sync, c in await sync.download(c, workspace, file: file, cache: cache) }
    }

    func fileForExport(_ file: FileRecord, in workspace: WorkspaceRecord) async throws -> URL {
        guard let sync, let connection, let cache = fileCache, isUnlocked, canRead,
              workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub,
              selectedWorkspaceBoundary != nil else { throw TowerError.malformed("Unlock and reopen this workspace to download.") }
        if let transferQueue, let result = try await transferQueue.download(file) {
            guard self.transferQueue === transferQueue, isUnlocked, canRead else { throw CancellationError() }
            return result
        }
        return try await sync.fileForExport(connection, workspace, file: file, cache: cache)
    }

    func downloadAttachment(_ objectId: String, in workspace: WorkspaceRecord, attachment: MessageAttachment? = nil) {
        guard let cache = fileCache else { return }
        withWorkspace(workspace) { sync, c in await sync.downloadAttachment(c, workspace, objectId: objectId, cache: cache, attachment: attachment) }
    }

    func refreshReactions(_ workspace: WorkspaceRecord, scope: String, messageIds: [String]) {
        withWorkspace(workspace) { sync, c in await sync.refreshReactions(c, workspace, scope: scope, messageIds: messageIds) }
    }

    /// Queues a write for the selected workspace. Returns false when there is no connection to bind it to.
    @discardableResult
    func submit(_ intent: WriteIntent, in workspace: WorkspaceRecord) -> Bool {
        guard let writes, let connection, workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return false }
        if selectedWorkspaceEntry?.runtime?.coreRuntime != nil,
           [.taskComment, .docComment].contains(intent.kind),
           let body = intent.payload["body"] as? String,
           CommentMentions.actors(in: body).contains(where: { $0.type == .agent }) {
            notice = FreshCoreError("agent_comment_execution_unavailable").localizedDescription
            return false
        }
        if let data = try? JSONSerialization.data(withJSONObject: intent.payload),
           UploadToken.contains(in: String(decoding: data, as: UTF8.self)) {
            notice = ComposerUploadError.unresolved.localizedDescription
            return false
        }
        Task {
            do { try await writes.submit(intent, connection: connection, workspace: workspace) }
            catch { notice = error.localizedDescription }
        }
        return true
    }

    /// Opening a task, document or thread marks it read when Tower reports it unread.
    func markViewed(_ type: ViewStateRecord.ResourceType, _ id: String, in workspace: WorkspaceRecord) {
        guard let store else { return }
        let boundary = selectedWorkspaceBoundary
        Task {
            guard let state = try? await store.reader.viewState(workspaceId: workspace.id, type: type, id: id),
                  state.unread || state.needsAttention || state.inboxMarkedUnread, boundary == selectedWorkspaceBoundary else { return }
            markRead([state], in: workspace)
        }
    }

    /// Marks records read: on this iPhone at once, and on Tower through the durable write queue.
    func markRead(_ resources: [ViewStateRecord], in workspace: WorkspaceRecord) {
        // A card the viewer marked unread is read again here too: the viewed write is what ends Tower's override.
        let unread = resources.filter { $0.unread || $0.needsAttention || $0.inboxMarkedUnread }
        guard !unread.isEmpty, let store, let writes, let connection, workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return }
        Task {
            try? await store.writer.markViewedLocally(workspaceId: workspace.id, unread.map { ($0.resourceType, $0.resourceId, $0.activityVersion) })
            for chunk in stride(from: 0, to: unread.count, by: 500).map({ Array(unread[$0..<min($0 + 500, unread.count)]) }) {
                let list: [[String: any Sendable]] = chunk.map { ["resource_type": $0.resourceType.rawValue, "resource_id": $0.resourceId,
                                                                   "viewed_activity_version": $0.activityVersion] }
                _ = try? await writes.submit(WriteIntent(kind: .viewMark, targetId: chunk.count == 1 ? chunk[0].resourceId : nil, payload: ["resources": list]),
                                             connection: connection, workspace: workspace)
            }
        }
    }

    /// Done, Undo or Mark unread on a Home or Deck card: shown at once, then one compare-and-set write against the inbox version the
    /// card showed. Without Tower's inbox state (an older Tower) nothing is changed, so a control can never act on nothing. It is the
    /// viewer's own: never the record, anyone else's inbox, chat or channel badges, Activity or notifications.
    func changeInbox(_ state: ViewStateRecord, _ change: InboxChange, in workspace: WorkspaceRecord) {
        guard let version = state.inboxVersion, let store, let writes, let connection, workspace.id == selectedWorkspace?.id,
              workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return }
        // `observed_activity_version` is what the card rendered when the person acted; the generic command decides against it, never against the
        // state at send time.
        var payload: [String: any Sendable] = ["resource_type": state.resourceType.rawValue, "resource_id": state.resourceId, "expected_inbox_version": max(0, version),
                                               "observed_activity_version": state.activityVersion]
        switch change {
        case .dismiss(let through): payload["dismissed_activity_version"] = through
        case .restore: payload["dismissed_activity_version"] = NSNull()
        case .markUnread: payload["unread"] = true
        }
        Task {
            try? await store.writer.applyInboxLocally(workspaceId: workspace.id, type: state.resourceType, id: state.resourceId, change: change)
            do { try await writes.submit(WriteIntent(kind: .inboxState, targetId: state.resourceId, payload: payload), connection: connection, workspace: workspace) }
            catch { notice = error.localizedDescription }
        }
    }

    /// Screen-driven catch-up for the open channel (visible priority, ahead of background work).
    func openChannel(_ channelId: String, in workspace: WorkspaceRecord, force: Bool = false) {
        guard let sync, let connection, canRead, workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return }
        Task {
            await sync.live.feed(workspace.id).setVisibleChannel(channelId)
            await sync.catchUpChannel(connection, workspace, channelId: channelId, priority: .visible, force: force)
        }
    }

    func openThread(_ threadId: String, channelId: String, in workspace: WorkspaceRecord) {
        guard let sync, let connection, canRead, workspace.id == selectedWorkspace?.id, workspace.appNpub == selectedWorkspace?.appNpub, selectedWorkspaceBoundary != nil else { return }
        Task { await sync.refreshThread(connection, workspace, channelId: channelId, threadId: threadId, priority: .user) }
    }

    func refreshDirectory(_ workspace: WorkspaceRecord) {
        guard let sync, let connection, canRead else { return }
        Task { await sync.refreshDirectory(connection, workspace, priority: .visible) }
    }

    func syncError(forKey key: String) -> String? { syncErrors[key] }
    func isSyncing(_ key: String) -> Bool { syncStatus.running.contains(key) || syncStatus.queued.contains(key) }

    private var chatPathKey: String? {
        guard let connection, let workspace = selectedWorkspaceId ?? selectedWorkspace?.id else { return nil }
        return "chat-path:\(connection.id):\(workspace)"
    }

    private func persistChatPath() {
        guard !restoringPath, let store, let key = chatPathKey else { return }
        // Keep transient linked records out of the legacy saved conversation format.
        let conversations = chatPath.compactMap { route -> ChatRoute? in
            switch route {
            case .channel(let w, let c): return .channel(workspaceId: w, channelId: c)
            case .thread(let w, let c, let t): return .thread(workspaceId: w, channelId: c, threadId: t)
            default: return nil
            }
        }
        let encoded = (try? JSONEncoder().encode(conversations)).map { String(decoding: $0, as: UTF8.self) }
        Task { try? await store.writer.setState(key, encoded) }
    }

    private var threadFocusKey: String? {
        guard let connection, let workspace = selectedWorkspaceId ?? selectedWorkspace?.id else { return nil }
        return "thread-focus:\(connection.id):\(workspace)"
    }

    /// Deliberately resume the saved conversation; retire a legacy Chat-stack route only after opening it.
    /// Startup itself never rewrites that route. Closing the resumed thread can then stay closed on next launch.
    func resumeSavedThread() {
        guard let restoredThread else { return }
        focusThread(restoredThread)
        persistChatPath()
    }

    private func persistThreadFocus() {
        guard !restoringPath, let store, let key = threadFocusKey else { return }
        let encoded = (focusedThread ?? restoredThread).flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
        Task { try? await store.writer.setState(key, encoded) }
    }

    private func restoreChatPath(restoreSavedNavigation: Bool = true) async {
        guard let store, let key = chatPathKey, let focusKey = threadFocusKey else { return }
        let edits = (contextEdits, pathEdits)
        let revision = linkRevision
        let stored = (try? await store.reader.state(key)).flatMap { $0 }
        let routes = stored.flatMap { try? JSONDecoder().decode([ChatRoute].self, from: Data($0.utf8)) } ?? []
        // The focused thread is restored over whatever section and context were open, in any channel the store still has.
        var focus = (try? await store.reader.state(focusKey)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(ThreadFocus.self, from: Data($0.utf8)) }
        if let saved = focus, let channelId = saved.channelId,
           (try? await store.reader.channel(workspaceId: saved.workspaceId, id: channelId)) == nil { focus = nil }
        guard key == chatPathKey else { return }   // the workspace changed while reading
        guard revision == linkRevision, edits == (contextEdits, pathEdits) else { return }   // the user navigated while reading
        let workspace = selectedWorkspaceId ?? selectedWorkspace?.id
        let mine = routes.filter { $0.workspaceId == workspace }
        // Builds before the shared context pushed the channel itself; it is now the context (the Chat root), so an
        // upgraded path keeps the same open channel and thread.
        var expected = edits
        if restoreSavedNavigation, context.channelId == nil, case .channel(_, let channelId)? = mine.first,
           let channel = try? await store.reader.channel(workspaceId: workspace ?? "", id: channelId),
           key == chatPathKey, revision == linkRevision, edits == (contextEdits, pathEdits) {
            setContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id), resetChat: false)
            expected.0 = contextEdits
        }
        guard key == chatPathKey, expected == (contextEdits, pathEdits), expected != edits || revision == linkRevision else { return }
        restoringPath = true
        if !restoreSavedNavigation {
            // Cold launch stays on Home. Keep the saved conversation available for deliberate resume, without
            // adopting its channel or presenting it over an explicit link/notification destination.
            chatPath = []
            restoredThread = (focus ?? mine.lazy.compactMap(ThreadFocus.init).last).flatMap { $0.workspaceId == workspace ? $0 : nil }
        } else {
        #if os(macOS)
        // A saved thread may contain the content that made the previous process unresponsive. Start with the
        // underlying channel usable, and let the reader explicitly resume. Do not rewrite the saved route or drafts.
        chatPath = []
        restoredThread = (focus ?? mine.lazy.compactMap(ThreadFocus.init).last).flatMap { $0.workspaceId == workspace ? $0 : nil }
        #else
        // A thread in an older saved path opens focused (see `chatPath`); a saved focused thread takes precedence.
        chatPath = []
        if let restored = mine.compactMap(ThreadFocus.init).last(where: { $0.channelId == context.channelId }) {
            focusThread(restored)
        }
        if let focus, focus.workspaceId == workspace { focusedThread = focus }
        #endif
        }
        restoringPath = false
    }

    // MARK: Shared context (sidebar)

    /// Scopes, channels, collapse state and unread channels of the selected workspace for the sidebar and context bar.
    let navigation = LiveQuery<NavigationSnapshot>(initial: NavigationSnapshot())
    /// The workspace `navigation` was started for (nil until it is). Without it the sidebar has nothing to read.
    @ObservationIgnored private(set) var navigationWorkspaceId: String?

    /// What the sidebar and the Chat channel list say about scopes and channels: never an unexplained empty list.
    var navigationState: NavigationLoadState {
        let workspace = selectedWorkspace?.id ?? selectedWorkspaceId
        let nav = navigation.value
        let connectionId = connection?.id ?? ""
        return .resolve(.init(
            hasWorkspace: workspace != nil,
            workspacesLoaded: workspaces.loaded,
            navigationLoaded: navigation.loaded && (nav.workspaceId == workspace || navigation.error != nil),
            hasScopes: !nav.groups.isEmpty && nav.workspaceId == workspace,
            canRead: canRead,
            refreshing: WorkspaceSync.navigationRefreshing(syncStatus, connectionId: connectionId, workspaceId: workspace),
            error: navigation.error ?? workspaces.error
                ?? WorkspaceSync.navigationError(syncStatus, connectionId: connectionId, workspaceId: workspace)))
    }

    /// Sample-data mode only: Tower's workspace list is fetched and stored again, as any later refresh does.
    func fixtureStoreWorkspacesAgain() async {
        guard fixture != nil, let sync = catalogSync ?? sync, let connection else { return }
        await sync.discover(connection, priority: .visible, force: true)
    }

    /// Retry from the sidebar: refresh past any failure backoff, and read the saved navigation again if that failed.
    func retryNavigation() {
        if navigation.error != nil || navigationWorkspaceId == nil { Task { await restoreContext() } }
        refresh(force: true)
    }

    private var contextKey: String? {
        guard let connection, let workspace = selectedWorkspaceId ?? selectedWorkspace?.id else { return nil }
        return WorkContext.stateKey(connectionId: connection.id, workspaceId: workspace)
    }

    /// Chooses the context from the sidebar. Chat follows it (a channel's conversation becomes the Chat root); tasks,
    /// documents and files filter to it. Persisted for relaunch.
    func selectContext(_ next: WorkContext) {
        if fileNappletNavigation?({ self.selectContext(next) }) == true { return }
        sidebarOpen = false
        guard next != context else { return }
        contextSelections &+= 1
        setContext(next, resetChat: true)
    }

    /// Counts sidebar choices; the shell returns the context-bound modes to their root on each (a record opened in the
    /// old context would otherwise stay on top). Following a record's context does not count.
    private(set) var contextSelections = 0

    /// A mentioned conversation opens focused over the current screen; the section and context behind it stay as they are.
    func openThreadMention(_ threadId: String) {
        guard let store, let workspace = selectedWorkspaceId else { return }
        let boundary = selectedWorkspaceBoundary
        Task {
            guard let thread = try? await store.reader.thread(workspaceId: workspace, id: threadId),
                  (try? await store.reader.channel(workspaceId: workspace, id: thread.channelId)) != nil, workspace == selectedWorkspaceId, boundary == selectedWorkspaceBoundary else { return }
            focusThread(ThreadFocus(workspaceId: workspace, channelId: thread.channelId, threadId: thread.id))
        }
    }

    private func setContext(_ next: WorkContext, resetChat: Bool) {
        contextEdits &+= 1
        linkRevision &+= 1
        context = next
        if resetChat { chatPath = []; focusedThread = nil }
        guard let store, let key = contextKey else { return }
        let encoded = next.encoded()
        Task { try? await store.writer.setState(key, encoded) }
    }

    private func restoreContext(restoreSavedNavigation: Bool = true) async {
        guard let store, let connection, let key = contextKey, let workspace = selectedWorkspaceId ?? selectedWorkspace?.id else { return }
        let edits = contextEdits, revision = linkRevision
        if let fixture, fixture.slowContextRestore { try? await Task.sleep(for: .seconds(1)) }
        let stored = WorkContext.decode((try? await store.reader.state(key)) ?? nil) ?? .home
        guard key == contextKey else { return }   // the workspace changed while reading
        // A context chosen while reading (or by a newer restore's legacy-path upgrade) wins over the stored one.
        if restoreSavedNavigation, edits == contextEdits, revision == linkRevision { context = stored }
        contextRestores += 1
        navigationWorkspaceId = workspace
        observeNavigation(connection: connection, workspaceId: workspace)
        observePins(connection: connection, workspaceId: workspace)
        observeNotificationBadge(connection: connection, workspaceId: workspace)
        observePeople(connection: connection, workspaceId: workspace)
    }

    private func observeNavigation(connection: ConnectionRecord, workspaceId: String) {
        guard let store else { return }
        let orderKey = WorkspaceSync.scopeOrderKey(workspaceId)
        let collapsedKey = WorkspaceSync.collapsedKey(connectionId: connection.id, workspaceId: workspaceId)
        let viewer = connection.signerNpub
        navigation.start(store: store, matches: { key in
            ([.scopes, .channels, .viewStates, .tasks, .docs, .threads, .messages, .members, .attentionPreferences].contains(key.table) && key.workspaceId == workspaceId) || key.table == .appState
                || key.table == .profiles
        }) {
            async let scopes = store.reader.scopes(workspaceId: workspaceId)
            async let channels = store.reader.channels(workspaceId: workspaceId)
            async let order = store.reader.state(orderKey)
            async let collapsed = store.reader.state(collapsedKey)
            async let unread = store.reader.unreadChannelIds(workspaceId: workspaceId)
            async let people = store.reader.people(workspaceId: workspaceId)
            let groups = SidebarNavigation.groups(scopes: try await scopes, channels: try await channels, personalOrder: ScopeOrdering.decode(try await order))
            let names = try await people.names
            var labels: [String: String] = [:]
            for channel in groups.flatMap(\.channels) { labels[channel.id] = SidebarNavigation.label(channel, viewerNpub: viewer, names: names) }
            return NavigationSnapshot(workspaceId: workspaceId, groups: groups, collapsed: Set(ScopeOrdering.decode(try await collapsed)),
                                      unread: try await unread, labels: labels, conversationActivity: try await store.reader.conversationActivity(workspaceId: workspaceId), loaded: true)
        }
    }

    /// Narrows the context when its scope or channel is no longer listed (deleted, or access lost). Only a complete,
    /// loaded list for this workspace is trusted, so a list still syncing never clears the selection.
    func validateContext() {
        let snapshot = navigation.value
        guard snapshot.loaded, snapshot.workspaceId == selectedWorkspaceId, !snapshot.groups.isEmpty else { return }
        let resolved = context.resolved(scopes: snapshot.groups.map(\.scope), channels: snapshot.groups.flatMap(\.channels))
        if resolved != context { setContext(resolved, resetChat: true) }
    }

    /// Collapse is a personal preference on this iPhone (as on the web, per browser); persisted for relaunch.
    func toggleScopeCollapsed(_ scopeId: String) {
        guard let store, let connection, let workspace = selectedWorkspaceId else { return }
        var collapsed = navigation.value.collapsed
        if collapsed.contains(scopeId) { collapsed.remove(scopeId) } else { collapsed.insert(scopeId) }
        let encoded = String(decoding: (try? JSONEncoder().encode(collapsed.sorted())) ?? Data("[]".utf8), as: UTF8.self)
        let key = WorkspaceSync.collapsedKey(connectionId: connection.id, workspaceId: workspace)
        Task { try? await store.writer.setState(key, encoded) }
    }
}

/// The sidebar's view of the selected workspace (read off the main actor).
struct NavigationSnapshot: Sendable, Equatable {
    var workspaceId: String?
    var groups: [SidebarGroup] = []
    var collapsed: Set<String> = []
    var unread: Set<String> = []
    /// Display labels by channel id (direct messages are named after their participants).
    var labels: [String: String] = [:]
    var conversationActivity: [String: String] = [:]
    var loaded = false
    var accessLost = false

    func scope(_ id: String?) -> ScopeRecord? { groups.first { $0.scope.id == id }?.scope }
    func channel(_ id: String?) -> ChannelRecord? { groups.lazy.flatMap(\.channels).first { $0.id == id } }
    func label(_ channel: ChannelRecord) -> String { labels[channel.id] ?? SidebarNavigation.label(channel, viewerNpub: nil, names: [:]) }
    func channels(in context: WorkContext) -> [ChannelRecord] {
        guard let scopeId = context.scopeId else { return groups.flatMap(\.channels) }
        if let channelId = context.channelId { return groups.flatMap(\.channels).filter { $0.id == channelId } }
        return groups.first { $0.scope.id == scopeId }?.channels ?? []
    }
}

// MARK: Multiple native workspaces
extension AppModel {
    var documentOpeningMode: DocumentOpeningMode {
        guard let user = currentSigner else { return .view }
        return documentOpeningModes[user] ?? .view
    }

    func setDocumentOpeningMode(_ mode: DocumentOpeningMode) async {
        guard let user = currentSigner, let catalogStore else { return }
        do {
            try await mode.save(store: catalogStore, userNpub: user)
            documentOpeningModes[user] = mode
        } catch { notice = "Could not save document opening mode: \(error.localizedDescription)" }
    }

    var currentSigner: String? {
        switch identity {
        case .unlocked(let npub), .locked(let npub): return npub
        default: return connection?.signerNpub
        }
    }

    func persistPublicProfilePreference(_ on: Bool) async {
        try? await catalogStore?.writer.setState(ProfileSync.preferenceKey, on ? nil : "off")
        for entry in workspaceEntries {
            try? await entry.runtime?.store.writer.setState(ProfileSync.preferenceKey, on ? nil : "off")
            if !on { await entry.runtime?.engine.cancel(prefix: ProfileSync.jobPrefix(entry.connection.id)) }
        }
    }

    private var workspacePreferenceKey: String {
        "native.workspace-preferences.v1:" + WorkspaceBoundary.digest([currentSigner ?? ""])
    }

    private func bootstrapWorkspaces(catalog: LocalStore, shared: SyncEngine, identity: IdentityService,
                                     transport: HTTPTransport, events: EventStreamTransport, directory: URL) async throws {
        catalogStore = catalog
        if let user = currentSigner {
            documentOpeningModes[user] = try await DocumentOpeningMode.load(store: catalog, userNpub: user)
        }
        sharedEngine = shared
        workspaceTransport = transport; workspaceEvents = events
        workspaceCacheRoot = fixture.map { $0.directory.appendingPathComponent("FileCache", isDirectory: true) }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(ProductionStorage.fileCacheDirectoryName)
        let pool = WorkspaceStorePool(catalog: catalog, directory: directory.appendingPathComponent("WorkspaceStores", isDirectory: true))
        storePool = pool
        catalogSync = WorkspaceSync(store: catalog, engine: shared, identity: identity, transport: transport, discoveryOnly: true)
        preferences = (try await catalog.reader.state(workspacePreferenceKey)).flatMap { try? JSONDecoder().decode(WorkspacePreferences.self, from: Data($0.utf8)) }
        let listings = try await readWorkspaceListings(catalog)
        try await applyWorkspaceListings(listings)
        catalogListings.onLoad = { [weak self] listings in
            guard let self else { return }
            self.catalogGeneration &+= 1
            let generation = self.catalogGeneration
            Task {
                guard generation == self.catalogGeneration else { return }
                do { try await self.applyWorkspaceListings(listings) }
                catch { self.notice = "Could not open a workspace safely: \(error.localizedDescription)" }
            }
        }
        catalogListings.start(store: catalog, matches: { [.workspaces, .connections].contains($0.table) }) {
            var result: [NativeWorkspaceListing] = []
            for connection in try await catalog.reader.connections() {
                for workspace in try await catalog.reader.workspaces(connectionId: connection.id) {
                    result.append(NativeWorkspaceListing(connection: connection, workspace: workspace))
                }
            }
            return result
        }
    }

    private func connectionDiscovery(_ connection: ConnectionRecord) -> WorkspaceSync? {
        if let existing = connectionDiscoveries[connection.id] { return existing }
        guard let catalogStore, let sharedEngine, let identity = catalogSync?.identity, let workspaceTransport else { return nil }
        let connectionNamespace = WorkspaceBoundary.digest([connection.origin, connection.signerNpub])
        let namespace = WorkspaceBoundary.digest([connection.origin, connection.signerNpub, "discovery"])
        let engine = SyncEngine(parent: sharedEngine, namespace: namespace, connectionNamespace: connectionNamespace)
        let transport = WorkspaceHTTPTransport(base: workspaceTransport, activity: engine.activity)
        let discovery = WorkspaceSync(store: catalogStore, engine: engine, identity: identity, transport: transport, discoveryOnly: true)
        connectionDiscoveries[connection.id] = discovery
        return discovery
    }

    private func readWorkspaceListings(_ catalog: LocalStore) async throws -> [NativeWorkspaceListing] {
        var result: [NativeWorkspaceListing] = []
        for connection in try await catalog.reader.connections() {
            for workspace in try await catalog.reader.workspaces(connectionId: connection.id) {
                result.append(NativeWorkspaceListing(connection: connection, workspace: workspace))
            }
        }
        return result
    }

    private func applyWorkspaceListings(_ all: [NativeWorkspaceListing]) async throws {
        let listings = all.filter { $0.connection.signerNpub == currentSigner }
        var entries: [EnabledWorkspaceEntry] = []
        for item in listings {
            let boundary = try WorkspaceBoundary(connection: item.connection, workspace: item.workspace)
            if let existing = workspaceEntries.first(where: { $0.boundary == boundary }) {
                existing.workspace = item.workspace
                entries.append(existing)
            } else { entries.append(try EnabledWorkspaceEntry(connection: item.connection, workspace: item.workspace)) }
        }
        for removed in workspaceEntries where !entries.contains(where: { $0.id == removed.id }) {
            removed.enabled = false
            await removed.runtime?.pause()
            removed.query.stop()
            // Discovery revoked access: delete only this boundary's cached server content; private unsent work remains.
            if let runtime = removed.runtime {
                try await runtime.store.writer.replaceWorkspaces(connectionId: removed.connection.id, [])
                runtime.fileCache.purge(workspaceId: removed.workspace.id)
            }
        }
        if preferences == nil, !entries.isEmpty {
            let selectedConnection = try await catalogStore?.reader.state("selected.connection")
            let selectedWorkspace = try await catalogStore?.reader.state("selected.workspace:\(selectedConnection ?? "")")
            let first = entries.first { $0.connection.id == selectedConnection && $0.workspace.id == selectedWorkspace } ?? entries.first!
            preferences = WorkspacePreferences(enabled: [first.id], order: entries.map(\.id))
        }
        let prefs = preferences ?? WorkspacePreferences()
        let ordered = prefs.sorted(entries.map(\.id))
        workspaceEntries = ordered.compactMap { id in entries.first { $0.id == id } }
        for entry in workspaceEntries {
            entry.enabled = prefs.enabled.contains(entry.id)
            entry.collapsed = prefs.collapsed.contains(entry.id)
            entry.colour = prefs.colours[entry.id] ?? .blue
            if entry.enabled {
                do { try await ensureRuntime(entry) }
                catch { notice = "Could not open \(entry.workspace.label): \(error.localizedDescription)" }
            }
        }
        if preferences != nil { await persistWorkspacePreferences() }
        if selectedWorkspaceBoundary == nil, pendingTowerWorkspaceChoice != nil {
            clearWorkspaceContent()
            return // Do not auto-activate a different connection behind the pending Tower picker.
        }
        if selectedWorkspaceBoundary == nil {
            // Initial discovery must not overwrite the durable choice with the first enabled entry before
            // restoreConnectionView reads it. This also chooses a safe fallback after access revocation.
            let edits = contextEdits
            let savedConnection = try await catalogStore?.reader.state("selected.connection")
            let savedWorkspace = try await catalogStore?.reader.state("selected.workspace:\(savedConnection ?? "")")
            guard selectedWorkspaceBoundary == nil, edits == contextEdits else { return }
            let usable = enabledWorkspaceEntries.filter { $0.runtime != nil }
            let remembered = usable.first { $0.connection.id == savedConnection && $0.workspace.id == savedWorkspace }
            if let next = remembered ?? usable.first { await activateWorkspace(next) }
            else { clearWorkspaceContent() }
        }
        if isActive { startLive() }
    }

    /// Exact approved attachment rebuilds only this runtime, retaining its full-boundary partition and durable queues.
    func attachApprovedFreshWorkspace(flow: CoreConnectionFlow, workspace: CoreWorkspace) async throws {
        guard CoreApplicationSchema.clientRoutingEnabled else { throw FreshCoreError("application_runtime_validation_pending") }
        guard let catalogStore, let boundary = await flow.selectedBoundary(), boundary.workspaceId == workspace.id,
              identity.npub == boundary.signerNpub, isUnlocked else { throw IdentityError.locked }
        let backend = await flow.backend, bundled = await flow.schema
        // Attach only at a declared profile matching the exact installed state; that profile becomes the mode evidence.
        let status = try await CoreInstallationClient(backend: backend, boundary: boundary) { await flow.selectedBoundary() }.status()
        guard case .current(let schema) = bundled.resolve(status) else { throw FreshCoreError("application_update_required") }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { await flow.selectedBoundary() }
        try await app.validateInstallation()
        let connection = try await catalogStore.writer.saveConnection(ConnectionRecord(origin: TowerOrigin(boundary.origin), signerNpub: boundary.signerNpub, towerNpub: backend.boundary.serviceNpub))
        let raw = try JSONSerialization.data(withJSONObject: ["identity": ["workspace_id": workspace.id, "app_npub": boundary.appNpub, "workspace_owner_npub": workspace.ownerNpub, "workspace_service_npub": workspace.namespaceNpub, "tower_service_npub": workspace.serviceNpub], "label": workspace.name, "tower_base_url": boundary.origin])
        let record = try WorkspaceRecord(raw: raw)
        let current = try await catalogStore.reader.workspaces(connectionId: connection.id)
        let existing = workspaceEntries.first { $0.boundary == boundary }
        await existing?.runtime?.pause()
        existing?.runtime = nil
        try await catalogStore.writer.setState(CoreWorkspaceMode.key(boundary), String(decoding: JSONEncoder().encode(CoreWorkspaceMode(app: app)), as: UTF8.self))
        try await catalogStore.writer.replaceWorkspaces(connectionId: connection.id, current.filter { $0.id != workspace.id || $0.appNpub != boundary.appNpub } + [record])
        if let existing { try await ensureRuntime(existing); if existing.enabled { await resumeWorkspace(existing) } }
    }

    /// Attach a verified workspace, then do what the user chose: enable only it, select it and leave setup for it.
    /// Success means this exact boundary is the selected workspace with its runtime started, for this signer, unlocked.
    func openApprovedFreshWorkspace(flow: CoreConnectionFlow, workspace: CoreWorkspace) async throws {
        let epoch = freshCoreConnectionEpoch
        try await attachApprovedFreshWorkspace(flow: flow, workspace: workspace)
        guard let catalogStore, let boundary = await flow.selectedBoundary(), boundary.workspaceId == workspace.id,
              identity.npub == boundary.signerNpub, isUnlocked, freshCoreConnectionEpoch == epoch else { throw IdentityError.locked }
        if preferences == nil { preferences = WorkspacePreferences() }
        try await applyWorkspaceListings(try await readWorkspaceListings(catalogStore))
        // Those awaits can span a lock, an account change, a cancellation or another workspace choice: revalidate
        // the signer, unlock state, context epoch and the flow's current boundary immediately before selecting.
        guard isUnlocked, identity.npub == boundary.signerNpub, freshCoreConnectionEpoch == epoch,
              await flow.selectedBoundary() == boundary else { throw IdentityError.locked }
        guard let entry = workspaceEntries.first(where: { $0.boundary == boundary }) else { throw FreshCoreError("workspace_entry_missing") }
        selectWorkspaceEntry(entry)
        // The choice is committed; only a lock or account change can still stop it. Leaving the setup screen
        // cancels the flow epoch, which must not count as failure here.
        let deadline = ContinuousClock.now + .seconds(20)
        while !(selectedWorkspaceBoundary == boundary && entry.runtime != nil), ContinuousClock.now < deadline {
            guard isUnlocked, identity.npub == boundary.signerNpub else { throw IdentityError.locked }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard isUnlocked, identity.npub == boundary.signerNpub, selectedWorkspaceBoundary == boundary, entry.runtime != nil else {
            throw FreshCoreError("workspace_open_incomplete")
        }
    }

    private func ensureRuntime(_ entry: EnabledWorkspaceEntry) async throws {
        guard entry.runtime == nil, let pool = storePool, let sharedEngine, let identity = catalogSync?.identity,
              let workspaceTransport, let workspaceEvents, let staging, let workspaceCacheRoot else { return }
        let partition = try await pool.store(connection: entry.connection, workspace: entry.workspace)
        if entry.runtime != nil { return }
        entry.observe(partition)
        var freshFactory: ((WorkspaceActivity, WorkspaceActivity) throws -> CoreApplicationClient)?
        if let encoded = try await catalogStore?.reader.state(CoreWorkspaceMode.key(entry.boundary)) {
            let mode = try JSONDecoder().decode(CoreWorkspaceMode.self, from: Data(encoded.utf8))
            try mode.validate(boundary: entry.boundary)
            let bundled = try await CoreApplicationSchema.loadBundled()
            guard CoreApplicationSchema.clientRoutingEnabled else {
                entry.observe(partition)
                throw FreshCoreError("application_runtime_validation_pending")
            }
            // The attached workspace's exact profile drives every request header and installed check.
            guard let schema = bundled.runtimeProfile(version: mode.manifestVersion, sha256: mode.manifestSha256) else {
                entry.observe(partition)
                throw FreshCoreError("application_update_required")
            }
            freshFactory = { [weak self, weak entry] activity, writeGate in
                guard let self, let entry, entry.connection.towerNpub == mode.serviceNpub else { throw FreshCoreError("backend_service_changed") }
                let backendBoundary = try CoreBackendBoundary(origin: TowerOrigin(entry.boundary.origin), signerNpub: entry.boundary.signerNpub, serviceNpub: mode.serviceNpub)
                let client = TowerClient(origin: try TowerOrigin(entry.boundary.origin), transport: WorkspaceHTTPTransport(base: workspaceTransport, activity: activity), signer: identity)
                let backend = try CoreBackendClient(client: client, boundary: backendBoundary, writeActivity: writeGate) { [weak self, weak entry] in
                    await MainActor.run {
                        guard let self, let entry, self.isUnlocked, self.identity.npub == entry.boundary.signerNpub,
                              entry.enabled, entry.runtime?.activity === activity, activity.isEnabled else { return nil }
                        return backendBoundary
                    }
                }
                return try CoreApplicationClient(backend: backend, boundary: entry.boundary, schema: schema) { [weak entry] in
                    await MainActor.run { guard let entry, entry.enabled, entry.runtime?.activity === activity, activity.isEnabled else { return nil }; return entry.boundary }
                }
            }
        }
        try await partition.writer.resetInterruptedSends()
        try await partition.writer.resetInterruptedWrites()
        let runtime = try NativeWorkspaceRuntime(entry: entry, store: partition, shared: sharedEngine, identity: identity, outboxGuard: outboxGuard,
                                             transport: workspaceTransport, freshApplication: freshFactory, events: workspaceEvents, background: transfers, staging: staging, cacheRoot: workspaceCacheRoot,
                                             afterWikiCreate: { [weak self] connection, item, created, capturedStore, capturedSaver, capturedWorkspace in
            try await self?.bindCreatedWikiPage(connection, item, created, capturedStore: capturedStore,
                                               capturedSaver: capturedSaver, capturedWorkspace: capturedWorkspace)
        })
        try await partition.writer.setState(ProfileSync.preferenceKey, publicProfilesEnabled ? nil : "off")
        await partition.writer.bindWorkspaceActivity(runtime.activity)
        let recoveryRoot = BoardRegistry.draftsDirectory(entry.connection.id, dataDirectory: fixture?.directory)
        await partition.writer.bindFileCache(runtime.fileCache, recoveryDirectories: [recoveryRoot.appendingPathComponent(entry.id, isDirectory: true), recoveryRoot])
        entry.runtime = runtime
        entry.query.onLoad = { [weak self, weak entry] snapshot in
            guard snapshot.accessLost, let entry else { return }
            runtime.writeActivity.pause()
            runtime.activity.pause()
            runtime.validated = false
            runtime.accessValidated = false
            Task {
                try? await runtime.store.writer.forgetWorkspaceWrites(workspaceId: entry.workspace.id)
                await runtime.pause()
                if let catalogSync = self?.catalogSync { await catalogSync.discover(entry.connection, priority: .visible, force: true) }
            }
        }
        Task {
            let boardRoot = BoardRegistry.draftsDirectory(entry.connection.id, dataDirectory: fixture?.directory)
            _ = try? await pool.restoreBoardDrafts(store: partition, workspace: entry.workspace,
                                                 legacyDirectory: boardRoot.appendingPathComponent(entry.workspace.id, isDirectory: true),
                                                 destinationDirectory: boardRoot.appendingPathComponent(entry.id, isDirectory: true))
            _ = try? await pool.restoreFileCache(store: partition, workspace: entry.workspace,
                                               legacy: FileCache(root: workspaceCacheRoot), destination: runtime.fileCache)
            await partition.writer.touch([ChangeKey(.files, entry.workspace.id)])
        }
    }

    private func persistWorkspacePreferences() async {
        guard let catalogStore, let preferences else { return }
        do {
            let encoded = String(decoding: try JSONEncoder().encode(preferences), as: UTF8.self)
            try await catalogStore.writer.setState(workspacePreferenceKey, encoded)
        } catch { notice = "Workspace choices could not be saved: \(error.localizedDescription)" }
    }

    func setWorkspaceEnabled(_ entry: EnabledWorkspaceEntry, _ enabled: Bool) {
        guard workspaceEntries.contains(where: { $0 === entry }), enabled != entry.enabled else { return }
        entry.enabled = enabled
        preferences?.setEnabled(entry.id, enabled)
        // This synchronous gate prevents even a concurrently resumed request from signing after the click.
        if !enabled { entry.runtime?.writeActivity.pause(); entry.runtime?.activity.pause() }
        Task {
            await persistWorkspacePreferences()
            if enabled {
                do { try await ensureRuntime(entry) } catch { notice = error.localizedDescription; return }
                await resumeWorkspace(entry)
                if selectedWorkspaceBoundary == nil { await activateWorkspace(entry) }
                if isActive { startLive() }
                kickOutbox()
            } else {
                await entry.runtime?.pause()
                if !enabledWorkspaceEntries.contains(where: { $0.connection.id == entry.connection.id }) {
                    await connectionDiscoveries[entry.connection.id]?.engine.pause()
                }
                if connection?.id == entry.connection.id && selectedWorkspaceId == entry.workspace.id {
                    if let next = enabledWorkspaceEntries.first { await activateWorkspace(next) }
                    else { clearWorkspaceContent() }
                }
            }
        }
    }

    func openWorkspace(_ entry: EnabledWorkspaceEntry, context: WorkContext? = nil) {
        guard entry.enabled else { return }
        Task {
            await activateWorkspace(entry)
            guard entry.enabled, selectedWorkspaceBoundary == entry.boundary else { return }
            if let context { chooseInSidebar(context) }
            sidebarOpen = false
        }
    }

    func activateWorkspace(_ entry: EnabledWorkspaceEntry, restoreSavedNavigation: Bool = true) async {
        guard entry.enabled else { return }
        do { try await ensureRuntime(entry) } catch { notice = error.localizedDescription; return }
        guard let runtime = entry.runtime, entry.enabled else { return }
        if selectedWorkspaceBoundary == entry.boundary, store === runtime.store { return }
        #if os(macOS)
        if MacDesktopWidgets.shared.interceptExit({ [weak self] in
            Task { await self?.activateWorkspace(entry, restoreSavedNavigation: restoreSavedNavigation) }
        }) { return }
        #endif
        let restoreSavedNavigation = restoreSavedNavigation && hasActivatedWorkspaceNavigation
        hasActivatedWorkspaceNavigation = true
        // Stop UI observers before swapping the selected store; live sync for other entries continues.
        rememberSectionNavigation()
        activeBoundaryId = entry.id
        taskListFilter = ""
        searchPath = nil
        chatInboxRoute = nil
        navigation.stop(); pins.stop(); notificationBadge.stop(); stopPeople()
        contextEdits &+= 1
        linkRevision &+= 1
        restoringPath = true; chatPath = []; focusedThread = nil; restoredThread = nil; restoringPath = false
        resetSectionPaths(); membership = nil; membershipWorkspaceId = nil; context = .home
        connection = entry.connection; selectedWorkspaceId = entry.workspace.id
        store = runtime.store; sync = runtime.sync; liveStream = runtime.stream
        syncStatus = SyncSnapshot()
        outbox = runtime.outbox; writes = runtime.writes; saver = runtime.saver
        manager = runtime.manager; uploads = runtime.uploads; transferQueue = runtime.transferQueue; fileCache = runtime.fileCache
        notificationActions = NotificationActions(store: runtime.store, writes: runtime.writes)
        profiles = ProfileSync(store: runtime.store, engine: runtime.engine, source: workspaceProfileSource ?? UnreachableProfiles())
        observeWorkspaces(entry.connection)
        let revision = linkRevision
        await restoreContext(restoreSavedNavigation: restoreSavedNavigation)
        let restoreSections = revision == linkRevision
        if restoreSections, selectedWorkspaceBoundary == entry.boundary, let saved = sectionMemories[entry.id] {
            deckPath = saved[.deck] ?? []; tasksPath = saved[.tasks] ?? []; docsPath = saved[.docs] ?? []
            filesPath = saved[.files] ?? []; agentsPath = saved[.agents] ?? []; contextPath = saved[.context] ?? []; toolboxPath = saved[.toolbox] ?? []
            mode = modeMemories[entry.id] ?? mode
        }
        if restoreSections { await restoreChatPath(restoreSavedNavigation: restoreSavedNavigation) }
        guard entry.enabled, selectedWorkspaceBoundary == entry.boundary else { return }
        let pendingIndex = (try? await catalogStore?.reader.state(indexPendingKey(entry))) == "1"
        guard entry.enabled, selectedWorkspaceBoundary == entry.boundary else { return }
        workspaceIndexPending = pendingIndex
        workspaceIndexMessage = pendingIndex ? "Recovery index pending. Your connection is retained; retry when online." : nil
        try? await catalogStore?.writer.setState("selected.connection", entry.connection.id)
        try? await catalogStore?.writer.setState("selected.workspace:\(entry.connection.id)", entry.workspace.id)
        Task { await resumeWorkspace(entry) }
    }

    private func rememberSectionNavigation() {
        guard let id = activeBoundaryId else { return }
        sectionMemories[id] = [.deck: deckPath, .tasks: tasksPath, .docs: docsPath, .files: filesPath,
                               .agents: agentsPath, .context: contextPath, .toolbox: toolboxPath]
        modeMemories[id] = mode
    }

    private func clearWorkspaceContent() {
        rememberSectionNavigation(); activeBoundaryId = nil
        store = nil; sync = catalogSync
        outbox = nil; writes = nil; saver = nil; manager = nil; uploads = nil; transferQueue = nil; fileCache = nil; liveStream = nil
        selectedWorkspaceId = nil; navigationWorkspaceId = nil; context = .home
        navigation.stop(); pins.stop(); notificationBadge.stop(); stopPeople()
        restoringPath = true; chatPath = []; focusedThread = nil; restoredThread = nil; restoringPath = false
        resetSectionPaths(); membership = nil; membershipWorkspaceId = nil
    }

    func resumeWorkspace(_ entry: EnabledWorkspaceEntry, force: Bool = false) async {
        guard entry.enabled, canRead, let runtime = entry.runtime else { return }
        while let starting = runtime.starting {
            let revision = runtime.startRevision
            await starting.value
            if runtime.startRevision == revision { runtime.starting = nil }
        }
        guard entry.enabled, canRead, entry.runtime === runtime else { return }
        if force { runtime.resumeFailures = 0 }
        // Reads can be validated while locked using the read-only credential. Unlocking must
        // reopen the separately fenced write services even when those reads are already healthy.
        if runtime.validated, runtime.activity.isEnabled, (!isUnlocked || runtime.writeActivity.isEnabled) { return }
        let needsValidation = !runtime.validated || !runtime.activity.isEnabled || (isUnlocked && !runtime.writeActivity.isEnabled)
        let useRememberedConfirmation = !runtime.attemptedColdValidation && isUnlocked
        runtime.attemptedColdValidation = true
        runtime.activity.resume()
        guard entry.enabled, let lease = try? runtime.activity.lease() else { await runtime.pause(); return }
        let revision = UUID()
        runtime.startRevision = revision
        // Sending needs only verified membership and an unlocked matching signer. It must not wait for event catch-up,
        // inbox hydration or list refreshes, whose slow or failing records would otherwise strand every send and upload.
        @MainActor func openWrites(lease: UInt64, rememberedUntil deadline: Date? = nil) async throws {
            if isUnlocked, runtime.writeActivity.usesRememberedDeadline, deadline == nil {
                try runtime.activity.check(lease)
                guard entry.enabled, entry.runtime === runtime, runtime.accessValidated,
                      identity.npub == entry.connection.signerNpub else { return }
                runtime.writeActivity.resume()
            }
            if isUnlocked, !runtime.writeActivity.isEnabled {
                try await runtime.sync.identity.requireSigner(npub: entry.connection.signerNpub)
                try await runtime.store.writer.resetInterruptedSends()
                try await runtime.store.writer.resetInterruptedWrites()
                try Task.checkCancellation()
                try runtime.activity.check(lease)
                guard entry.enabled, entry.runtime === runtime, runtime.accessValidated,
                      isUnlocked, identity.npub == entry.connection.signerNpub else { return }
                runtime.writeActivity.resume(until: deadline)
                runtime.transferQueue?.start()
                // An earlier send may have reached the closed write gate before validation/unlock
                // finished. Resume the durable queues now, without waiting for another network event.
                await runtime.outbox.kick(entry.connection, force: true)
                await runtime.writes.kick(entry.connection, force: true)
                await runtime.personalInbox?.kickIfNeeded(force: true)
                #if !GRANDPARENT_CHAT
                refreshPrivateSites(entry)
                #endif
            }
        }
        var stage = "access"
        let task = Task { @MainActor in
            do {
                // The engine shares runtime.activity; it was resumed synchronously above.
                // Recheck its captured generation before any queued startup can touch the network.
                try Task.checkCancellation()
                try runtime.activity.check(lease)
                guard entry.enabled, entry.runtime === runtime else { return }
                if useRememberedConfirmation,
                   let deadline = try? await runtime.store.reader.rememberedWorkspaceWriteDeadline(boundary: entry.boundary,
                                                                                                  authority: runtime.writeAuthority),
                   let listed = try? await runtime.store.reader.workspaces(connectionId: entry.connection.id),
                   listed.contains(where: { $0.id == entry.workspace.id && $0.appNpub == entry.workspace.appNpub }) {
                    try runtime.activity.check(lease)
                    guard entry.enabled, entry.runtime === runtime else { return }
                    runtime.accessValidated = true
                    try await openWrites(lease: lease, rememberedUntil: deadline)
                }
                if let fresh = runtime.coreRuntime {
                    stage = "app-catch-up"
                    try await runtime.engine.perform("core-journal", priority: .visible) { try await fresh.catchUp() }
                    try runtime.activity.check(lease)
                    guard entry.enabled, entry.runtime === runtime else { return }
                    runtime.accessValidated = true; runtime.validated = true
                    runtime.lastStartupFailure = nil
                    try await openWrites(lease: lease)
                    return
                }
                if needsValidation {
                    // Revalidate even when this cold activation could use its remembered confirmation.
                    let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(entry.connection.origin), transport: runtime.sync.transport,
                                                          signer: runtime.sync.identity))
                    let accessible = try await runtime.engine.perform("resume-access:\(entry.workspace.id)", priority: .visible) { try await api.workspaces() }
                    try Task.checkCancellation()
                    try runtime.activity.check(lease)
                    guard entry.enabled, runtime.activity.isEnabled else { return }
                    guard accessible.contains(where: { $0.id == entry.workspace.id && $0.appNpub == entry.workspace.appNpub }) else {
                        runtime.writeActivity.pause()
                        try await runtime.store.writer.forgetWorkspaceWrites(workspaceId: entry.workspace.id, activity: runtime.activity, lease: lease)
                        await runtime.pause()
                        try await runtime.store.writer.replaceWorkspaces(connectionId: entry.connection.id, [])
                        runtime.fileCache.purge(workspaceId: entry.workspace.id)
                        notice = "Access to \(entry.workspace.label) is no longer available."
                        return
                    }
                    runtime.accessValidated = true
                    try? await runtime.store.writer.rememberWorkspaceWrites(boundary: entry.boundary, authority: .typedMembership,
                                                                            activity: runtime.activity, lease: lease)
                    await runtime.sync.accessEpochChanged(entry.connection, entry.workspace)
                    stage = "write-open"
                    try await openWrites(lease: lease)
                    stage = "catch-up"
                    let catchUp = try await runtime.sync.catchUpEventsAndWait(entry.connection, entry.workspace, priority: .visible)
                    try runtime.activity.check(lease)
                    if catchUp.accessLost {
                        // Authority was withdrawn after sends opened: fence them again before anything else can post.
                        runtime.writeActivity.pause()
                        runtime.accessValidated = false
                        runtime.validated = false
                        try? await runtime.store.writer.forgetWorkspaceWrites(workspaceId: entry.workspace.id, activity: runtime.activity, lease: lease)
                        return
                    }
                    guard entry.enabled, runtime.activity.isEnabled else { return }
                    stage = "refresh"
                    await runtime.sync.refreshInbox(entry.connection, entry.workspace, priority: .background, force: force)
                    await runtime.sync.refreshWorkspace(entry.connection, entry.workspace, priority: .background, force: force)
                    guard entry.enabled, runtime.activity.isEnabled else { return }
                    runtime.validated = true
                }
                stage = "write-open"
                try await openWrites(lease: lease)
                runtime.lastStartupFailure = nil
                runtime.resumeRetry?.cancel(); runtime.resumeRetry = nil
                runtime.resumeFailures = 0
            } catch {
                guard entry.enabled, entry.runtime === runtime, (try? runtime.activity.check(lease)) != nil else { return }
                if !(error is CancellationError), !ConnectionFailure.isTransient(error) {
                    runtime.writeActivity.pause()
                    runtime.accessValidated = false
                    runtime.validated = false
                    try? await runtime.store.writer.forgetWorkspaceWrites(workspaceId: entry.workspace.id, activity: runtime.activity, lease: lease)
                }
                if !(error is CancellationError) { runtime.lastStartupFailure = Self.startupFailureSummary(error, stage: stage) }
                if !(error is CancellationError) { notice = "\(entry.workspace.label) could not reconnect: \(error.localizedDescription)" }
                // Validation retries independently of cached reads and retained sends. A remembered
                // write lease survives only a transient failure and still expires at its recorded deadline.
                if ConnectionFailure.isTransient(error), entry.enabled, entry.runtime === runtime,
                   runtime.activity.isEnabled, runtime.resumeFailures < SyncBackoff.readRetries {
                    runtime.resumeFailures += 1
                    runtime.resumeRetry?.cancel()
                    let delay = SyncBackoff.delay(failures: runtime.resumeFailures, random: 0.5)
                    runtime.resumeRetry = Task { @MainActor [weak self, weak entry, weak runtime] in
                        do { try await Task.sleep(for: delay) } catch { return }
                        guard let self, let entry, let runtime, entry.enabled,
                              entry.runtime === runtime, runtime.startRevision == revision,
                              runtime.activity.isEnabled, !Task.isCancelled else { return }
                        runtime.resumeRetry = nil
                        await self.resumeWorkspace(entry)
                    }
                }
            }
        }
        runtime.starting = task
        await task.value
        if runtime.startRevision == revision { runtime.starting = nil }
    }

    /// Stage, HTTP status and Tower's error code only; nothing that could name a record, person or message.
    nonisolated static func startupFailureSummary(_ error: Error, stage: String) -> String {
        func safe(_ text: String?) -> String {
            String((text ?? "none").filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(40))
        }
        switch error {
        case TowerError.http(let status, let code, let area): return "stage=\(stage) http=\(status) code=\(safe(code)) route=\(safe(area))"
        case let url as URLError: return "stage=\(stage) network=\(url.code.rawValue)"
        default: return "stage=\(stage) error=\(safe(String(describing: type(of: error))))"
        }
    }

    private func pauseAllWorkspaces() async {
        for entry in workspaceEntries { entry.runtime?.writeActivity.pause(); entry.runtime?.activity.pause() }
        for entry in workspaceEntries { await entry.runtime?.pause() }
        for discovery in connectionDiscoveries.values { await discovery.engine.pause() }
    }

    func toggleWorkspaceCollapsed(_ entry: EnabledWorkspaceEntry) {
        entry.collapsed.toggle()
        if entry.collapsed { preferences?.collapsed.insert(entry.id) } else { preferences?.collapsed.remove(entry.id) }
        Task { await persistWorkspacePreferences() }
    }

    func moveWorkspace(_ entry: EnabledWorkspaceEntry, offset: Int) {
        guard let index = workspaceEntries.firstIndex(where: { $0 === entry }) else { return }
        let destination = min(max(0, index + offset), workspaceEntries.count - 1)
        workspaceEntries.swapAt(index, destination)
        preferences?.order = workspaceEntries.map(\.id)
        Task { await persistWorkspacePreferences() }
    }

    func setWorkspaceColour(_ entry: EnabledWorkspaceEntry, colour: WorkspaceColour) {
        entry.colour = colour; preferences?.colours[entry.id] = colour
        Task { await persistWorkspacePreferences() }
    }

    func toggleScopeCollapsed(entry: EnabledWorkspaceEntry, scopeId: String) {
        guard entry.enabled, let store = entry.runtime?.store else { return }
        var collapsed = entry.navigation.collapsed
        if collapsed.contains(scopeId) { collapsed.remove(scopeId) } else { collapsed.insert(scopeId) }
        let key = WorkspaceSync.collapsedKey(connectionId: entry.connection.id, workspaceId: entry.workspace.id)
        let encoded = String(decoding: (try? JSONEncoder().encode(collapsed.sorted())) ?? Data("[]".utf8), as: UTF8.self)
        Task { try? await store.writer.setState(key, encoded) }
    }
}
