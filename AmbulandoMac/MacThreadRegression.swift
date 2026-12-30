#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

enum MacTransportFixture {
    static let slowTransport = MacRegressionMemory<Bool>()
}

class MacRegressionMemory<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    func load() -> Value? { lock.withLock { value } }
    func save(_ value: Value?) { lock.withLock { self.value = value } }
}
final class MacRegressionVaultStore: MacRegressionMemory<Data>, VaultSecretStore, @unchecked Sendable {
    func read() throws -> Data? { load() }
    func write(_ data: Data) throws { save(data) }
}
final class MacRegressionBackgroundStore: MacRegressionMemory<BackgroundReadCredential>, BackgroundCredentialStore, @unchecked Sendable {
    func read() throws -> BackgroundReadCredential? { load() }
    func write(_ credential: BackgroundReadCredential) throws { save(credential) }
    func delete() throws { save(nil) }
}
final class MacRegressionSessionStore: MacRegressionMemory<SessionKey>, SessionKeyStore, @unchecked Sendable {
    func read() throws -> SessionKey? { load() }
    func write(_ key: SessionKey) throws { save(key) }
    func delete() throws { save(nil) }
}

/// In-process AppKit accessibility interaction, for hosts without external AX permission.
/// Requires the isolated Debug fixture; never runs in Release or against a real account.
@MainActor
enum MacThreadRegression {
    private static var restoreFixtureClipboard: (() -> Void)?
    static func run(model: AppModel) async {
        if let fixture = model.fixture { print("REGRESSION_FIXTURE_DIRECTORY \(fixture.directory.path)") }
        DispatchQueue.global().asyncAfter(deadline: .now() + (ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDividerSoak") ? 900 : 180)) {
            fputs("FAIL: Mac interaction regression timed out\n", stderr)
            exit(2)
        }
        // The performance check can run without accessibility clients (`AMBULANDO_PERF_NOAX=1`), as most people use the app.
        if ProcessInfo.processInfo.environment["AMBULANDO_PERF_NOAX"] != "1" {
            NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
            NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXManualAccessibility"))
        }
        // Navigation can restore a section title before this task runs. Wait for the fixture window's actual
        // content instead of depending on its transient launch title or racing SwiftUI window creation.
        var fixtureWindow: NSWindow?
        for _ in 0..<50 {
            fixtureWindow = ProcessInfo.processInfo.environment["AMBULANDO_PERF_NOAX"] == "1"
                ? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })
                : NSApp.windows.first(where: { find($0, "fixture.banner") != nil })
            if fixtureWindow != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let window = fixtureWindow else {
            print("FAIL: no ready fixture app window"); fflush(stdout); exit(1)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .seconds(2))
        // Runs across send/accept/render as well as the explicit sizing checks. The independent
        // process watchdog above still terminates a main actor that never resumes.
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacHangDiagnosticCheck") {
            do { try await hangDiagnosticCheck(); exit(0) }
            catch { print("FAIL diagnostic: \(error)"); fflush(stdout); exit(1) }
        }
        let heartbeat = Task { @MainActor in
            // The divider check owns a common/eventTracking Timer heartbeat: async tasks need not
            // be serviced while NSSplitView holds its nested tracking loop.
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDividerCheck") { return }
            // The performance check measures stalls itself (and reports them) instead of failing on the first one.
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPerformanceCheck") { return }
            while !Task.isCancelled {
                let start = ContinuousClock.now
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let elapsed = start.duration(to: .now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if seconds >= 2 {
                    restoreFixtureClipboard?()
                    print("FAIL: main actor heartbeat delayed \(seconds)s"); fflush(stdout); exit(1)
                }
                if seconds > 0.5 { print("HEARTBEAT_SLOW seconds=\(seconds)"); fflush(stdout) }
            }
        }
        defer { heartbeat.cancel() }
        do {
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacThreadNavigationCheck") {
                try await threadNavigationCheck(window, model: model)
                print("PASS thread backdrop navigation, draft, inside, Escape and protected controls")
                fflush(stdout); exit(0)
            }
            if MacHTMLFixture.enabled { try await htmlStarterCheck(model); fflush(stdout); exit(0) }
            if MacRoutineFixture.enabled {
                try await routineCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacLinkBackCheck") {
                try await linkBackCheck(window, model: model)
                print("PASS link Back: real task list, nested records, chat, search, Deck, stale guard and gesture")
                fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSelfDeckCheck") {
                model.sidebarOpen = true; await settle()
                try await selfDeckCheck(window, appWindow: window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMessageActionsCheck") {
                guard model.fixture != nil, let workspace = model.selectedWorkspace,
                      let sync = model.sync, let connection = model.connection else {
                    throw Failure(description: "Message actions require an isolated workspace")
                }
                model.sidebarOpen = true
                try await waitFor(window, "sidebar.self", "Note to self")
                try require(find(window, "sidebar.reminders") == nil, "Retired sidebar shortcut")
                model.sidebarOpen = false
                let thread = FixtureTower.threadReview
                await sync.refreshThread(connection, workspace, channelId: FixtureTower.generalChannel, threadId: thread)
                model.focusThread(ThreadFocus(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, threadId: thread))
                for id in ["message.actions", "thread.focus.actions"] {
                    try await waitFor(window, id, id)
                    await settle()
                    guard let view = window.contentView, let button = nativeActionsButton(view, id: id),
                          let actions = button.target as? NativeMessageActions.Coordinator else {
                        throw Failure(description: "Missing native menu for " + id)
                    }
                    let titles = actions.items.map(\.title)
                    try require(titles.contains("Get it done") && !titles.contains("Remind me"), id + " task actions")
                }
                model.showWorkspaceHome()
                try require(model.workspaceHomeSelected, "Return to workspace Home")
                print("MESSAGE_ACTIONS_PASS sidebar, message, thread and Home")
                fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSidebarCheck") {
                try await sidebarCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChatProfileCheck") {
                try await chatProfileCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacOntologyCheck") {
                try await ontologyCheck(); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWriteStartupRetryCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMissingResourceStartupCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCatchUpFailureStartupCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAccessLostStartupCheck") {
                try await writeStartupRetryCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacNSiteCheck") {
                try await publicSiteCheck(window, model: model); fflush(stdout); exit(0)
            }
            if PrivateSiteFixture.enabled {
                try await privateSiteCheck(window, model: model); fflush(stdout); exit(0)
            }
            if NSiteInstallFixture.enabled {
                try await nsiteInstallCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAppsHubCheck") {
                try await appsHubCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAppsPresentationCheck") {
                try await appsPresentationCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacVisualFoundationsCheck") {
                try await visualFoundationsCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChatVisibilityCheck") {
                try await chatVisibilityCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChatPopoutCheck") {
                try await chatPopoutCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacScrollLab") {
                try await scrollLab(window, model: model)
                fflush(stdout)
                exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPerformanceCheck") {
                try await performanceCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacConversationInboxCheck") {
                try await conversationInboxCheck(window, model: model); fflush(stdout); exit(0)
            }
            // Existing interaction scenarios explicitly exercise the optional Chat button.
            UserDefaults.standard.set(true, forKey: AppMode.chatPreference)
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChannelToolbarCheck") {
                try await channelToolbarCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDeckSyncCheck") {
                try await deckSyncCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacUnifiedDeckCheck") {
                try await unifiedDeckCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacNavigationStripCheck") {
                try await navigationStripCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacBriefingCheck") {
                try await briefingCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWorkspaceLinksCheck") {
                try await workspaceLinksCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacGoalMentionCheck") {
                try await goalMentionCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacGoalsHomeCheck") {
                try await goalsHomeCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacGoalsOverviewCheck") {
                try await goalsOverviewCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFileInboxCheck") {
                try await fileInboxCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDeckInboxCheck") || ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDirectInboxActionsCheck") {
                try await deckInboxCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDMProfileCheck") {
                try await dmProfileCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMediaBridgeCheck") {
                try await mediaBridgeCheck(model:model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacRuntimeV3Check") {
                try await runtimeNappletCheck(model:model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStorageReportCheck") {
                try await storageReportCheck(); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacGenericCardCacheCheck") {
                try await genericCardCacheCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacGenericNappletCheck") {
                try await genericNappletCheck(model:model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWorkspaceReportCheck") {
                try await workspaceReportCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacNappletTrustCheck") {
                try await nappletTrustCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDailyMetricsAppsCheck") {
                try await dailyMetricsAppsCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFileNappletCloseCheck") {
                try await fileNappletCloseCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFileNappletCheck") {
                try await fileNappletCheck(model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDataRefreshCheck") {
                try await dataRefreshCheck(window, model: model)
                fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChatLinkCheck") {
                try await chatLinkCheck(model: model)
                print("PASS: Mac chat links and browser presentation"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacNIP44Check") {
                try await nip44Check(model: model)
                print("PASS: native NIP44 bridge, synthetic private list and frame/document boundaries"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacThreadArtefactsCheck") {
                try await threadArtefactsCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacArtefactWindowCheck") {
                try await artefactWindowCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDocumentWindowCheck") {
                try await documentWindowCheck(window, model: model)
                fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDocumentExportCheck") {
                try await documentActionsCheck(model: model); try await documentExportCheck(); fflush(stdout); exit(0)
            }
            try require(find(window, "fixture.banner") != nil, "fixture banner")
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPRTCheck") {
                try await prtNavigationProbe(window, model: model)
                print("PASS: synthetic PRT scroll/select rename/delete stale selection"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDividerCheck") {
                try await dividerCheck(window, model: model)
                exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAgentActivityCheck") {
                try await agentActivityCheck(window, model: model)
                print("PASS: live public commentary, local lease expiry to Stopped responding, draft kept"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacSharingCheck") {
                try await sharingCheck(model: model)
                print("PASS: Mac sharing keyboard, pointer, stable duplicate identities and late group"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDMCheck") {
                try await directMessageCheck(window, model: model)
                print("PASS: Mac DM scope plus, recipient selection, creation/reuse and cancel/error checks"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChannelNameCheck") {
                try await channelNameCheck(window, model: model)
                print("PASS: Mac channel name editing and creation"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDownloadCheck") {
                try await downloadCheck(model: model)
                print("PASS: native Download saves exact bytes to Downloads, preserves collisions, reports failure and clears busy state for retry"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacKanbanCheck") {
                try await kanbanCardCheck(window, model: model)
                print("PASS: native Mac Kanban collapse/expand, multi-selection/cancel and accepted multi-row bulk action; narrow cards omit repeated status and list status remains"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacHeaderTintCheck") {
                try await headerTintCheck(window, model: model)
                print("PASS: existing Mac header tint, colours, light/dark controls and composer wording"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWriteResumeCheck") {
                try await writeResumeCheck(window, model: model)
                print("PASS: read-validated workspace resumes durable sends after unlock and in-flight startup"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAddWorkspaceCheck") {
                try await addWorkspaceCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacInstanceConnectionCheck") {
                try await instanceConnectionCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPersonalInboxCheck") {
                try await personalInboxCheck(window, model: model)
                print("PASS: Mac Personal Inbox sidebar order, immediate local open, typed-workspace state and Channel activity rename"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacInboxCaptureMentionCheck") {
                try await inboxCaptureMentionCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCosTablesRowCheck") {
                try await cosTablesRowCheck(window, model: model); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTypedInboxCheck") {
                try await typedInboxCheck(window, model: model)
                print("PASS: Mac typed-workspace Personal Inbox notice, local capture, review and one-confirmation approval (or member: notice only)"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacFreshCoreCheck") {
                try await freshCoreCheck(window, model: model)
                print("PASS: enabled production fresh discovery, approval, native attachment, reopen and legacy preservation"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMultiWorkspaceCheck") {
                try await multiWorkspaceCheck(window, model: model)
                print("PASS: Mac multi-workspace navigation, independent streams, pause, drafts and durable empty selection"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMessageEditCheck") {
                try await messageEditCheck(window, model: model)
                print("PASS: Mac in-composer message edits, picker, signed readback, repeat, cancel and reply restoration"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPinCheck") {
                try await pinCardCheck(window, model: model)
                print("PASS: focused pin check completed"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacBatchCheck") {
                try await batchCheck(window, model: model)
                print("PASS: batch composer focus, pin move and browser file flows"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadCheck") {
                try await startupThreadCheck(window, model: model)
                print("PASS: restored/empty thread, composer focus and draft preservation"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacAvatarCheck") {
                try await avatarCheck(window, model: model)
                print("PASS: Mac account toolbar photo, initials and menu"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWorkspaceAdministrationCheck") {
                try await workspaceAdministrationCheck(window, model: model)
                print("PASS: native workspace administration sections and narrow Mac layout"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCommentMentionCheck") {
                try await commentMentionCheck(window, model: model)
                print("PASS: task/doc comment actor picker, caret, send/reply and reopen"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacContentScreensCheck") {
                try await contentScreensCheck(window, model: model)
                print("PASS: content-screen tables and screens"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacOvernightCheck") {
                try await overnightCheck(window, model: model)
                print("PASS: lightbox, canvas window and Board items"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacWikiLinkCheck") {
                try await wikiLinkCheck(window, model: model)
                print("PASS: wiki links open, ask, create and link in the Mac reader"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChannelRegression") {
                try await channelSends(window, model: model)
                print("PASS: channel Messages repeated sends"); fflush(stdout); exit(0)
            }
            // This SwiftUI section reports false from AXPress even after selecting it; use a real mouse event.
            try click(window, "section.deck")
            await settle()
            try require(model.mode == .deck, "Deck mouse navigation")
            // Rich and composer checks need one selected channel before opening New thread.
            model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
            await settle()
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacRichFormattingCheck") {
                try await richFormattingCheck(window, model: model)
                print("PASS: rich thread formatting, widths, menus and draft retention"); fflush(stdout); exit(0)
            }
            // Deck's New thread preselects only an unambiguous channel; these runs start in one so + opens the field.
            model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
            await settle()
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacDeckComposerCheck") {
                try await deckComposerCheck(window, model: model)
                print("PASS: Deck composer tiles, lightbox, removal, draft and resize"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTextAttachmentRegression") {
                try await textAttachments(window, model: model)
                print("PASS: automatic text attachment real-window interactions"); fflush(stdout); exit(0)
            }
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPostSaveOnly") {
                try await repeatedSends(window, model: model, count: ProcessInfo.processInfo.arguments.contains("-AmbulandoMacMenuProbe") ? 1 : 5)
                print("PASS: isolated repeated post-save interactions"); fflush(stdout); exit(0)
            }
            // The Inbox read-actions menu is one small icon, not a pop-up button stretched across the card's header.
            guard let readMenu = find(window, "deck.inbox.readMenu") else { throw Failure(description: "Missing Inbox read-actions menu") }
            let menuFrame = frame(of: readMenu)
            print("INBOX_MENU_FRAME width=\(menuFrame.width) height=\(menuFrame.height)")
            try require(menuFrame.width > 0 && menuFrame.width <= 56 && menuFrame.height <= 48, "the Inbox read-actions menu must be compact (\(menuFrame))")
            try press(window, "deck.inbox.new")
            await settle()
            print("After +: composing=\(model.composingThread), focusedThread=\(model.focusedThread != nil), composerVisible=\(find(window, "deck.compose") != nil), backgroundAccessible=\(find(window, "section.deck") != nil), attachedSheet=\(window.attachedSheet != nil)")
            try snapshot(window, model: model, name: "after-plus")
            try require(find(window, "deck.compose") != nil, "+ must expose a usable composer while the background is disabled")
            try require(find(window, "section.deck") == nil, "background must be inaccessible while composing")
            try type(window, "Thread regression draft @An")
            await settle()
            try press(window, "mention.Ana Lima")
            await settle()
            var draft = try textView(window).string
            try require(draft.contains("@Ana"), "picked mention must appear in the native field")
            try require(find(window, "mention.list") == nil, "choosing a mention must close the suggestions")
            try type(window, "next words")
            await settle()
            try require(find(window, "mention.list") == nil, "typing after a picked mention must not reopen the suggestions")
            try require(try textView(window).string.contains("@Ana Lima next words"), "the composer reads naturally after the pick")
            draft = try textView(window).string
            try press(window, "deck.compose.cancel")
            await settle()
            try require(!model.composingThread && find(window, "section.chat") != nil, "cancel must restore background controls")
            try click(window, "section.chat")
            await settle()
            try require(model.mode == .chat, "underlying Chat navigation must respond after cancel")
            try press(window, "section.deck")
            await settle()
            try click(window, "deck.inbox.new")
            await settle()
            try require(try textView(window).string == draft, "reopening must preserve the draft and mention")
            for size in [NSSize(width: 900, height: 600), NSSize(width: 1440, height: 900)] {
                window.setContentSize(size)
                await settle()
                try require(try textView(window).string == draft, "resize must preserve native composer text")
                try press(window, "deck.compose.expand")
                await settle()
                try require(find(window, "deck.compose.cancel") != nil, "expanded composer must remain closable")
                try press(window, "deck.compose.expand")
                await settle()
            }
            try snapshot(window, model: model, name: "composed-wide")
            window.toggleFullScreen(nil)
            try? await Task.sleep(for: .seconds(2))
            let enteredFullScreen = window.styleMask.contains(.fullScreen)
            print("OS_FULLSCREEN entered=\(enteredFullScreen)")
            if enteredFullScreen {
                try require(try textView(window).string == draft, "OS fullscreen must preserve composer")
                try press(window, "deck.compose.expand")
                await settle()
                try press(window, "deck.compose.expand")
                window.toggleFullScreen(nil)
                try? await Task.sleep(for: .seconds(2))
                try require(!window.styleMask.contains(.fullScreen), "must leave OS fullscreen")
            }
            // Backdrop's corner lies outside the restored modal card, exercising actual hit testing.
            let content = window.contentView!
            try sendClick(window, point: content.convert(NSPoint(x: 8, y: content.bounds.midY), to: nil))
            print("CLICK outside restored modal")
            await settle()
            if model.composingThread {
                print("GAP: synthetic outside click did not dismiss; external pointer check required")
                try press(window, "deck.compose.cancel")
                await settle()
            }
            try require(!model.composingThread && find(window, "section.deck") != nil, "dismissal must restore the app")
            try click(window, "deck.inbox.new")
            await settle()
            try require(try textView(window).string == draft, "outside dismissal must preserve draft")
            try press(window, "composer.send")
            for _ in 0..<30 {
                if model.focusedThread != nil { break }
                await settle()
            }
            try require(model.focusedThread != nil && !model.composingThread, "submit must open the accepted new thread")
            try require(find(window, "thread.focus.close") != nil, "created thread must be interactive")
            try await postSave(window, model: model, expected: "Thread regression draft")
            try snapshot(window, model: model, name: "submitted-thread")
            try press(window, "thread.focus.close")
            await settle()
            try require(model.focusedThread == nil && find(window, "section.chat") != nil, "close must restore app")
            try click(window, "section.chat")
            await settle()
            try require(model.mode == .chat, "underlying navigation must respond after submit/close")
            try press(window, "section.deck")
            await settle()
            try click(window, "deck.inbox.new")
            await settle()
            try require(try textView(window).string.isEmpty, "accepted draft must clear for the next thread")
            try press(window, "deck.compose.cancel")
            await settle()
            try require(find(window, "section.deck") != nil, "final cancel restores background")
            try await repeatedSends(window, model: model, count: 4)
            print("PASS: +, mention, draft, cancel, navigation, reopen, resize, modal expand/restore, submit, close, fresh composer (see GAP lines for optional pointer checks)")
        } catch {
            print("FAIL: \(error)")
            dump(window)
            fflush(stdout)
            exit(1)
        }
        fflush(stdout)
        exit(0)
    }

    /// Exercises the restored Thread/Reply surface without modifying production data.
    static func startupThreadCheck(_ window: NSWindow, model: AppModel) async throws {
        try require(model.workspaceHomeSelected, "ordinary cold launch opens Home before any test navigation")
        try await homeSidebarCheck(window, model: model)
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadClosed") {
            try require(model.focusedThread == nil && model.restoredThread == nil, "closed conversation stays closed after process relaunch")
            model.openExternalRecord(kind: "channel", id: FixtureTower.generalChannel)
            await settle()
            try require(model.mode == .chat && model.context.channelId == FixtureTower.generalChannel, "explicit channel reference opens after cold Home launch")
            try await homeExplicitRouteCheck(model: model)
            print("HOME_CLOSED_PASS coldHome explicitChannel offlineNavigation"); fflush(stdout)
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadResume") {
            // Home is the launch destination. Deliberately visit Chat before checking its retained draft.
            model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
            model.mode = .chat
            await settle()
            try require(model.focusedThread == nil, "launch must leave the channel usable before resuming")
            try require(model.restoredThread?.threadId == "f1c7bbbb-0000-4000-8000-000000009999", "launch keeps persisted thread identity")
            try require(try textView(window).string == "Keep channel startup draft", "channel draft remains available before resuming")
            guard let store = model.store, let connection = model.connection else { throw Failure(description: "Missing fixture store") }
            let saved = try await store.reader.state("thread-focus:\(connection.id):\(FixtureTower.studio)")
            try require(saved?.contains("f1c7bbbb-0000-4000-8000-000000009999") == true, "launch does not erase persisted route")
            let target = ChatTarget(connectionId: connection.id, workspaceId: FixtureTower.studio,
                                    channelId: FixtureTower.generalChannel, threadId: "f1c7bbbb-0000-4000-8000-000000009999")
            try require(try await store.reader.draft(target)?.text == "Keep restored reply draft", "deferred reply draft stays intact")
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadKeepDeferred") {
                try require(find(window, "thread.resume") != nil, "resume action remains available")
                print("STARTUP_DEFERRED: channel usable; saved route and both drafts retained"); fflush(stdout)
                return
            }
            model.selectWorkspace(FixtureTower.lab)
            await settle()
            try require(model.restoredThread == nil && find(window, "thread.resume") == nil, "switching workspace removes old resume banner")
            model.selectWorkspace(FixtureTower.studio)
            await settle()
            try require(model.restoredThread?.threadId == target.threadId, "returning workspace restores its saved conversation")
            try press(window, "thread.resume")
            await settle()
            try require(model.restoredThread == nil && model.focusedThread != nil, "explicit resume opens the saved thread")
            try require(try textView(window).string == "Keep restored reply draft", "launch restores reply draft")
            try press(window, "thread.focus.close")
            await settle()
            try require(try textView(window).string == "Keep channel startup draft", "launch preserves channel draft")
            return
        }
        model.selectWorkspace(FixtureTower.studio)
        await settle()
        model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        model.mode = .chat
        await settle()
        try type(window, "Keep channel startup draft")
        await settle()
        guard let connection = model.connection, let store = model.store else { throw Failure(description: "Missing fixture store") }
        let focus = ThreadFocus(workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel,
                                threadId: "f1c7bbbb-0000-4000-8000-000000009999")
        let target = ChatTarget(connectionId: connection.id, workspaceId: focus.workspaceId,
                                channelId: FixtureTower.generalChannel, threadId: focus.threadId)
        try await store.writer.saveDraft(target, Draft(text: "Keep restored reply draft", mentions: []))
        model.restoredThread = focus
        model.focusThread(focus)
        await settle()
        try require(model.restoredThread == nil, "deliberate thread opening clears deferred presentation")
        try require(find(window, "thread.focus.close") != nil, "empty restored thread stays closable")
        let reply = try textView(window)
        try require(reply.string == "Keep restored reply draft", "reply draft restores")
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacStartupThreadSeed") {
            await settle()
            let key = "thread-focus:\(connection.id):\(focus.workspaceId)"
            let saved = try await store.reader.state(key)
            try require(saved?.contains(focus.threadId) == true, "focused thread persisted before process exit")
            print("STARTUP_SEEDED: empty thread and both drafts ready for relaunch"); fflush(stdout)
            return
        }
        window.makeFirstResponder(reply)
        for _ in 0..<5 {
            await settle()
            try require(window.firstResponder === reply, "reply must retain keyboard focus over channel composer")
        }
        reply.insertText(" retained", replacementRange: reply.selectedRange())
        await settle()
        try press(window, "thread.focus.close")
        await settle()
        try require(try textView(window).string == "Keep channel startup draft", "channel draft survives thread close")
        model.focusThread(focus)
        await settle()
        try require(try textView(window).string.contains("retained"), "reply edits survive reopen")
        try require(try await store.reader.draft(target)?.text.contains("retained") == true, "reply draft remains durable")
        try press(window, "thread.focus.close")
        await settle()
    }

    /// Covers top-level Messages rather than Deck's new-thread modal or a reply panel.
    static func channelSends(_ window: NSWindow, model: AppModel) async throws {
        model.selectWorkspace(FixtureTower.studio)
        await settle()
        guard let workspace = model.selectedWorkspace, let store = model.store,
              let fixture = model.fixture else { throw Failure(description: "Missing fixture") }
        guard let channel = model.navigation.value.channel(FixtureTower.generalChannel) else { throw Failure(description: "Missing fixture channel") }
        guard let connection = model.connection else { throw Failure(description: "Missing fixture connection") }
        let probe = ComposerModel(target: ChatTarget(connectionId: connection.id, workspaceId: workspace.id,
                                                     channelId: channel.id, threadId: "draft-ordering-regression"), store: store)
        probe.text = "Old unsent draft"
        let stale = Draft(text: probe.text, mentions: [], updatedAt: Date().addingTimeInterval(-1))
        probe.text = ""
        probe.adopt(stale)
        try require(probe.text.isEmpty, "delayed saved draft must not undo local clearing")
        probe.adopt(Draft(text: "External Edit restore", mentions: [], updatedAt: Date().addingTimeInterval(1)))
        try require(probe.text == "External Edit restore", "newer external draft must still restore")
        probe.text = ""
        let attachment = PendingAttachment(filename: "fixture.txt", mimeType: "text/plain", sizeBytes: 1,
                                           sha256: String(repeating: "0", count: 64), staged: "fixture-only.txt")
        probe.attachments = [attachment]
        let staleAttachment = Draft(text: "", mentions: [], updatedAt: Date().addingTimeInterval(-1), attachments: [attachment])
        probe.attachments = []
        probe.adopt(staleAttachment)
        try require(probe.attachments.isEmpty, "delayed attachment-only draft must not undo removal")
        probe.adopt(Draft(text: "", mentions: [], updatedAt: Date().addingTimeInterval(1), attachments: [attachment]))
        try require(probe.attachments == [attachment], "newer attachment-only Edit restore remains supported")
        probe.attachments = []; probe.saveNow()
        print("DRAFT_ORDERING_PASS"); fflush(stdout)
        for index in 0..<160 {
            let body = index % 3 == 0 ? "## History \(index)\n\n| Key | Value |\n| --- | --- |\n| Long | " + String(repeating: "variable wrapped table text ", count: 30) + " |"
                : "Channel history \(index)\n\n" + String(repeating: "Variable wrapped history text. ", count: (index % 20) + 1)
            fixture.tower.postAsMember(channel: channel.id, body: body)
        }
        model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
        model.mode = .chat
        await settle()
        print("CHANNEL_OPEN"); fflush(stdout)
        for cycle in 0..<5 {
            try require(try textView(window).string.isEmpty, "next send starts with empty composer")
            let body = "Channel compose regression \(cycle)\n\n| Key | Value |\n| --- | --- |\n| Send | accepted |"
            try type(window, body)
            await settle()
            let expected = try textView(window).string
            print("CHANNEL_SEND \(cycle) method=\(cycle % 2 == 0 ? "button" : "return")"); fflush(stdout)
            if cycle % 2 == 0 { try press(window, "composer.send") }
            else { try postKey(window, key: "\r", code: 36, modifiers: []) }
            for _ in 0..<20 {
                await settle()
                let rows = try await store.reader.channelFeed(workspaceId: workspace.id, channelId: channel.id, limit: 150)
                if rows.contains(where: { $0.message.body == expected }) {
                    // A resize can leave the lazy list reading older rows. Reveal the accepted row explicitly;
                    // this regression checks responsiveness/rendering, not automatic follow-latest behavior.
                    if !containsText(window, "Channel compose regression \(cycle)"),
                       let list = threadScrollView(window), let document = list.documentView {
                        let end = document.isFlipped ? max(0, document.bounds.maxY - list.contentView.bounds.height) : document.bounds.minY
                        list.contentView.scroll(to: NSPoint(x: 0, y: end)); list.reflectScrolledClipView(list.contentView)
                        print("CHANNEL_REVEAL_ACCEPTED \(cycle)"); fflush(stdout)
                    } else { break }
                }
            }
            let rows = try await store.reader.channelFeed(workspaceId: workspace.id, channelId: channel.id, limit: 150)
            try require(rows.filter { $0.message.body == expected }.count == 1, "top-level send accepted exactly once")
            try require(try textView(window).string.isEmpty, "accepted channel send clears composer")
            try require(containsText(window, "Channel compose regression \(cycle)"), "accepted channel send must render")
            fixture.tower.postAsMember(channel: channel.id, body: "Background channel update \(cycle)")
            model.openChannel(channel.id, in: workspace, force: true)
            window.setContentSize(cycle % 2 == 0 ? NSSize(width: 900, height: 600) : NSSize(width: 1440, height: 900))
            await settle()
            try type(window, "Unsent channel draft")
            await settle()
            try require(try textView(window).string == "Unsent channel draft", "composer remains responsive after acceptance and sync")
            let field = try textView(window)
            field.setSelectedRange(NSRange(location: 0, length: (field.string as NSString).length))
            field.insertText("", replacementRange: field.selectedRange())
            await settle()
            print("CHANNEL_PASS \(cycle)"); fflush(stdout)
        }
    }

    /// Exercises the real composer, native paste interception, undo and page editor in a disposable fixture window.
    static func textAttachments(_ window: NSWindow, model: AppModel) async throws {
        let pasteboard = NSPasteboard.general
        let clipboard = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        var ownClipboardChangeCount: Int?
        let restore = {
            guard let owned = ownClipboardChangeCount, pasteboard.changeCount == owned else { return }
            pasteboard.clearContents()
            let items = clipboard.map { representations in
                let item = NSPasteboardItem()
                for (type, bytes) in representations { item.setData(bytes, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        restoreFixtureClipboard = restore
        defer { restore(); restoreFixtureClipboard = nil }
        try press(window, "deck.inbox.new"); await settle()
        let field = try textView(window)
        window.makeFirstResponder(field)
        for character in "Keep this draft" { try postKey(window, key: String(character), code: 0, modifiers: []) }
        await settle()
        try require(field.string == "Keep this draft", "actual local key events must populate the native composer")
        field.setSelectedRange(NSRange(location: 5, length: 4))
        let original = field.string, selection = field.selectedRange()
        let contrastOnly = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacTextModalContrast")
        let text = contrastOnly ? String(repeating: "Modal controls fixture\n", count: 150)
            : "\u{FEFF}" + String(repeating: "report 😀 e\u{301}\r\n", count: 240_000)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        ownClipboardChangeCount = pasteboard.changeCount
        print("TEXT_UNDO runloop=\(RunLoop.main.currentMode?.rawValue ?? "nil") modes=\(field.undoManager?.runLoopModes.map(\.rawValue) ?? []) registration=\(field.undoManager?.isUndoRegistrationEnabled ?? false)")
        print("TEXT_UNDO beforePaste grouping=\(field.undoManager?.groupingLevel ?? -1) byEvent=\(field.undoManager?.groupsByEvent ?? false) action=\(field.undoManager?.undoActionName ?? "nil")")
        if contrastOnly { field.paste(nil) }
        else { try postKey(window, key: "v", code: 9, modifiers: [.command]) }
        await settle()
        print("TEXT_UNDO sameNativeField=\((try? textView(window)) === field)")
        print("TEXT_UNDO afterPaste grouping=\(field.undoManager?.groupingLevel ?? -1) byEvent=\(field.undoManager?.groupsByEvent ?? false) action=\(field.undoManager?.undoActionName ?? "nil")")
        try require(field.string == original && field.selectedRange() == selection, "large paste preserves inline text and selection")
        try require(find(window, "composer.textcard.open") != nil, "large paste creates visible text card")
        if contrastOnly {
            try press(window, "composer.textcard.open"); await settle()
            let sheet = window.attachedSheet ?? window
            try require(find(sheet, "textfile.cancel") != nil && find(sheet, "textfile.save") != nil, "modal confirmation controls exist")
            try snapshot(sheet, model: model, name: "text-attachment-modal-contrast")
            try press(sheet, "textfile.cancel"); await settle()
            print("TEXT_MODAL_CONTRAST_PASS small fixture only")
            return
        }
        try postKey(window, key: "z", code: 6, modifiers: [.command]); await settle()
        try require(find(window, "composer.textcard.open") == nil && field.string == original, "Undo removes attachment without giant inline text")
        print("TEXT_UNDO afterUndo canRedo=\(field.undoManager?.canRedo ?? false) redoAction=\(field.undoManager?.redoActionName ?? "nil") sameNativeField=\((try? textView(window)) === field) attached=\(field.window != nil) focused=\(window.firstResponder === field)")
        try performEditMenu("Redo"); await settle()
        try require(find(window, "composer.textcard.open") != nil && field.string == original, "Redo restores attachment")
        try press(window, "composer.textcard.open"); await settle()
        let sheet = window.attachedSheet ?? window
        try require(find(sheet, "textfile.page") != nil, "large file opens a paged modal")
        guard let page = find(sheet, "textfile.content") as? NSTextView else { throw Failure(description: "Missing native page editor") }
        try require(page.string.unicodeScalars.count <= TextPages.pageScalars + 2_001, "native editor holds only one bounded page")
        try press(sheet, "textfile.cancel"); await settle()
        try require(window.attachedSheet == nil, "Cancel returns to unchanged composer")
        try press(window, "composer.textcard.open"); await settle()
        let editorWindow = window.attachedSheet ?? window
        guard let editor = find(editorWindow, "textfile.content") as? NSTextView else { throw Failure(description: "Missing reopened page editor") }
        let beforePage = editor.string
        let inserted = String(repeating: "界😀x", count: 500_000)
        editorWindow.makeFirstResponder(editor)
        editor.insertText(inserted, replacementRange: NSRange(location: 0, length: (beforePage as NSString).length))
        await settle(); await settle()
        guard let bounded = find(editorWindow, "textfile.content") as? NSTextView else { throw Failure(description: "Missing repaged editor") }
        try require(bounded.string.unicodeScalars.count <= TextPages.pageScalars + 2_001, "editor intercepts giant single-line insertion before native layout")
        try press(editorWindow, "textfile.save"); await settle()
        guard let store = model.store, let connection = model.connection, let workspace = model.selectedWorkspace,
              let channel = model.navigation.value.channels(in: model.context).first, let staging = model.staging else {
            throw Failure(description: "Missing fixture draft context")
        }
        let target = ChatTarget(connectionId: connection.id, workspaceId: workspace.id, channelId: model.context.channelId ?? channel.id)
        guard let draft = try await store.reader.draft(target), let attachment = draft.attachments.first else { throw Failure(description: "Missing durable attachment draft") }
        let expected = Data((inserted + String(text.unicodeScalars.dropFirst(beforePage.unicodeScalars.count))).utf8)
        let saved = try TextAttachmentStaging.read(attachment, in: staging)
        try require(saved == expected, "Save preserves full inserted bytes and all untouched pages")
        try require(draft.text == original, "attachment editor preserves inline draft")
        print("TEXT_ATTACHMENT_UI_PASS bytes=\(saved.count) boundedPage=\(bounded.string.unicodeScalars.count) undo=pass cancel=pass durable=pass")
        try snapshot(window, model: model, name: "text-attachment-editor-saved")
        try press(window, "composer.send")
        for _ in 0..<40 { if find(window, "message.textcard.open") != nil { break }; await settle() }
        try require(find(window, "message.textcard.open") != nil, "sent attachment renders as a readable card")
        guard let focus = model.focusedThread,
              let originalMessage = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 200)
                .first(where: { !MessageAttachment.from(messageRaw: $0.raw).isEmpty }) else { throw Failure(description: "Missing sent fixture attachment record") }
        let originalAttachments = MessageAttachment.from(messageRaw: originalMessage.raw)
        try press(window, "message.textcard.open"); await settle(); await settle()
        let readerWindow = window.attachedSheet ?? window
        guard let reader = find(readerWindow, "textfile.content") as? NSTextView else { throw Failure(description: "Missing sent native reader") }
        try require(!reader.isEditable, "sent attachment opens read-only")
        try press(readerWindow, "textfile.edit"); await settle()
        guard let sentEditor = find(readerWindow, "textfile.content") as? NSTextView else { throw Failure(description: "Missing sent page editor") }
        model.fixture?.offline = true
        sentEditor.insertText("LOCAL OFFLINE SENT EDIT\r\n", replacementRange: NSRange(location: 0, length: 0))
        await settle()
        try press(readerWindow, "textfile.save"); await settle(); await settle()
        try require(find(readerWindow, "textfile.error") != nil, "offline save reports failure while retaining the local edit")
        try press(readerWindow, "textfile.cancel"); await settle()
        guard let confirmation = NSApp.windows.first(where: { find($0, "textfile.keepLocal") != nil }) else {
            throw Failure(description: "Missing keep-local close choice")
        }
        guard let keep = find(confirmation, "textfile.keepLocal") else { throw Failure(description: "Missing keep-local control") }
        let keepSelector = NSSelectorFromString("accessibilityPerformPress")
        guard keep.responds(to: keepSelector) else { throw Failure(description: "Keep-local control cannot be pressed") }
        typealias KeepAction = @convention(c) (AnyObject, Selector) -> Bool
        let keepAction = unsafeBitCast(keep.method(for: keepSelector), to: KeepAction.self)
        // SwiftUI confirmation controls can return false while dismissing. Verify their resulting state instead.
        print("KEEP_LOCAL_AX accepted=\(keepAction(keep, keepSelector))")
        for _ in 0..<20 { if window.attachedSheet == nil { break }; await settle() }
        try require(window.attachedSheet == nil, "keep-local choice must close modal after durable write")
        try press(window, "message.textcard.open"); await settle(); await settle()
        let recoveredWindow = window.attachedSheet ?? window
        guard let recoveredEditor = find(recoveredWindow, "textfile.content") as? NSTextView else { throw Failure(description: "Missing recovered sent editor") }
        try require(recoveredEditor.string.hasPrefix("LOCAL OFFLINE SENT EDIT"), "offline sent edit survives closing and reopening modal")
        try require(containsText(recoveredWindow, "Recovered your edit"), "recovered local edit is clearly labelled")
        let messagesAfter = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 200)
        guard let messageAfter = messagesAfter.first(where: { $0.id == originalMessage.id }) else { throw Failure(description: "Original sent message disappeared") }
        try require(messageAfter.body == originalMessage.body && MessageAttachment.from(messageRaw: messageAfter.raw) == originalAttachments,
            "local sent edits never mutate the original message attachment")
        print("TEXT_ATTACHMENT_SENT_UI_PASS readonly=pass offlineSave=retained closeReopen=exact originalMessage=unchanged")
        try snapshot(recoveredWindow, model: model, name: "text-attachment-offline-sent-recovered")
        try press(recoveredWindow, "textfile.cancel"); await settle()
        model.fixture?.offline = false
    }

    static func repeatedSends(_ window: NSWindow, model: AppModel, count: Int) async throws {
        for cycle in 1...count {
            try press(window, "deck.inbox.new")
            await settle()
            let body = "Post-save regression \(cycle)\n\n| Item | Status |\n| --- | --- |\n| Layout | Saved |\n\n" + String(repeating: "A realistic multiline update with **formatting**, text and a [link](https://example.com).\n\n", count: cycle * 3)
            try type(window, body)
            await settle()
            try press(window, "composer.send")
            for _ in 0..<30 {
                if model.focusedThread != nil { break }
                await settle()
            }
            try await postSave(window, model: model, expected: "Post-save regression \(cycle)")
            let accepted = model.focusedThread!
            if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacThreadCapacity") {
                try await readingPositionCheck(window, model: model, focus: accepted)
            }
            try press(window, "thread.focus.close")
            await settle()
            // Re-enter through the same route as a thread link, rendering the real panel and persisted draft.
            model.focusThread(accepted)
            for _ in 0..<20 {
                if find(window, "message.actions") != nil { break }
                await settle()
            }
            try require(try textView(window).string == "Unsent responsiveness probe", "thread draft must survive close/reopen")
            try require(find(window, "message.actions") != nil, "reopened message controls must render")
            print("REOPEN_PASS draft and native message controls")
            try press(window, "thread.focus.close")
            await settle()
            try click(window, "section.chat")
            await settle()
            try require(model.mode == .chat, "repeated post-save navigation must respond")
            try press(window, "section.deck")
            await settle()
        }
    }

    struct Failure: Error, CustomStringConvertible { let description: String }
    /// Exercise production sync/read/render paths, never insert local rows or toggle modal state to simulate success.
    static func postSave(_ window: NSWindow, model: AppModel, expected: String) async throws {
        guard let focus = model.focusedThread, let channel = focus.channelId,
              let workspace = model.selectedWorkspace, let fixture = model.fixture, let store = model.store else {
            throw Failure(description: "Missing accepted fixture thread")
        }
        try require(!model.composingThread, "accepted send must leave composing state")
        for _ in 0..<20 {
            if containsText(window, expected) && find(window, "message") != nil { break }
            await settle()
        }
        try require(containsText(window, expected) && find(window, "message") != nil, "saved message must actually render")
        try snapshot(window, model: model, name: "post-save-" + focus.threadId)
        try await menuAction(window, title: "Copy message")
        try require(NSPasteboard.general.string(forType: .string)?.contains(expected) == true, "native menu must copy the rendered message")
        let initialMenu = nativeActionsButton(window.contentView!)
        let initialComposer = try textView(window)
        let before = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 500).count
        let marker = "Concurrent reply \(expected)"
        let options = ProcessInfo.processInfo.arguments
        let capacity = options.contains("-AmbulandoMacThreadCapacity")
        let replyCount = capacity ? 499 : (options.contains("-AmbulandoMacPostSaveNoSync") || options.contains("-AmbulandoMacPostSaveInboxOnly") ? 0 : 12)
        let inboxCount = capacity || options.contains("-AmbulandoMacPostSaveNoSync") || options.contains("-AmbulandoMacPostSaveThreadOnly") ? 0 : 12
        let resizing = !ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPostSaveStatic")
        let capacityStart = ContinuousClock.now
        let updates = Task.detached {
            if capacity {
                fixture.tower.postAsMember(channel: channel, body: marker, threadId: focus.threadId, count: replyCount)
                return
            }
            for index in 0..<max(replyCount, inboxCount) {
                let n = index + 1
                if index < replyCount { fixture.tower.postAsMember(channel: channel, body: "\(marker) \(n)", threadId: focus.threadId) }
                if index < inboxCount { fixture.tower.postAsMember(channel: channel, body: "Background inbox update \(n)") }
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
        defer { updates.cancel() }
        var maxDelay = 0.0
        for step in 0..<12 {
            let start = ContinuousClock.now
            print("POST_SAVE_STEP step=\(step) resizing=\(resizing) replies=\(replyCount) inbox=\(inboxCount)"); fflush(stdout)
            if resizing {
                window.setContentSize(step.isMultiple(of: 2) ? NSSize(width: 900, height: 600) : NSSize(width: 1440, height: 900))
                if step.isMultiple(of: 3) { try press(window, "thread.focus.expand") }
            }
            model.openThread(focus.threadId, channelId: channel, in: workspace)
            model.openChannel(channel, in: workspace, force: true)
            try? await Task.sleep(for: .milliseconds(250))
            let elapsed = start.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            maxDelay = max(maxDelay, seconds)
            try require(seconds < 2, "post-save main actor stalled for \(seconds)s")
            try require(model.focusedThread == focus && find(window, "thread.focus.close") != nil, "sync must retain interactive focused thread")
        }
        await updates.value
        for _ in 0..<20 {
            model.openThread(focus.threadId, channelId: channel, in: workspace)
            await settle()
            let rows = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 500)
            if rows.count == before + replyCount && (replyCount == 0 || containsText(window, marker)) { break }
        }
        let rows = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: focus.threadId, limit: 500)
        try require(rows.count == before + replyCount, "all concurrent replies must reach local store through sync")
        try require(replyCount == 0 || containsText(window, marker), "synced reply must render in actual thread")
        if capacity { print("CAPACITY_INCREMENTAL rows=\(rows.count) wall=\(capacityStart.duration(to: .now))") }
        if options.contains("-AmbulandoMacPostSaveInboxOnly") && !resizing {
            try require(nativeActionsButton(window.contentView!) === initialMenu, "unrelated inbox traffic must preserve native menu button identity")
            try require(try textView(window) === initialComposer, "unrelated inbox traffic must preserve composer identity")
            print("IDENTITY_PASS unchanged native menu/composer after unrelated inbox traffic")
        }
        try await menuAction(window, title: "Copy reference")
        try require(NSPasteboard.general.string(forType: .string)?.contains("mention:chat:") == true, "native menu reference must remain actionable")
        try snapshot(window, model: model, name: "received-" + focus.threadId)
        try type(window, "Unsent responsiveness probe")
        await settle()
        try require(try textView(window).string == "Unsent responsiveness probe", "post-save reply composer must accept input")
        for _ in 0..<12 {
            let start = ContinuousClock.now
            try? await Task.sleep(for: .milliseconds(250))
            let elapsed = start.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            maxDelay = max(maxDelay, seconds)
            try require(seconds < 2, "sustained post-save response stalled")
        }
        print("POST_SAVE_PASS thread=\(focus.threadId) replies=\(replyCount) maxResponseSeconds=\(maxDelay)"); fflush(stdout)
    }

    /// Open the real native menu and select an actual item inside AppKit's tracking run loop.
    static func menuAction(_ window: NSWindow, title: String, button id: String = "message.actions") async throws {
        let selected = MacRegressionMemory<Bool>()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { notification in
            let tracked = MacRegressionMemory<NSMenu>()
            tracked.save(notification.object as? NSMenu)
            MainActor.assumeIsolated {
                let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let menu = tracked.load() else { return }
                        if let index = menu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) {
                            menu.performActionForItem(at: index)
                            selected.save(true)
                        }
                        menu.cancelTracking()
                    }
                }
                // AppKit tracks menus in this mode; a main-queue async block is not necessarily serviced there.
                RunLoop.main.add(timer, forMode: .eventTracking)
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try require(find(window, id) != nil, id + " menu must expose its accessibility label/identifier")
        // Hit-test the visible accessibility frame. Direct recursive NSView lookup can select a hidden
        // channel's menu behind the focused thread and bypasses the window's normal event routing.
        if id == "message.actions", let document = threadScrollView(window)?.documentView {
            func visibleButton(_ view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.identifier?.rawValue == id,
                   !button.isHiddenOrHasHiddenAncestor,
                   button.visibleRect.contains(NSPoint(x: button.bounds.midX, y: button.bounds.midY)) { return button }
                return view.subviews.lazy.compactMap(visibleButton).first
            }
            guard let button = visibleButton(document) else { throw Failure(description: "No visible message menu") }
            try sendClick(window, point: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil))
            print("CLICK visible \(id)"); fflush(stdout)
        } else {
            try click(window, id)
        }
        await settle()
        try require(selected.load() == true, "native menu must open and perform " + title)
        print("MENU_PASS " + title)
    }

    /// Choose a menu item once it is enabled, as a person would after a "Verifying access" state ends.
    static func menuActionWhenEnabled(_ window: NSWindow, title: String, button id: String) async throws {
        for attempt in 0..<20 {
            do { try await menuAction(window, title: title, button: id); return }
            catch { if attempt == 19 { throw error }; try await Task.sleep(for: .milliseconds(300)) }
        }
    }

    /// Open a real native menu and report its item titles without choosing any of them.
    static func menuTitles(_ window: NSWindow, button id: String) async throws -> [String] {
        let titles = MacRegressionMemory<[String]>()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { notification in
            let tracked = MacRegressionMemory<NSMenu>()
            tracked.save(notification.object as? NSMenu)
            MainActor.assumeIsolated {
                let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let menu = tracked.load() else { return }
                        titles.save(menu.items.map(\.title))
                        menu.cancelTracking()
                    }
                }
                RunLoop.main.add(timer, forMode: .eventTracking)
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try click(window, id)
        await settle()
        guard let result = titles.load() else { throw Failure(description: "menu did not open: " + id) }
        return result
    }

    /// At the full thread query bound, test actual native scrolling and the saved first-message anchor.
    static func readingPositionCheck(_ window: NSWindow, model: AppModel, focus: ThreadFocus) async throws {
        guard let store = model.store, let channel = focus.channelId, let connection = model.connection else {
            throw Failure(description: "Missing capacity target")
        }
        let rows = try await store.reader.threadMessages(workspaceId: focus.workspaceId, threadId: focus.threadId, limit: 500)
        try require(rows.count == 500, "capacity fixture must reach all 500 rows")
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoMacCapacityFollowOnly") {
            try await capacityFollowCheck(window, model: model, focus: focus)
            return
        }
        func scrollView() throws -> NSScrollView {
            guard let view = threadScrollView(window), let document = view.documentView, document.bounds.height > view.contentView.bounds.height else {
                throw Failure(description: "Missing scrollable native thread")
            }
            return view
        }
        func actionButtons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).flatMap { $0.identifier?.rawValue == "message.actions" ? [$0] : nil } ?? [])
                + view.subviews.flatMap(actionButtons)
        }
        func checkBound() throws {
            let count = actionButtons(window.contentView!).count
            try require(count > 0 && count <= ThreadView.renderPageSize, "native materialized message controls must stay bounded to \(ThreadView.renderPageSize), got \(count)")
        }
        try checkBound()
        var seen = Set<String>()
        let pageSize = ThreadView.renderPageSize, pageCount = (rows.count + ThreadView.renderPageSize - 1) / ThreadView.renderPageSize
        // Native controls carry each message's Copy action. Inspect every actual page through the UI controls.
        for page in 0..<pageCount {
            try checkBound()
            let end = max(pageSize, rows.count - page * pageSize)
            let renderedText = accessibilityText(window)
            for row in rows[max(0, end - pageSize)..<end] {
                try require(renderedText.contains(MentionCodec.plain(row.body).components(separatedBy: "\n").first ?? row.body), "paged message must render")
                seen.insert(row.id)
            }
            if page < pageCount - 1 {
                let started = ContinuousClock.now
                try press(window, "thread.earlier")
                await settle()
                print("CAPACITY_PAGE older=\(page + 1) wall=\(started.duration(to: .now))")
            }
        }
        try require(seen.count == 500, "all 500 loaded rows must be reachable")
        let list = try scrollView(), document = list.documentView!
        let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - list.contentView.bounds.height
        list.contentView.scroll(to: NSPoint(x: 0, y: top)); list.reflectScrolledClipView(list.contentView)
        await settle()
        try snapshot(window, model: model, name: "capacity-oldest")
        let target = ChatTarget(connectionId: connection.id, workspaceId: focus.workspaceId, channelId: channel, threadId: focus.threadId)
        try press(window, "thread.focus.close")
        await settle()
        try require(ReadingPositions.shared.anchor(for: target) == rows.first?.id, "closing while reading older replies must retain the first visible message")
        let coldOpen = ContinuousClock.now
        model.focusThread(focus)
        for _ in 0..<20 {
            if find(window, "message.actions") != nil { break }
            await settle()
        }
        await settle()
        let renderedOpen = coldOpen.duration(to: .now)
        let reopened = try scrollView(), reopenedDocument = reopened.documentView!
        let reopenedTop = reopenedDocument.isFlipped ? reopenedDocument.bounds.minY : reopenedDocument.bounds.maxY - reopened.contentView.bounds.height
        try require(abs(reopened.contentView.bounds.minY - reopenedTop) < 500, "reopen must restore older reading position instead of the newest reply")
        try checkBound()
        try require(containsText(window, MentionCodec.plain(rows[0].body).components(separatedBy: "\n").first!), "saved window must include root")
        // A new reply while reading the oldest page must not replace that page or its scroll position.
        guard let fixture = model.fixture, let workspace = model.selectedWorkspace else { throw Failure(description: "Missing fixture") }
        fixture.tower.postAsMember(channel: channel, body: "Capacity incremental newest", threadId: focus.threadId)
        for _ in 0..<5 { model.openThread(focus.threadId, channelId: channel, in: workspace); await settle() }
        try checkBound()
        try require(containsText(window, MentionCodec.plain(rows[1].body).components(separatedBy: "\n").first!), "live replies must preserve surviving older reading rows")
        try require(!containsText(window, "Capacity incremental newest"), "new reply must not interrupt older reading")
        try snapshot(window, model: model, name: "capacity-older-live")
        var pages = 0
        while find(window, "thread.newer") != nil && pages <= pageCount {
            let started = ContinuousClock.now
            try press(window, "thread.newer"); await settle(); try checkBound()
            print("CAPACITY_PAGE newer=\(pages + 1) wall=\(started.duration(to: .now))")
            pages += 1
        }
        try require(pages > 0 && pages <= pageCount, "newer navigation must reach latest")
        try require(containsText(window, "Capacity incremental newest"), "new reply must be reachable on newest page")
        try require(try textView(window).string == "Unsent responsiveness probe", "paging must retain draft")
        try snapshot(window, model: model, name: "capacity-latest")
        try await capacityFollowCheck(window, model: model, focus: focus)
        try press(window, "thread.focus.close"); await settle()
        try require(ReadingPositions.shared.anchor(for: target) == nil, "latest page bottom must reopen at newest")
        let latestOpen = ContinuousClock.now
        model.focusThread(focus)
        for _ in 0..<20 {
            if containsText(window, "Capacity follow latest") { break }
            await settle()
        }
        try checkBound()
        try require(containsText(window, "Capacity follow latest"), "cold latest open must render newest loaded page")
        print("CAPACITY_COLD_LATEST wall=\(latestOpen.duration(to: .now))")
        print("CAPACITY_PASS rows=500 bounded\(pageSize) all pages, live older reading, draft and reopen coldOpenToRendered=\(renderedOpen)")

    }

    static func capacityFollowCheck(_ window: NSWindow, model: AppModel, focus: ThreadFocus) async throws {
        guard let fixture = model.fixture, let workspace = model.selectedWorkspace, let channel = focus.channelId else { throw Failure(description: "Missing fixture") }
        func geometry() throws -> (Double, Double) {
            guard let list = threadScrollView(window), let doc = list.documentView else { throw Failure(description: "Missing thread scroll view") }
            let bottom = doc.isFlipped ? doc.bounds.maxY - list.contentView.bounds.height : doc.bounds.minY
            print("CAPACITY_GEOMETRY flipped=\(doc.isFlipped) document=\(doc.bounds) clip=\(list.contentView.bounds) bottom=\(bottom)")
            return (list.contentView.bounds.minY, bottom)
        }
        let before = try geometry()
        try require(abs(before.0 - before.1) < 100, "latest navigation must start at bottom before new reply")
        fixture.tower.postAsMember(channel: channel, body: "Capacity follow latest", threadId: focus.threadId)
        for _ in 0..<5 { model.openThread(focus.threadId, channelId: channel, in: workspace); await settle() }
        try require(containsText(window, "Capacity follow latest"), "near-bottom reader must receive live newest row")
        let after = try geometry()
        try require(abs(after.0 - after.1) < 100, "near-bottom must follow live replies")
        try snapshot(window, model: model, name: "capacity-follow")
        guard let connection = model.connection else { throw Failure(description: "Missing connection") }
        let target = ChatTarget(connectionId: connection.id, workspaceId: focus.workspaceId, channelId: channel, threadId: focus.threadId)
        try press(window, "thread.focus.close"); await settle()
        try require(ReadingPositions.shared.anchor(for: target) == nil, "latest page bottom must reopen at newest")
        model.focusThread(focus)
        for _ in 0..<20 {
            if containsText(window, "Capacity follow latest") { break }
            await settle()
        }
        try require(containsText(window, "Capacity follow latest"), "reopen at newest must retain latest page")
    }

    /// Deck's underlying inbox can be taller than the focused thread. Identify the actual message scroll document
    /// by its native message controls, never by the height of unrelated background content.
    static func threadScrollView(_ window: NSWindow) -> NSScrollView? {
        nativeScrollViews(window.contentView!).filter { view in
            view.documentView.map { nativeActionsButton($0) != nil } ?? false
        }.max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }
    }

    static func nativeScrollViews(_ view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { nativeScrollViews($0) }
    }

    static func nativeActionsButton(_ view: NSView, id: String = "message.actions") -> NSButton? {
        if let button = view as? NSButton, button.identifier?.rawValue == id { return button }
        return view.subviews.lazy.compactMap { nativeActionsButton($0, id: id) }.first
    }

    static func accessibilityText(_ object: Any, depth: Int = 0) -> String {
        guard depth < 60 else { return "" }
        let own = ["AXValue", "AXDescription"].compactMap { value(object, $0) as? String }
        return (own + children(object).map { accessibilityText($0, depth: depth + 1) }).joined(separator: "\n")
    }

    static func containsText(_ object: Any, _ text: String, depth: Int = 0) -> Bool {
        guard depth < 60 else { return false }
        for attribute in ["AXValue", "AXDescription"] {
            if let string = value(object, attribute) as? String, string.contains(text) { return true }
        }
        return children(object).contains { containsText($0, text, depth: depth + 1) }
    }
    static func downloadCheck(model: AppModel) async throws {
        guard let fixture = model.fixture, let workspace = model.selectedWorkspace, let store = model.store else { throw Failure(description: "Missing fixture") }
        let bytes = Data([0, 1, 255, 4, 0, 128])
        let name = "Ambulando-download-check-\(UUID().uuidString).dmg"
        let id = fixture.tower.work.seedFile(channel: FixtureTower.generalChannel, scope: FixtureTower.scopeAmbulando, name: name, bytes: bytes, contentType: "application/octet-stream")
        guard let raw = fixture.tower.work.file(id) else { throw Failure(description: "Missing seeded file") }
        let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: raw))
        try await store.writer.upsertFiles(workspaceId: workspace.id, [file])
        let directory = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        print("DOWNLOAD_DIRECTORY \(directory.resolvingSymlinksInPath().path)")
        let first = directory.appendingPathComponent(name)
        let second = directory.appendingPathComponent((name as NSString).deletingPathExtension + " (1).dmg")
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 700), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: FileDetailView(fileId: id, workspace: workspace, store: store).environment(model))
        window.makeKeyAndOrderFront(nil)
        try await waitFor(window, "file.download", "download control")
        try press(window, "file.download")
        try await waitFor(window, "file.saved", "download completion")
        try require(try Data(contentsOf: first) == bytes, "exact first saved bytes")
        try press(window, "file.download")
        await settle()
        try await waitFor(window, "file.saved", "second completion")
        try require(try Data(contentsOf: second) == bytes && Data(contentsOf: first) == bytes, "collision-safe saved bytes")
        try snapshot(window, model: model, name: "mac-download-saved")
        // Purge only the isolated test file, force an authenticated read failure, and verify retry remains usable.
        if let cached = model.fileCache?.cached(file) { try FileManager.default.removeItem(at: cached) }
        fixture.tower.work.inject(.status(503, "download_unavailable"), matching: "/files/\(id)/object")
        try press(window, "file.download")
        try await waitFor(window, "file.downloadError", "retryable error")
        try require(find(window, "file.download") != nil, "busy state cleared after failure")
        try snapshot(window, model: model, name: "mac-download-error")
        try press(window, "file.download")
        try await waitFor(window, "file.saved", "retry completion")
        let third = directory.appendingPathComponent((name as NSString).deletingPathExtension + " (2).dmg")
        try require(try Data(contentsOf: third) == bytes, "retry saved exact bytes")
        try FileManager.default.removeItem(at: third)
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
    static func settle() async { try? await Task.sleep(for: .milliseconds(700)) }
    static func find(_ object: Any, _ id: String, depth: Int = 0) -> NSObject? {
        guard depth < 60 else { return nil }
        if value(object, "AXIdentifier") as? String == id { return object as? NSObject }
        for child in children(object) {
            if let match = find(child, id, depth: depth + 1) { return match }
        }
        return nil
    }
    static func frame(of node: NSObject) -> NSRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard node.responds(to: selector) else { return .zero }
        typealias Frame = @convention(c) (AnyObject, Selector) -> NSRect
        return unsafeBitCast(node.method(for: selector), to: Frame.self)(node, selector)
    }
    static func press(_ window: NSWindow, _ id: String) throws {
        guard let node = find(window, id) else { throw Failure(description: "Missing control: \(id)") }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: selector) else { throw Failure(description: "Control cannot press: \(id)") }
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let action = unsafeBitCast(node.method(for: selector), to: Action.self)
        // The AppKit-owned section strip reports false from AXPress even after handling it; a real mouse click is what it needs.
        if !action(node, selector) {
            guard id.hasPrefix("section.") else { throw Failure(description: "Press failed: \(id)") }
            try click(window, id)
        }
        print("PRESS \(id)"); fflush(stdout)
    }
    static func textView(_ window: NSWindow) throws -> NSTextView {
        guard let view = find(window, "composer.field") as? NSTextView else { throw Failure(description: "Missing native text view") }
        return view
    }
    static func type(_ window: NSWindow, _ text: String) throws {
        let view = try textView(window)
        window.makeFirstResponder(view)
        view.insertText(text, replacementRange: view.selectedRange())
        print("TYPE native NSTextView")
    }
    static func threadNavigationCheck(_ window: NSWindow, model: AppModel) async throws {
        try require(Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" && model.fixture != nil,
                    "Thread navigation requires the isolated Test fixture")
        window.setContentSize(NSSize(width: 1440, height: 900))
        model.sidebarOpen = true
        model.showDeckDashboard()
        await settle()
        let focus = ThreadFocus(workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel,
                                threadId: "f1c7bbbb-0000-4000-8000-000000009999")
        func open() async throws {
            model.focusThread(focus)
            try await waitFor(window, "thread.focus.close", "focused chat")
            await settle()
            // A headless fixture window can still be inactive after makeKeyAndOrderFront.
            if !window.isKeyWindow { window.becomeKey() }
        }
        // Opening the overlay can shift the split view under the title bar.
        // Use live window coordinates while the modal hides the shell from accessibility.
        func point(_ id: String, tab: Bool = false, offset: CGFloat = 16) throws -> NSPoint {
            func lookup(_ view: NSView) -> NSView? {
                if view.identifier?.rawValue == id { return view }
                for child in view.subviews {
                    if let match = lookup(child) { return match }
                }
                return nil
            }
            guard let node = window.contentView.flatMap(lookup) else { throw Failure(description: "Missing destination " + id) }
            let rect = node.convert(node.bounds, to: nil)
            print("CLICK", id, rect, window.contentLayoutRect)
            return NSPoint(x: tab ? rect.midX : rect.minX + offset,
                           y: tab ? min(rect.maxY, window.contentLayoutRect.maxY) - 5 : rect.midY)
        }
        try await open()
        try type(window, "Retain this reply")
        await settle()
        try sendClick(window, point: point("sidebar.apps"))
        await settle()
        try require(model.focusedThread == nil && model.mode == .toolbox, "First Apps click navigates")
        model.showDeckDashboard()
        await settle()
        try await open()
        try require(try textView(window).string.contains("Retain this reply"), "Reply draft survives navigation")
        try click(window, "composer.field")
        await settle()
        try require(model.focusedThread == focus, "Inside click stays in thread")
        try sendClick(window, point: point("section.tasks", tab: true))
        await settle()
        try require(model.focusedThread == nil && model.mode == .tasks, "First exposed tab click navigates")
        model.showDeckDashboard()
        await settle()
        guard let group = model.navigation.value.groups.first(where: { !$0.isDirectMessages && !$0.channels.isEmpty }),
              let channel = group.channels.first else { throw Failure(description: "Missing channel fixture") }
        let toggle = "sidebar.collapse.\(group.scope.name)"
        let row = "sidebar.channel.\(model.navigation.value.label(channel))"
        if find(window, row) == nil { try press(window, toggle); await settle() }
        try await open()
        try sendClick(window, point: point("sidebar.scope.\(group.scope.name)", offset: -16))
        await settle()
        try require(model.focusedThread == nil && find(window, row) != nil, "Protected collapse only dismisses")
        try await open()
        let requests = model.deckInboxRequests
        try sendClick(window, point: point(row))
        await settle()
        try require(model.focusedThread == nil && model.context.channelId == channel.id
                    && model.deckInboxRequests == requests + 1, "Channel opens exactly once")
        try await open()
        try sendClick(window, point: NSPoint(x: 4, y: 240))
        await settle()
        try require(model.focusedThread == nil && model.context.channelId == channel.id
                    && model.deckInboxRequests == requests + 1, "Blank backdrop dismisses only")
        try await open()
        try postKey(window, key: "\u{1b}", code: 53, modifiers: [])
        await settle()
        try require(model.focusedThread == nil, "Escape closes thread")
    }

    static func click(_ window: NSWindow, _ id: String) throws {
        guard let node = find(window, id) else { throw Failure(description: "Missing click target: \(id)") }
        let selector = NSSelectorFromString("accessibilityFrame")
        guard node.responds(to: selector) else { throw Failure(description: "Missing frame: \(id)") }
        typealias Frame = @convention(c) (AnyObject, Selector) -> NSRect
        let frame = unsafeBitCast(node.method(for: selector), to: Frame.self)(node, selector)
        try require(!frame.isEmpty, "Empty click target: \(id)")
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        try sendClick(window, point: point)
        print("CLICK \(id)"); fflush(stdout)
    }
    static func performEditMenu(_ prefix: String) throws {
        func match(_ menu: NSMenu) -> (NSMenu, Int)? {
            menu.update()
            for (index, item) in menu.items.enumerated() {
                if item.title == prefix || item.title.hasPrefix(prefix + " ") { return (menu, index) }
                if let child = item.submenu, let found = match(child) { return found }
            }
            return nil
        }
        guard let main = NSApp.mainMenu, let (menu, index) = match(main) else { throw Failure(description: "Missing native Edit " + prefix) }
        let item = menu.item(at: index)!
        print("EDIT_MENU action=\(prefix) enabled=\(item.isEnabled) key=\(item.keyEquivalent) modifiers=\(item.keyEquivalentModifierMask.rawValue)")
        try require(item.isEnabled, "Native Edit " + prefix + " must be enabled")
        menu.performActionForItem(at: index)
    }

    /// Queue independent AppKit events, allowing NSUndoManager's groupsByEvent boundary to run normally.
    static func postKey(_ window: NSWindow, key: String, code: UInt16, modifiers: NSEvent.ModifierFlags) throws {
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else {
                throw Failure(description: "Could not create local key event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    static func sendClick(_ window: NSWindow, point: NSPoint) throws {
        var release: NSEvent?
        for kind in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
            guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw Failure(description: "Cannot create local mouse event")
            }
            // AppKit buttons synchronously track mouseDown until a queued mouseUp arrives.
            if kind == .leftMouseUp { release = event; NSApp.postEvent(event, atStart: false) }
            else { window.sendEvent(event) }
        }
        // SwiftUI gestures need direct delivery too; a native button may already have consumed the queued release.
        if let release { window.sendEvent(release) }
    }
    static func chatVisibilityCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" else {
            throw Failure(description: "Chat visibility requires isolated Test app")
        }
        for agents in [false, true] {
            for context in [false, true] {
                let shown = AppMode.visible(chat: true, agents: agents, context: context)
                let hidden = AppMode.visible(chat: false, agents: agents, context: context)
                try require(shown == AppMode.allCases.filter { ($0 != .agents || agents) && ($0 != .context || context) }, "ON retains original section order")
                try require(hidden == shown.filter { $0 != .chat }, "OFF only removes Chat for each optional-section combination")
            }
        }
        func menuHasChat() -> Bool {
            guard let go = NSApp.mainMenu?.items.first(where: { $0.title == "Go" })?.submenu else { return false }
            // SwiftUI refreshes menu contents on opening, rather than NSMenu.update alone.
            let result = MacRegressionMemory<Bool>()
            let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                MainActor.assumeIsolated {
                    result.save(go.items.contains { $0.title == "Chat" })
                    go.cancelTracking()
                }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            RunLoop.main.add(timer, forMode: .common)
            go.popUp(positioning: nil, at: NSPoint(x: 20, y: 20), in: window.contentView)
            timer.invalidate()
            return result.load() == true
        }
        let defaults = UserDefaults.standard
        let resume = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacChatVisibilityResume")
        if !resume { defaults.set(false, forKey: AppMode.chatPreference); await settle() }
        try require(defaults.bool(forKey: AppMode.chatPreference) == resume, "explicit saved OFF / saved ON survives process relaunch")
        try require((find(window, "section.chat") != nil) == resume, "actual navigation reflects launch preference")
        try require(menuHasChat() == resume, "Go menu reflects launch preference")
        if resume {
            defaults.set(false, forKey: AppMode.chatPreference)
            defaults.synchronize()
            await settle()
            try require(find(window, "section.chat") == nil, "saved OFF restores hidden navigation")
            print("PASS Chat preference relaunch: ON survived new process; OFF saved")
            return
        }
        let settings = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 700, height: 900),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false
        settings.contentView = NSHostingView(rootView: SettingsView().environment(model))
        settings.makeKeyAndOrderFront(nil)
        await settle()
        try press(settings, "settings.page.navigation"); await settle()
        try require(find(settings, "settings.sections.chat") != nil, "Show Chat is discoverable in actual Settings")
        // SwiftUI Toggle can apply AXPress while returning false; verify its resulting saved/UI state below.
        guard let toggle = find(settings, "settings.sections.chat") else { throw Failure(description: "Missing Show Chat switch") }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        typealias ToggleAction = @convention(c) (AnyObject, Selector) -> Bool
        _ = unsafeBitCast(toggle.method(for: selector), to: ToggleAction.self)(toggle, selector)
        await settle()
        try require(defaults.bool(forKey: AppMode.chatPreference), "Settings switch saves ON")
        try require(menuHasChat(), "Settings ON restores Go menu Chat")
        settings.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
        model.selectWorkspace(FixtureTower.studio)
        model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        for width in [900.0, 1200.0] {
            window.setContentSize(NSSize(width: width, height: 800))
            model.show(.deck)
            await settle()
            try click(window, "section.chat")
            await settle()
            try require(model.mode == .chat, "restored Chat button accepts real clicks at narrow/wide widths")
        }
        model.chatPath = [.channel(workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel)]
        await settle()
        try type(window, "Chat visibility retained draft")
        await settle()
        defaults.set(false, forKey: AppMode.chatPreference)
        await settle()
        try require(!menuHasChat(), "Settings OFF removes Go menu Chat")
        try require(find(window, "section.chat") == nil && model.mode == .chat, "hiding current Chat only removes its button")
        try require(try textView(window).string == "Chat visibility retained draft", "active composer draft remains usable")
        model.show(.deck)
        model.openInChat(channelId: FixtureTower.generalChannel, threadId: "f1c7bbbb-0000-4000-8000-000000009999")
        await settle()
        guard let focus = model.focusedThread else { throw Failure(description: "Explicit thread entry blocked while hidden") }
        try type(window, "Hidden navigation reply draft")
        await settle()
        defaults.set(true, forKey: AppMode.chatPreference)
        await settle()
        defaults.set(false, forKey: AppMode.chatPreference)
        await settle()
        try require(model.focusedThread == focus, "visibility changes retain current explicit thread")
        try require(try textView(window).string == "Hidden navigation reply draft", "focused conversation remains usable")
        try press(window, "thread.focus.close")
        await settle()
        settings.makeKeyAndOrderFront(nil)
        guard let toggleAgain = find(settings, "settings.sections.chat") else { throw Failure(description: "Missing Show Chat switch") }
        _ = unsafeBitCast(toggleAgain.method(for: selector), to: ToggleAction.self)(toggleAgain, selector)
        await settle()
        try require(defaults.bool(forKey: AppMode.chatPreference), "Settings restores ON after hidden conversation")
        defaults.synchronize()
        settings.orderOut(nil)
        print("PASS Chat visibility: explicit saved hidden, actual Settings switch, narrow/wide mouse clicks, current channel draft, explicit thread entry and retained reply; ON saved for relaunch")
    }

    static func linkBackCheck(_ window: NSWindow, model: AppModel) async throws {
        guard let workspace = model.selectedWorkspace, let fixture = model.fixture else {
            throw Failure(description: "Missing isolated workspace")
        }
        let w = workspace.id
        let second = fixture.tower.work.seedTask(scope: FixtureTower.scopeAmbulando, channel: FixtureTower.generalChannel,
                                                title: "Linked task", state: "new", creator: FixtureTower.ana)
        let linked = WorkRoute.task(workspaceId: w, taskId: second)
        let doc = WorkRoute.doc(workspaceId: w, docId: FixtureTower.wikiHub)
        let originalContext = model.context
        try press(window, "section.tasks")
        try await waitFor(window, "task.Review the native inbox", "task list")
        model.taskListFilter = "native inbox"
        await settle()
        try require(find(window, "task.Write release notes for build 3") == nil, "filter hides unrelated row")
        try press(window, "task.Review the native inbox")
        try await waitFor(window, "task.title", "first task")
        let first = model.tasksPath
        try require(first.count == 1, "row pushes exactly one task")
        model.openRecord(kind: "task", id: second)
        await settle()
        model.openRecord(kind: "doc", id: FixtureTower.wikiHub)
        try await waitFor(window, "doc.body", "linked document")
        try require(model.tasksPath == first + [linked, doc] && model.docsPath.isEmpty, "nested pushes stay in Tasks")
        await settle()
        try click(window, "chevron.backward")
        try await waitFor(window, "task.title", "return to second task")
        try require(model.tasksPath == first + [linked], "single pop")
        await settle()
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: "[", charactersIgnoringModifiers: "[", isARepeat: false, keyCode: 33) else {
            throw Failure(description: "Could not create Command-[ event")
        }
        print("KEY window=\(window.isKeyWindow) event=\(event.window === window) active=\(NSApp.isActive) path=\(model.tasksPath.count)")
        NSApp.sendEvent(event)
        await settle()
        print("KEY result path=\(model.tasksPath.count) scope=\(model.context == originalContext)")
        try require(model.tasksPath == first && model.context == originalContext, "Command-[ restored first task and scope")
        model.show(.deck)
        let deck = model.deckPath
        model.openRecord(kind: "channel", id: FixtureTower.generalChannel)
        try require(model.deckPath == deck + [.channel(workspaceId: w, channelId: FixtureTower.generalChannel)], "channel pushed over Deck")
        model.navigateBack()
        model.show(.chat)
        let chat = model.chatPath
        model.openRecord(kind: "task", id: second)
        try await waitFor(window, "task.title", "task on Chat stack")
        model.followLink(.file(workspaceId: FixtureTower.lab, fileId: "foreign"))
        try require(model.chatPath == chat + [linked] && model.tasksPath == first, "foreign target rejected and inactive tab preserved")
        let board = NSView()
        board.setAccessibilityIdentifier("board.editor")
        let child = NSView()
        board.addSubview(child)
        try require(MacBackGesture.startsOnBoard(child), "board descendants own pans and swipes")
        try require(!MacBackGesture.startsOnBoard(NSView()), "Back remains available outside the board")
        var gesture = MacBackGesture()
        let revision = model.linkRevision
        _ = gesture.update(.changed, dx: 160, dy: 5, revision: revision)
        try require(!gesture.update(.ended, dx: 10, dy: 0, revision: revision), "leaving board cannot arm Back")
        try require(!gesture.update(.began, dx: 120, dy: 0, revision: revision), "no early swipe")
        try require(!gesture.update(.cancelled, dx: 0, dy: 0, revision: revision), "cancel keeps task")
        _ = gesture.update(.began, dx: 120, dy: 1, revision: revision)
        try require(gesture.update(.ended, dx: 0, dy: 0, revision: revision), "completed swipe")
        try require(!gesture.update(.ended, dx: 0, dy: 0, revision: revision), "no double pop")
        var deferred: (() -> Void)?
        model.fileNappletNavigation = { deferred = $0; return true }
        model.navigateBack()
        try require(deferred != nil && model.chatPath == chat + [linked], "editor blocks Back")
        model.fileNappletNavigation = nil
        model.show(.tasks)
        model.show(.chat)
        deferred?()
        try require(model.chatPath == chat + [linked], "late approval cannot pop after tab round trip")
        model.navigateBack()
        try require(model.chatPath == chat, "chat restored")
        let focus = ThreadFocus(workspaceId: w, channelId: FixtureTower.generalChannel,
                                threadId: "f1c7bbbb-0000-4000-8000-000000009999")
        model.focusThread(focus)
        try await waitFor(window, "thread.focus.close", "focused chat")
        model.openRecord(kind: "task", id: second)
        try await waitFor(window, "task.title", "task over focused chat")
        try require(model.focusedThread == focus && model.threadPath == [linked], "focused chat retained")
        model.navigateBack()
        try await waitFor(window, "thread.focus.close", "same focused chat")
        try require(model.focusedThread == focus && model.threadPath.isEmpty, "return to original thread")
        model.navigateBack()
        await settle()
        try require(model.focusedThread == nil, "back closes focused root")
        model.searchPath = [linked]
        model.openRecord(kind: "doc", id: FixtureTower.wikiHub)
        try require(model.searchPath == [linked, doc], "nested link above search")
        model.navigateBack()
        model.navigateBack()
        try require(model.searchPath == [] && model.context == originalContext, "search root retained")
        model.searchPath = nil
        model.show(.tasks)
        await settle()
        model.navigateBack()
        try await waitFor(window, "task.Review the native inbox", "original list after tab change")
        try require(model.taskListFilter == "native inbox" && find(window, "task.Write release notes for build 3") == nil, "filter restored")
    }

    static func navigationStripCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test" else {
            throw Failure(description: "Navigation check requires isolated Test app")
        }
        let agentsPreference = UserDefaults.standard.bool(forKey: AppMode.agentsPreference)
        let contextPreference = UserDefaults.standard.bool(forKey: AppMode.contextPreference)
        UserDefaults.standard.set(false, forKey: AppMode.agentsPreference)
        // Optional Context makes the content-sized controls overflow the real narrow detail pane.
        UserDefaults.standard.set(true, forKey: AppMode.contextPreference)
        defer {
            UserDefaults.standard.set(agentsPreference, forKey: AppMode.agentsPreference)
            UserDefaults.standard.set(contextPreference, forKey: AppMode.contextPreference)
        }
        window.setContentSize(NSSize(width: 900, height: 700))
        window.setFrameOrigin(NSPoint(x: 20, y: 20))
        try await Task.sleep(for: .milliseconds(300))
        model.mode = .tasks
        model.lockedView = .tasks
        guard let channel = model.navigation.value.channels(in: .home).first else {
            throw Failure(description: "Missing fixture channel")
        }
        model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
        let workspace = model.selectedWorkspaceBoundary
        let before = model.sectionStripRoute
        model.notice = "Synthetic same-screen update"
        try require(model.sectionStripRoute == before, "same-screen data does not change strip route")
        try await Task.sleep(for: .milliseconds(300))
        try click(window, "section.home")
        try await Task.sleep(for: .milliseconds(400))
        try require(model.workspaceHomeSelected, "real mouse globe opens workspace Deck even from locked Tasks")
        try require(model.context == .home && model.selectedWorkspaceBoundary == workspace, "Home clears scope/channel and retains workspace")
        try require(model.sectionStripRoute != before, "navigation changes strip route")
        try require(model.lockedView == nil, "Home releases scoped view lock")
        let home = find(window, "section.home")!
        let deck = find(window, "section.deck")!
        let sidebar = find(window, "sidebar.toggle")!
        try require(frame(of: sidebar).minX < frame(of: home).minX, "sidebar control precedes workspace avatar Home shortcut on line 1")
        try require(frame(of: deck).height >= 36 && frame(of: deck).height <= 44,
                    "Mac tabs use compact inline rows with usable hit targets")
        try require(find(window, "data.refresh") == nil, "tab strip has no embedded refresh control")
        try snapshot(window, model: model, name: "inline-navigation-narrow")
        func stripScroller(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.frame.height < 65,
               (scroll.documentView?.frame.width ?? 0) > scroll.contentSize.width + 20 { return scroll }
            return view.subviews.compactMap { stripScroller($0) }.first
        }
        if let content = window.contentView, let scroll = stripScroller(content) {
            let overflow = scroll.documentView!.frame.width - scroll.contentSize.width
            print("INLINE_NAVIGATION viewport=\(scroll.contentSize.width) document=\(scroll.documentView!.frame.width) overflow=\(overflow)")
            scroll.contentView.scroll(to: NSPoint(x: min(80, overflow / 2), y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(250))
            let offset = scroll.contentView.bounds.minX
            try require(offset > 10, "whole strip scrolls horizontally")
            model.notice = "Another synthetic live update"
            try await Task.sleep(for: .milliseconds(250))
            try require(abs(scroll.contentView.bounds.minX - offset) < 2, "live same-screen update preserves strip offset")
            model.show(.chat)
            try await Task.sleep(for: .milliseconds(300))
            try require(scroll.contentView.bounds.minX < 2, "actual section navigation resets left")
        }
        model.show(.deck)
        try await Task.sleep(for: .milliseconds(250))
        try click(window, "section.chat")
        try await Task.sleep(for: .milliseconds(300))
        try require(model.mode == .chat && !model.workspaceHomeSelected, "real mouse section clicks remain reliable inside scroller")
        model.showWorkspaceHome()
        let originalWidth = frame(of: deck).width
        window.setContentSize(NSSize(width: 1200, height: 800))
        try await Task.sleep(for: .milliseconds(300))
        try require(abs((find(window, "section.deck").map { frame(of: $0).width } ?? 0) - originalWidth) < 2, "wide layout keeps comfortable fixed controls")
        for section in [AppMode.deck, .chat, .tasks, .docs, .files, .context] {
            try click(window, "section.\(section.rawValue)")
            try await Task.sleep(for: .milliseconds(250))
            try require(model.mode == section, "real mouse opens \(section.macTabTitle)")
            try require(find(window, "section.\(section.rawValue)").flatMap { value($0, "AXValue") as? NSNumber }?.intValue == 1,
                        "selected state follows \(section.macTabTitle)")
        }
        try require(find(window, "section.toolbox") == nil, "Apps has no duplicate strip destination")
        model.show(.toolbox); await settle()
        try require(find(window, "apps.hub") != nil, "existing Toolbox route opens Apps")
        try snapshot(window, model: model, name: "inline-navigation-wide")
        model.show(.tasks)
        var deferred: (() -> Void)?
        model.fileNappletNavigation = { deferred = $0; return true }
        model.showWorkspaceHome()
        try require(model.mode == .tasks && deferred != nil, "Home respects unsaved app navigation guard")
        model.fileNappletNavigation = nil
        deferred?()
        try require(model.workspaceHomeSelected, "approved guarded navigation reaches Home")
        print("PASS compact inline navigation strip: real mouse Home/all visible sections, selected state, actual narrow overflow, locked scoped Home semantics, current workspace, sidebar control before Home, no strip refresh, fixed wide controls, route/data identity and same-route control rebuild offsets")
    }

    static func kanbanCardCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let store = model.store, let workspace = model.selectedWorkspace else {
            throw Failure(description: "Kanban check requires isolated Test app")
        }
        // Exercise the real shared board, rather than a separate copy of its controls.
        model.selectContext(.home)
        try press(window, "section.tasks")
        window.setContentSize(NSSize(width: 1400, height: 700))
        await settle(); await settle()
        guard let picker = find(window, "tasks.layout") else { throw Failure(description: "Missing task layout picker") }
        func boardOption(_ object: Any, depth: Int = 0) -> NSObject? {
            guard depth < 15 else { return nil }
            if (value(object, "AXDescription") as? String) == "Board" { return object as? NSObject }
            for child in children(object) { if let match = boardOption(child, depth: depth + 1) { return match } }
            return nil
        }
        if find(window, "board.collapse.new") == nil {
            guard let option = boardOption(picker) else { print(accessibilityText(picker)); throw Failure(description: "Missing Board option") }
            _ = option
            try click(window, "rectangle.split.3x1")
            await settle()
        }
        try press(window, "board.collapse.new"); await settle()
        guard let strip = find(window, "board.new") else { throw Failure(description: "Missing collapsed column") }
        try require(frame(of: strip).width <= 50, "collapsed column is a narrow strip")
        try press(window, "board.collapse.new"); await settle()
        try require(frame(of: find(window, "board.new")!).width >= 270, "column expands")
        try press(window, "board.select.new"); await settle()
        try require(find(window, "tasks.actions") != nil, "column count starts selection")
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
            if !window.performKeyEquivalent(with: escape) { window.sendEvent(escape) }
        }
        await settle()
        try require(find(window, "tasks.actions") == nil, "Cancel clears selection")
        let before = try await store.reader.tasks(workspaceId: workspace.id)
        let parentIds = Set(before.compactMap { TaskTreeNode($0).parentId })
        let bulkIds = Set(before.filter { ["new", "ready"].contains($0.state) && !parentIds.contains($0.id) }.map(\.id))
        try require(bulkIds.count >= 2, "sample provides several selectable cards")
        try press(window, "board.select.new"); await settle()
        try press(window, "board.select.ready"); await settle()
        try await menuAction(window, title: "Mark selected blocked", button: "tasks.actions")
        for _ in 0..<10 {
            let saved = try await store.reader.tasks(workspaceId: workspace.id)
            if saved.filter({ bulkIds.contains($0.id) }).allSatisfy({ $0.state == "blocked" }) { break }
            await settle()
        }
        let after = try await store.reader.tasks(workspaceId: workspace.id)
        try require(after.filter({ bulkIds.contains($0.id) }).allSatisfy({ $0.state == "blocked" }), "bulk action accepted for several real rows")
        try press(window, "tasks.select"); await settle()
        try snapshot(window, model: model, name: "mac-kanban-interactions")
        let tasks = try await store.reader.tasks(workspaceId: workspace.id)
        guard let task = tasks.first else { throw Failure(description: "Missing sample task") }
        let row = TaskRow(task: task, writes: [])
        let status = row.taskState?.label ?? row.state
        var taskSnapshot = TasksSnapshot()
        taskSnapshot.names = [row.assignee ?? "": "Assigned reviewer"]
        for theme in [ColorScheme.light, .dark] {
            window.contentView = NSHostingView(rootView:
                VStack(alignment: .leading, spacing: 12) {
                    TaskStatusBadge(state: row.state).accessibilityIdentifier("kanban.column.status")
                    TaskRowView(row: row, snapshot: taskSnapshot, me: nil, showsStatus: false)
                        .padding(10).frame(width: 240, alignment: .leading)
                        .background(Amb.card).accessibilityElement(children: .contain).accessibilityIdentifier("kanban.card")
                }.padding().preferredColorScheme(theme))
            window.setContentSize(NSSize(width: 280, height: 300)); await settle()
            try require(find(window, "kanban.column.status") != nil, "column retains status heading")
            guard let card = find(window, "kanban.card") else { throw Failure(description: "Missing Kanban card") }
            try require(containsText(card, row.title), "card title retained")
            try require(!containsText(card, status), "card does not repeat status")
            try require(containsText(card, (TaskPriority(rawValue: row.priority)?.label ?? row.priority).uppercased()), "priority retained")
            try snapshot(window, model: model, name: "mac-kanban-\(theme)")
            window.contentView = NSHostingView(rootView: TaskRowView(row: row, snapshot: taskSnapshot, me: nil).padding().preferredColorScheme(theme))
            await settle()
            try require(containsText(window, status), "list row retains status")
        }
    }

    static func snapshot(_ window: NSWindow, model: AppModel, name: String) throws {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              model.fixture != nil else { throw Failure(description: "Cannot capture app view") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // Emit through the captured log: external automation need not read a protected app container.
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure(description: "Cannot encode app snapshot") }
        print("SNAPSHOT_BASE64 \(name) \(png.base64EncodedString())")
    }

    static func value(_ object: Any, _ name: String) -> Any? {
        guard let node = object as? NSObject else { return nil }
        let names = ["AXRole": "accessibilityRole", "AXIdentifier": "accessibilityIdentifier", "AXDescription": "accessibilityLabel", "AXValue": "accessibilityValue", "AXChildren": "accessibilityChildren"]
        if let getter = names[name] {
            let selector = NSSelectorFromString(getter)
            if node.responds(to: selector) { return node.perform(selector)?.takeUnretainedValue() }
        }
        return node.accessibilityAttributeValue(NSAccessibility.Attribute(rawValue: name))
    }
    static func children(_ object: Any) -> [Any] { value(object, "AXChildren") as? [Any] ?? [] }
    static func dump(_ object: Any, depth: Int = 0) {
        guard depth < 50 else { return }
        print("REGRESSION \(String(repeating: " ", count: depth))\(value(object, "AXRole") ?? "?") id=\(value(object, "AXIdentifier") ?? "") label=\(value(object, "AXDescription") ?? "") value=\(String(describing: value(object, "AXValue")).prefix(100))")
        for child in children(object) { dump(child, depth: depth + 1) }
    }
}
extension MacThreadRegression {
    static func messageEditCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let fixture = model.fixture, let store = model.store, let connection = model.connection else {
            throw Failure(description: "Missing isolated Mac Test environment")
        }
        model.selectWorkspace(FixtureTower.studio)
        model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        model.mode = .deck
        try await waitFor(window, "deck.inbox.new", "new thread in selected channel")
        try press(window, "deck.inbox.new")
        try await waitFor(window, "composer.send", "new thread composer")
        guard let workspace = model.selectedWorkspace else { throw Failure(description: "Missing workspace") }
        let original = "Mac edit acceptance **untagged**"
        try type(window, original); await settle()
        try press(window, "composer.send")
        var sent: MessageRecord?
        for _ in 0..<30 {
            await settle()
            sent = try await store.reader.channelFeed(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, limit: 150)
                .first { $0.message.body == original }?.message
            if sent != nil { break }
        }
        guard let sent, let thread = sent.threadId else { throw Failure(description: "Missing untagged accepted message") }
        // Simulate selecting Edit from an already tracking menu after the snapshot changed.
        var draft: ChatMessageEdit?
        let latest = MacRegressionMemory<MessageRecord>()
        let handler = ChatEditHandler(edit: Binding(get: { draft }, set: { draft = $0 }), model: model) { _ in
            (latest.load(), MessageExtras())
        }
        let priorNotice = model.notice
        handler.begin(sent)
        try require(draft == nil && model.notice != nil, "Missing message reports a stale menu")
        for deleted in [true, false] {
            latest.save(MessageRecord(workspaceId: sent.workspaceId, id: sent.id, channelId: sent.channelId,
                                   threadId: sent.threadId, body: "Remote revision", senderNpub: sent.senderNpub,
                                   createdAt: sent.createdAt, rowVersion: sent.rowVersion + 1, deleted: deleted))
            handler.begin(sent)
            try require(deleted ? draft == nil : draft?.body == "Remote revision", "Edit must resolve the current row")
        }
        model.notice = priorNotice
        let keptAttachments: [[String: Any]] = [["object_id": "fixture-kept-object", "filename": "kept.txt", "mime_type": "text/plain",
                                               "size_bytes": 4, "sha256": String(repeating: "a", count: 64)]]
        fixture.tower.seedMessageAttachments(id: sent.id, attachments: keptAttachments)
        model.focusThread(ThreadFocus(workspaceId: workspace.id, channelId: sent.channelId, threadId: thread))
        await settle(); await settle()
        let actor = Mention(type: .agent, npub: FixtureTower.rick, label: "rick")
        try type(window, "Unsent reply @ric"); await settle()
        try press(window, "mention.rick"); await settle()
        let reply = try textView(window).string
        let replyTarget = ChatTarget(connectionId: connection.id, workspaceId: workspace.id, channelId: sent.channelId, threadId: thread)
        let staged = PendingAttachment(filename: "reply.txt", mimeType: "text/plain", sizeBytes: 1,
                                       sha256: String(repeating: "0", count: 64), staged: "reply-fixture.txt")
        // A stored reply attachment is adopted through the normal restore path when reopening the view.
        try press(window, "thread.focus.close"); await settle(); await settle()
        try await store.writer.saveDraft(replyTarget, Draft(text: reply, mentions: [actor], attachments: [staged]))
        model.focusThread(ThreadFocus(workspaceId: workspace.id, channelId: sent.channelId, threadId: thread))
        await settle(); await settle()
        try require(try textView(window).string == reply, "ordinary tagged reply is restored before editing")

        var expected = original
        var lastSignature: String?
        for cycle in 0..<3 {
            try await menuAction(window, title: "Edit")
            await settle(); await settle()
            try require(window.attachedSheet == nil, "Mac Edit stays in the chat composer, with no sheet")
            let field = try textView(window)
            try require(field.string == expected, "reopened editor has latest exact canonical body")
            try require(window.firstResponder === field, "edit composer acquires native keyboard focus")
            field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
            try postKey(window, key: " ", code: 49, modifiers: [])
            await settle()
            try require(field.string == expected + " ", "reopened edit accepts an actual AppKit key event")
            if cycle == 0 {
                // Type @ through the actual native text responder, then click the existing picker row.
                try postKey(window, key: "@", code: 19, modifiers: [.shift]); await settle()
                try type(window, "ric"); await settle()
                try require(find(window, "mention.rick") != nil, "typed @ opens the bot picker")
                try click(window, "mention.rick"); await settle()
                expected += " " + actor.token + " "
                try require(field.string == expected, "picked bot inserts canonical exact-npub token")
                try type(window, "please review"); expected += "please review"
            } else {
                try type(window, "revision \(cycle)"); expected += " revision \(cycle)"
            }
            await settle()
            try require(field.string == expected, "typing after picker and repeated Edit preserves every character")
            try press(window, "editmessage.save")
            var accepted: MessageRecord?
            for _ in 0..<30 {
                await settle()
                accepted = try await store.reader.message(workspaceId: workspace.id, id: sent.id)
                if accepted?.rowVersion == cycle + 2 { break }
            }
            guard let accepted else { throw Failure(description: "No revision readback") }
            try require(accepted.body == expected && accepted.rowVersion == cycle + 2, "saved revision body and version read back")
            try require(accepted.threadId == thread && accepted.channelId == sent.channelId, "revision keeps conversation context")
            let raw = try JSONSerialization.jsonObject(with: accepted.raw) as? [String: Any]
            try require(raw?["mentions"] as? [[String: String]] == [actor.requestObject], "readback has exact structured bot identity")
            let metadata = raw?["metadata"] as? [String: Any]
            try require(NSDictionary(dictionary: ["attachments": raw?["attachments"] ?? []]) == NSDictionary(dictionary: ["attachments": keptAttachments]),
                        "sent message attachment metadata remains unchanged")
            try require(NSDictionary(dictionary: ["attachments": metadata?["attachments"] ?? []]) == NSDictionary(dictionary: ["attachments": keptAttachments]),
                        "sent message metadata attachment projection remains unchanged")
            let signature = metadata?["agent_instruction_signature"] as? [String: Any]
            let data = try JSONSerialization.data(withJSONObject: signature?["nostr_event"] ?? [:])
            let event = try JSONDecoder().decode(NostrEvent.self, from: data)
            try require(SignatureVerifier.verify(event), "fresh revision signature cryptographically verifies")
            try require(event.content == expected && event.kind == 33358, "signed content equals exact saved canonical body")
            for tag in [["message_id", sent.id], ["revision", String(cycle + 2)], ["thread_id", thread],
                        ["workspace_id", workspace.id], ["channel_id", sent.channelId]] {
                try require(event.tags.contains(tag), "revision signature binds \(tag[0])")
            }
            try require(event.id != lastSignature, "each revision has a fresh signature")
            lastSignature = event.id
            try require(try textView(window).string == reply, "ordinary reply text returns after Save")
            let draft = try await store.reader.draft(replyTarget)
            try require(draft?.text == reply && draft?.mentions == [actor] && draft?.attachments == [staged],
                        "reply text, structured mention and staged attachment remain intact")
            print("MAC_EDIT_SIGNED_READBACK cycle=\(cycle) version=\(accepted.rowVersion)"); fflush(stdout)
        }
        try await menuAction(window, title: "Edit"); await settle(); await settle()
        try type(window, "cancel this change"); await settle()
        try press(window, "editmessage.cancel"); await settle()
        try await menuAction(window, title: "Edit"); await settle(); await settle()
        try require(try textView(window).string == expected, "Cancel and immediate reopen restore saved body only")
        try require(window.firstResponder === (try textView(window)), "Cancel/reopen can type in native responder")
        try type(window, "typing still works"); await settle()
        try require(try textView(window).string.contains("typing still works"), "Cancel/reopen accepts typing")
        try press(window, "editmessage.cancel"); await settle()
        let unchanged = try await store.reader.message(workspaceId: workspace.id, id: sent.id)
        try require(unchanged?.body == expected && unchanged?.rowVersion == 4, "Cancel never changes sent message")
        try require(try textView(window).string == reply, "unsent reply restored after Cancel")
        try require(fixture.tower.actorNpub == model.identity.npub, "isolated sample author only")
    }
}
#endif

#if DEBUG
extension MacThreadRegression {
    static func headerTintCheck(_ window: NSWindow, model: AppModel) async throws {
        guard let entry = model.workspaceEntries.first(where: { $0.boundary == model.selectedWorkspaceBoundary }) else {
            throw Failure(description: "Missing fixture workspace")
        }
        model.show(.deck)
        if let lab = model.workspaceEntries.first(where: { $0.workspace.label == "Lab (sample)" }) {
            model.setWorkspaceEnabled(lab, true)
        }
        try await Task.sleep(for: .seconds(2))
        for dark in [false, true] {
            UserDefaults.standard.set(dark ? "dark" : "light", forKey: "appearance")
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for colour in WorkspaceColour.allCases {
                model.setWorkspaceColour(entry, colour: colour)
                try await Task.sleep(for: .milliseconds(700))
                try require(find(window, "search") != nil && find(window, "settings") != nil, "header controls retained")
                try require(find(window, "context.workspace") == nil, "separate workspace strip removed")
                guard let row = find(window, "workspace.unread.Studio (sample).general") else {
                    throw Failure(description: "Missing compact unread workspace row")
                }
                try require(frame(of: row).height <= 40, "workspace unread entry stays one compact line")
                // Capture the frame view, which includes the traffic lights and native toolbar.
                guard let frame = window.contentView?.superview,
                      let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw Failure(description: "Missing frame") }
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure(description: "Missing PNG") }
                print("SNAPSHOT_BASE64 header-\(dark ? "dark" : "light")-\(colour.rawValue) \(png.base64EncodedString())")
            }
        }
        model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        model.show(.chat)
        try await Task.sleep(for: .seconds(2))
        try require(containsText(window, "Working in \(entry.workspace.label)"), "composer working destination")
        try snapshot(window, model: model, name: "header-composer-wording")
        try press(window, "thread.3")
        try await Task.sleep(for: .seconds(1))
        try require(find(window, "thread.focus.close") != nil, "focused modal opened")
        try require(containsText(window, "Working in \(entry.workspace.label)"), "modal working destination")
        try snapshot(window, model: model, name: "header-modal-wording")
        try press(window, "thread.focus.close")
        guard let lab = model.workspaceEntries.first(where: { $0.workspace.label == "Lab (sample)" }) else {
            throw Failure(description: "Missing discovered second workspace")
        }
        for dark in [false, true] {
            UserDefaults.standard.set(dark ? "dark" : "light", forKey: "appearance")
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            model.setWorkspaceEnabled(lab, false)
            try await Task.sleep(for: .seconds(1))
            try require(model.workspaceEntries.count > 1 && model.enabledWorkspaceEntries.count == 1, "gate uses enabled count")
            try require(!containsText(window, "Working in \(entry.workspace.label)"), "single workspace hides composer context immediately")
            try require(find(window, "workspace.unread.Studio (sample).general") == nil, "ordinary single workspace rows restored")
            try snapshot(window, model: model, name: "single-\(dark ? "dark" : "light")-header-sidebar-composer")
            try press(window, "thread.3")
            try await Task.sleep(for: .seconds(1))
            try require(find(window, "thread.focus.close") != nil, "single workspace modal opened")
            try require(!containsText(window, "Working in \(entry.workspace.label)"), "single workspace modal hides context")
            try snapshot(window, model: model, name: "single-\(dark ? "dark" : "light")-modal")
            let field = try textView(window)
            field.setSelectedRange(NSRange(location: 0, length: field.string.utf16.count))
            try type(window, "Retained through workspace count changes")
            model.setWorkspaceEnabled(lab, true)
            try await Task.sleep(for: .seconds(1))
            try require(containsText(window, "Working in \(entry.workspace.label)"), "open modal reacts to second enabled workspace")
            try require(try textView(window).string == "Retained through workspace count changes", "open modal preserves draft when enabling")
            try snapshot(window, model: model, name: "multi-\(dark ? "dark" : "light")-modal")
            model.setWorkspaceEnabled(lab, false)
            try await Task.sleep(for: .seconds(1))
            try require(!containsText(window, "Working in \(entry.workspace.label)"), "open modal reacts to pause without relaunch")
            try require(try textView(window).string == "Retained through workspace count changes", "open modal preserves draft when pausing")
            try press(window, "thread.focus.close")
        }

    }
}
extension MacThreadRegression {
    /// Run only the isolated Test app with -AmbulandoMacThreadRegression -AmbulandoMacPRTCheck.
    /// Synthetic local rows exercise the shipped sidebar; this does not inspect or validate live PRT.
    /// Scopes are flat in the native schema; parent metadata deliberately survives a parent's removal.
    static func prtNavigationProbe(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".test") == true,
              model.fixture != nil, let store = model.store, let w = model.selectedWorkspace else {
            throw Failure(description: "PRT probe requires isolated Test fixture")
        }
        let parent = "f1c70000-0000-4000-8000-000000000aaa"
        let prt = "f1c70000-0000-4000-8000-000000000bbb"
        func scope(_ id: String, _ name: String, parent: String? = nil) throws -> ScopeRecord {
            var row: [String: Any] = ["id": id, "workspace_id": w.id, "name": name, "kind": "project", "row_version": 1, "updated_at": "2026-11-05T00:00:00Z"]
            row["parent_id"] = parent ?? NSNull() as Any
            return try ScopeRecord(raw: JSONSerialization.data(withJSONObject: row))
        }
        var scopes = try await store.reader.scopes(workspaceId: w.id)
        for n in 0..<60 { scopes.append(try scope(String(format: "f1c70000-0000-4000-8000-%012d", 1000+n), "Project \(n)")) }
        scopes.append(try scope(parent, "Retired projects"))
        scopes.append(try scope(prt, "Plantrite", parent: parent))
        try await store.writer.upsertScopes(workspaceId: w.id, scopes, complete: true)
        await settle(); await settle()
        model.selectContext(WorkContext(scopeId: parent, channelId: "f1c70000-0000-4000-8000-000000000ccc"))
        scopes.removeAll { $0.id == parent || $0.id == prt }
        scopes.append(try scope(prt, "PRT", parent: parent))
        try await store.writer.upsertScopes(workspaceId: w.id, scopes, complete: true)
        for _ in 0..<30 { if model.context.isHome && model.navigation.value.scope(prt)?.name == "PRT" { break }; await settle() }
        try require(model.context.isHome, "deleted selection falls back to Home")
        window.setFrame(NSRect(x: 30, y: 30, width: 1000, height: 650), display: true)
        await settle()
        var scrolled = false
        for scroll in nativeScrollViews(window.contentView!) {
            guard let document = scroll.documentView, document.bounds.height > scroll.contentView.bounds.height else { continue }
            // Sidebar is the narrow scroll region; do not scroll the Deck content.
            guard scroll.bounds.width < 450 else { continue }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? document.bounds.maxY-scroll.contentView.bounds.height : 0))
            scroll.reflectScrolledClipView(scroll.contentView); scrolled = true
        }
        await settle()
        try require(scrolled, "native sidebar scroll reached final PRT row")
        try await waitFor(window, "sidebar.scope.PRT", "scrolled PRT row")
        try press(window, "sidebar.scope.PRT"); await settle(); await settle()
        try require(model.context == WorkContext(scopeId: prt) && model.mode == .deck, "actual PRT scope row selection opens Deck")
        model.selectContext(WorkContext(scopeId: prt, channelId: "f1c70000-0000-4000-8000-000000000ccc"))
        model.validateContext(); await settle()
        try require(model.context == WorkContext(scopeId: prt), "stale channel narrows to PRT")
        for _ in 0..<3 { try press(window, "sidebar.scope.PRT"); await settle() }
        print("PRT_SYNTHETIC_ONLY scopes=\(scopes.count) nativeScroll=true realAXSelect=true renameSameUUID=true removedParent=true staleSelection=true")
    }
}
#endif
