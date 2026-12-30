import AmbulandoCore
import AppKit
import SwiftUI

/// The Mac's main window: a sidebar with the sections and the shared Workspace → Scope → Channel navigation (the same
/// content as the iPhone's drawer), and the current section beside it. Each section keeps its navigation path in the
/// model, so switching sections returns to the same record; only the visible section is drawn, so its toolbar is the
/// window's toolbar.
struct MacWorkspaceShell: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppMode.chatPreference) private var showChat = true
    @AppStorage(AppMode.agentsPreference) private var showAgents = false
    @AppStorage(AppMode.contextPreference) private var showContext = false

    var body: some View {
        let _ = MacHangDiagnostics.shared.mark("shell.body")
        @Bindable var ui = ui
        // Keep split-view membership and the detail hosting view stable while the sidebar is hidden.
        // Removing/reinserting a child during a resize churns AppKit's constraint hierarchy and the live naplets.
        HSplitView {
            MacSidebarPane(visible: ui.sidebarVisible) { MacSidebar() }
            VStack(spacing: 0) {
                if !model.macFocusedArtefact {
                    MacSectionBar(sections: AppMode.visible(chat: showChat, agents: false, context: showContext))
                    Rectangle().fill(Amb.deckDivider).frame(height: 1)
                }
                sectionView(model.mode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.openMention, OpenMentionAction { kind, id in model.openRecord(kind: kind, id: id) })
        }
        .background(MacBackMonitor(model: model))
        .nsiteSheets(model)
        .sheet(item: Binding(get: { model.publicSites.request }, set: { model.publicSites.request = $0 })) {
            SiteManager(request: $0)
        }
        .environment(\.openURL, OpenURLAction { model.handleAppLink($0) })
        .environment(\.openMention, OpenMentionAction { kind, id in model.openRecord(kind: kind, id: id) })
        .onChange(of: model.browser.presentationRequest) { _, _ in openWindow(id: MacWindow.browser) }
        .onChange(of: model.canvasWindowRequest) { _, request in
            guard let request else { return }
            model.canvasWindowRequest = nil
            openWindow(id: MacWindow.canvas, value: request)
        }
        // The context bar's "open navigation" on the Mac reveals the sidebar column.
        .onChange(of: model.sidebarOpen) { _, open in
            guard open else { return }
            ui.sidebarVisible = true
            model.sidebarOpen = false
        }
        .onChange(of: showContext) { _, on in if !on && model.mode == .context { model.mode = .deck } }
        .onChange(of: model.contextSelections) { _, _ in model.resetContextSections() }
        .onChange(of: model.navigation.value) { _, _ in model.validateContext() }
        .onChange(of: ui.showSettings) { _, requested in
            if requested {
                ui.showSettings = false
                openWindow(id: MacWindow.preferences)
            }
        }
        .sheet(item: $ui.management) { $0.view }
        .sheet(isPresented: $ui.showSearch) {
            if let workspace = model.selectedWorkspace, let store = model.store {
                SearchView(workspace: workspace, store: store).id(model.selectedWorkspaceBoundary?.id).frame(minWidth: 620, idealWidth: 720, minHeight: 520, idealHeight: 680)
            }
        }
        .sheet(isPresented: $ui.showNotifications) {
            if let workspace = model.selectedWorkspace, let store = model.store {
                NotificationsView(workspace: workspace, store: store).frame(minWidth: 520, idealWidth: 600, minHeight: 480, idealHeight: 680)
            }
        }
        .sheet(isPresented: $ui.showUnlock) {
            NavigationStack {
                Group {
                    if case .none = model.identity { ImportIdentityView() } else { UnlockView(embedded: true) }
                }
                .background(Amb.background)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { ui.showUnlock = false } } }
            }
            .frame(minWidth: 480, minHeight: 420)
        }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { ui.showUnlock = false } }
    }

    @ViewBuilder private func sectionView(_ section: AppMode) -> some View {
        @Bindable var model = model
        @Bindable var ui = ui
        switch section {
        case .chat:
            ChatStack(showSettings: $ui.showSettings) { banners }
        case .deck:
            SectionStack(section: section, path: $model.deckPath, showSettings: $ui.showSettings, banner: { banners }) {
                workspaceSurface { DeckView(workspace: $0, store: $1) }
            }
        case .tasks:
            SectionStack(section: section, path: $model.tasksPath, showSettings: $ui.showSettings, banner: { banners }) {
                workspaceSurface { TasksView(workspace: $0, store: $1) }
            }
        case .docs:
            SectionStack(section: section, path: $model.docsPath, showSettings: $ui.showSettings, banner: { banners }) {
                workspaceSurface { DocumentsView(workspace: $0, store: $1) }
            }
        case .files:
            SectionStack(section: section, path: $model.filesPath, showSettings: $ui.showSettings, banner: { banners }) {
                workspaceSurface { FilesView(workspace: $0, store: $1) }
            }
        case .agents:
            // A left-sidebar destination beside Routines and Apps, not a channel tab: no context bar.
            SectionStack(section: section, path: $model.agentsPath, showSettings: $ui.showSettings, contextBar: false, banner: { banners }) {
                workspaceSurface { AgentsView(workspace: $0, store: $1) }
            }
        case .context:
            SectionStack(section: section, path: $model.contextPath, showSettings: $ui.showSettings, banner: { banners }) {
                workspaceSurface { ContextTreeView(workspace: $0, store: $1) }
            }
        case .toolbox:
            SectionStack(section: section, path: $model.toolboxPath, showSettings: $ui.showSettings, contextBar: false, banner: { banners }) {
                workspaceSurface { AppsView(workspace: $0, store: $1) }
            }
        }
    }

    @ViewBuilder private var banners: some View {
        FixtureBanner()
        IdentityBanner { ui.showUnlock = true }
    }

    /// A section's root for the selected workspace; a fresh view (and observer) per workspace, so no rows cross over.
    @ViewBuilder private func workspaceSurface<Content: View>(@ViewBuilder _ content: @escaping (WorkspaceRecord, LocalStore) -> Content) -> some View {
        if let workspace = model.selectedWorkspace, let store = model.store {
            content(workspace, store).id(model.selectedWorkspaceBoundary?.id ?? workspace.id)
        } else {
            ContentUnavailableView("No workspace", systemImage: "square.stack.3d.up.slash",
                                   description: Text(model.workspaces.loaded ? "No workspaces for this identity yet." : "Loading saved workspaces…"))
        }
    }
}

/// Workspace navigation stays in the sidebar; product sections sit above every detail surface.
struct MacSidebar: View {
    var body: some View { SidebarContent().background(Amb.card) }
}

/// Two-line unified Mac header:
/// Line 1: sidebar toggle, permanent workspace-avatar Home shortcut, unmistakable location breadcrumb, and trailing actions.
/// Line 2: AppKit-backed underlined text tabs (Deck, Chat, Tasks, Docs, Files) sharing one coordinate space for hit testing.
struct MacSectionBar: View {
    let sections: [AppMode]

    var body: some View {
        VStack(spacing: 0) {
            MacLocationBar()
            MacSectionTabStrip(sections: sections)
        }
        .background(Amb.deckPage)
    }
}

private struct MacSidebarToggle: View {
    @Environment(MacUI.self) private var ui

    var body: some View {
        Button { ui.sidebarVisible.toggle() } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Amb.mutedForeground)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(ui.sidebarVisible ? "Hide Sidebar (⌃⌘S)" : "Show Sidebar (⌃⌘S)")
        .accessibilityLabel(ui.sidebarVisible ? "Hide Sidebar" : "Show Sidebar")
        .accessibilityIdentifier("sidebar.toggle")
    }
}

private struct MacHomeButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let workspace = model.selectedWorkspace
        Button { model.showWorkspaceHome() } label: {
            WorkspaceAvatar(label: workspace?.label ?? "A", workspace: workspace, size: 22)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Home — Workspace Deck (⇧⌘H)")
        .accessibilityLabel("Home")
        .accessibilityValue(model.workspaceHomeSelected ? "1" : "0")
        .accessibilityAddTraits(model.workspaceHomeSelected ? .isSelected : [])
        .accessibilityIdentifier("section.home")
    }
}

private struct MacRefreshButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.dataRefresh.start(model) } label: {
            Group {
                if model.dataRefresh.running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Amb.mutedForeground)
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.dataRefresh.available(model))
        .help("Refresh data (⌘R)")
        .accessibilityLabel("Refresh data")
        .accessibilityIdentifier("header.refresh")
    }
}

private struct MacHeaderLock: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isCurrentViewLocked {
            Button { model.toggleCurrentViewLock() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill").font(.system(size: 11))
                    Text("Locked").font(.amb(.caption))
                }
                .foregroundStyle(Amb.primaryText)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Amb.accent, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            }
            .buttonStyle(.plain)
            .help("Unlock \(model.mode.macTabTitle) view")
            .accessibilityLabel("Unlock \(model.mode.macTabTitle) view")
            .accessibilityIdentifier("header.lock")
        }
    }
}

private struct MacLocationBar: View {
    @Environment(AppModel.self) private var model
    @State private var channelOptions: ChannelOptionsPresentation?

    var body: some View {
        let context = model.context
        let nav = context == .home ? NavigationSnapshot() : model.navigation.value
        let workspace = model.selectedWorkspace
        let scope = nav.scope(context.scopeId)
        let channel = nav.channel(context.channelId)
        HStack(spacing: 10) {
            MacSidebarToggle()
            MacHomeButton()
            MacBreadcrumb(workspace: workspace, scope: scope, channel: channel, label: channel.map(nav.label))
            Spacer(minLength: 8)
            if let channel, SidebarNavigation.isDirectMessageChannel(channel) {
                MacHeaderDMParticipants(channel: channel)
                    .id(model.selectedWorkspaceBoundary?.id)
            }
            MacHeaderLock()
            TransferButton()
            MacRefreshButton()
            if let channel, let workspace {
                MacChannelMenu(channel: channel, workspace: workspace, channelOptions: $channelOptions)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .channelOptionsSheet(channelId: context.channelId, selection: $channelOptions)
    }
}

private struct MacBreadcrumb: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord?
    let scope: ScopeRecord?
    let channel: ChannelRecord?
    let label: String?

    var body: some View {
        HStack(spacing: 6) {
            if let channel, let label {
                let parent = scope?.name ?? workspace?.label ?? "Workspace"
                Button {
                    if let scope { model.chooseInSidebar(WorkContext(scopeId: scope.id)) }
                    else { model.showWorkspaceHome() }
                } label: {
                    Text(parent)
                        .font(.amb(.subheadline))
                        .foregroundStyle(Amb.mutedForeground)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                Text("›").font(.amb(.subheadline)).foregroundStyle(Amb.faint).accessibilityHidden(true)
                let title = SidebarNavigation.isDirectMessageChannel(channel) ? label : "# \(label)"
                Text(title)
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .lineLimit(1)
            } else if let scope {
                Button { model.showWorkspaceHome() } label: {
                    Text(workspace?.label ?? "Workspace")
                        .font(.amb(.subheadline))
                        .foregroundStyle(Amb.mutedForeground)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                Text("›").font(.amb(.subheadline)).foregroundStyle(Amb.faint).accessibilityHidden(true)
                Text(scope.name)
                    .font(.amb(.subheadline).weight(.semibold))
                    .foregroundStyle(Amb.foreground)
                    .lineLimit(1)
            } else {
                Button { model.showWorkspaceHome() } label: {
                    Text("Home")
                        .font(.amb(.subheadline).weight(.semibold))
                        .foregroundStyle(Amb.foreground)
                }
                .buttonStyle(.plain)
                if let workspace {
                    Text("›").font(.amb(.subheadline)).foregroundStyle(Amb.faint).accessibilityHidden(true)
                    Text(workspace.label)
                        .font(.amb(.subheadline))
                        .foregroundStyle(Amb.mutedForeground)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("header.location")
    }
}

private struct MacChannelMenu: View {
    @Environment(AppModel.self) private var model
    let channel: ChannelRecord
    let workspace: WorkspaceRecord
    @Binding var channelOptions: ChannelOptionsPresentation?

    var body: some View {
        NativeMessageActions(items: channelHeaderActions(channel: channel, workspace: workspace),
                             identifier: "header.channelMenu", label: "Channel actions", help: "Channel actions")
            .frame(width: 28, height: 28)
            .accessibilityLabel("Channel actions")
            .accessibilityIdentifier("header.channelMenu")
    }

    private func channelHeaderActions(channel: ChannelRecord, workspace: WorkspaceRecord) -> [NativeMessageAction] {
        let pinned = model.pins.value.isPinned(.channel, channel.id)
        var actions: [NativeMessageAction] = [
            NativeMessageAction(pinned ? "Unpin channel" : "Pin channel", pinned ? "pin.slash" : "pin") {
                model.setPinned(!pinned, type: .channel, id: channel.id, in: workspace)
            }
        ]
        if model.canLockCurrentView {
            let locked = model.isCurrentViewLocked
            actions.append(NativeMessageAction(locked ? "Unlock \(model.mode.macTabTitle) view" : "Keep \(model.mode.macTabTitle) when changing channels",
                                               locked ? "lock.open" : "lock") {
                model.toggleCurrentViewLock()
            })
        }
        actions.append(NativeMessageAction("Manage channel", "gearshape") {
            channelOptions = ChannelOptionsPresentation(id: ChannelOptionsPresentation.key(model, channelId: channel.id), channelId: channel.id)
        })
        return actions
    }
}

private struct MacHeaderDMParticipants: View {
    @Environment(AppModel.self) private var model
    let channel: ChannelRecord
    @State private var displays = LiveQuery<[String: PersonDisplay]>(initial: [:])

    var body: some View {
        let participants = SidebarNavigation.participants(channel)
        let key = MacDisplayKey(boundary: model.selectedWorkspaceBoundary?.id, npubs: Array(participants.prefix(3)))
        if !participants.isEmpty {
            HStack(spacing: -5) {
                ForEach(key.npubs, id: \.self) { npub in
                    PersonAvatar(person: displays.value[npub] ?? .unknown(npub), size: 20)
                        .overlay(Circle().stroke(Amb.deckPage, lineWidth: 1.5))
                }
            }
            .task(id: key) { displays.observeDisplays(key, model: model) }
            .accessibilityLabel("\(participants.count) conversation participants")
            .accessibilityIdentifier("header.dmParticipants")
        }
    }
}

private struct MacSectionTabStrip: View {
    @Environment(AppModel.self) private var model
    let sections: [AppMode]

    var body: some View {
        let font = NSFont.systemFont(ofSize: 13 * TextScale.shared.factor)
        MacNavigationStrip(controls: tabControls, route: model.sectionStripRoute, font: font, leadingInset: 38)
            .frame(maxWidth: .infinity)
            .frame(height: MacNavigationStrip.height(for: font))
    }

    private var tabControls: [MacNavigationControl] {
        sections.filter { $0 != .toolbox }.map { section in
            MacNavigationControl(id: "section.\(section.rawValue)",
                                 title: section.macTabTitle,
                                 image: "",
                                 label: section.macTabTitle,
                                 selected: model.mode == section,
                                 underline: true) {
                if section == .deck { model.showDeckDashboard() }
                else if model.mode == section { model.popToRoot(section) }
                else { model.show(section) }
            }
        }
    }
}

/// Only the pane participates in split sizing. At zero width, wrapping hidden labels can
/// otherwise raise the window's minimum height and push the detail toolbar offscreen.
struct MacSidebarPane<Content: View>: View {
    let visible: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        Color.clear
            .frame(minWidth: visible ? MacSidebarSizing.minimum : 0,
                   idealWidth: visible ? MacSidebarSizing.initial : 0,
                   maxWidth: visible ? MacSidebarSizing.maximum : 0)
            .overlay(alignment: .topLeading) {
                content().frame(minWidth: MacSidebarSizing.minimum, maxWidth: .infinity,
                                maxHeight: .infinity, alignment: .topLeading)
            }
            .clipped()
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .background(MacSidebarSizing(visible: visible))
    }
}

/// HSplitView otherwise allocates near its maximum on first layout, ignoring the ideal width. Apply a saved/default
/// divider position only on attachment or reveal, then let NSSplitView own dragging and window resizing.
struct MacSidebarSizing: NSViewRepresentable {
    static let minimum: CGFloat = 168
    static let initial: CGFloat = 228
    static let maximum: CGFloat = 380
    static let preference = "sidebar.width.v1"
    var visible: Bool

    func makeNSView(context: Context) -> Anchor { Anchor(visible: visible) }
    func updateNSView(_ view: Anchor, context: Context) { view.setVisible(visible) }

    final class Anchor: NSView {
        private var visible: Bool
        private weak var split: NSSplitView?
        nonisolated(unsafe) private var observation: NSObjectProtocol?
        private var applying = false
        private var remembered: CGFloat

        init(visible: Bool) {
            self.visible = visible
            let stored = UserDefaults.standard.double(forKey: MacSidebarSizing.preference)
            remembered = stored.isFinite && stored >= MacSidebarSizing.minimum
                ? min(stored, MacSidebarSizing.maximum) : MacSidebarSizing.initial
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { if let observation { NotificationCenter.default.removeObserver(observation) } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        func setVisible(_ next: Bool) {
            guard visible != next else { return }
            visible = next
            if next {
                // Ignore the intermediate reveal layout until the retained divider position has been reapplied.
                applying = true
                DispatchQueue.main.async { [weak self] in self?.applyPosition() }
            }
        }

        private func attach() {
            var parent = superview
            while let view = parent {
                if let candidate = view as? NSSplitView, candidate.isVertical {
                    guard split !== candidate else { return }
                    if let observation { NotificationCenter.default.removeObserver(observation) }
                    split = candidate
                    applyPosition()
                    observation = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification,
                                                                         object: candidate, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.rememberPosition() }
                    }
                    return
                }
                parent = view.superview
            }
        }

        private func applyPosition() {
            guard visible, let split, split.arrangedSubviews.count >= 2 else { return }
            applying = true
            split.setPosition(remembered, ofDividerAt: 0)
            applying = false
        }

        private func rememberPosition() {
            guard visible, !applying, let width = split?.arrangedSubviews.first?.frame.width,
                  width >= MacSidebarSizing.minimum, width <= MacSidebarSizing.maximum else { return }
            remembered = width
            UserDefaults.standard.set(Double(width), forKey: MacSidebarSizing.preference)
        }
    }
}

/// Only commit a horizontal gesture on lift. A cancelled gesture, momentum, or a
/// change of destination during tracking must never pop a new screen.
struct MacBackGesture {
    // WebKit may hit an internal child even when the document has no scroll bars.
    @MainActor static func startsOnBoard(_ hit: NSView?) -> Bool {
        var view = hit
        while let current = view {
            if current.accessibilityIdentifier() == "board.editor" { return true }
            view = current.superview
        }
        return false
    }

    private var revision: UInt64?
    private var distance: CGFloat = 0
    private var vertical: CGFloat = 0

    mutating func update(_ phase: NSEvent.Phase, dx: CGFloat, dy: CGFloat, revision current: UInt64) -> Bool {
        if phase.contains(.began) {
            revision = current
            distance = 0
            vertical = 0
        }
        guard revision == current, !phase.contains(.cancelled) else { revision = nil; return false }
        distance += dx
        vertical += abs(dy)
        guard phase.contains(.ended) else { return false }
        revision = nil
        return distance >= 90 && distance > 2 * vertical
    }
}

struct MacBackMonitor: NSViewRepresentable {
    let model: AppModel
    func makeNSView(context: Context) -> Monitor {
        let view = Monitor()
        view.start(model)
        return view
    }
    func updateNSView(_ nsView: Monitor, context: Context) {}
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.stop() }

    final class Monitor: NSView {
        private var token: Any?
        private var gesture = MacBackGesture()
        func start(_ model: AppModel) {
            token = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .swipe, .scrollWheel]) { [weak self, weak model] event in
                guard let self, let model, let window, (event.window ?? NSApp.keyWindow) === window,
                      window.attachedSheet == nil, !model.composingThread else { return event }
                if event.type == .keyDown {
                    // A first responder can otherwise consume Command-[ before the Go menu.
                    guard event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
                          event.charactersIgnoringModifiers == "[" else { return event }
                    if !event.isARepeat { model.navigateBack() }
                    return nil
                }
                var hit: NSView?
                if event.type == .swipe || event.phase.contains(.began) {
                    // Only .began can arm Back. Leaving it disarmed protects the entire
                    // pan even when later events land outside the board.
                    gesture = MacBackGesture()
                    if let content = window.contentView {
                        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                        hit = content.hitTest(point)
                    }
                    if MacBackGesture.startsOnBoard(hit) { return event }
                }
                if event.type == .swipe {
                    guard event.deltaX > 0, !event.phase.contains(.cancelled) else { return event }
                } else {
                    guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return event }
                    if event.phase.contains(.began) {
                        // Leave horizontal controls, boards and embedded browsers in charge of their gestures.
                        var view = hit
                        while let current = view {
                            if let scroll = current as? NSScrollView,
                               scroll.hasHorizontalScroller || (scroll.documentView?.bounds.width ?? 0) > scroll.contentSize.width + 1 {
                                return event
                            }
                            view = current.superview
                        }
                    }
                    guard gesture.update(event.phase, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                                         revision: model.linkRevision) else { return event }
                }
                model.navigateBack()
                return nil
            }
        }
        func stop() {
            if let token { NSEvent.removeMonitor(token) }
            token = nil
        }
    }
}

/// Keep the original selection so management's workspace-change guard can fence stale editors.
struct MacManagementRequest: Identifiable {
    let id = UUID()
    let workspace: WorkspaceRecord
    let connection: ConnectionRecord

    @MainActor var view: some View {
        WorkspaceManagementView(workspace: workspace, connection: connection)
    }
}

struct MacAvatarActions: View {
    @Environment(AppModel.self) private var model
    let openPreferences: () -> Void
    let manage: (MacManagementRequest) -> Void

    var body: some View {
        Button("App Settings", systemImage: "gearshape", action: openPreferences)
            .accessibilityIdentifier("avatar.preferences")
        Button("Manage Workspace", systemImage: "building.2") {
            guard let workspace = model.selectedWorkspace, let connection = model.connection else { return }
            manage(MacManagementRequest(workspace: workspace, connection: connection))
        }
        .disabled(model.selectedWorkspace == nil || model.connection == nil)
        .accessibilityIdentifier("avatar.manage")
        Divider()
        Text(verbatim: "Build: \(AppBuild.version)-\(AppBuild.number)-\(Device.name)")
            .accessibilityIdentifier("avatar.build")
    }
}
