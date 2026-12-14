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
            MacSidebar()
                .frame(minWidth: ui.sidebarVisible ? MacSidebarSizing.minimum : 0,
                       idealWidth: ui.sidebarVisible ? MacSidebarSizing.initial : 0,
                       maxWidth: ui.sidebarVisible ? MacSidebarSizing.maximum : 0)
                .clipped()
                .opacity(ui.sidebarVisible ? 1 : 0)
                .allowsHitTesting(ui.sidebarVisible)
                .accessibilityHidden(!ui.sidebarVisible)
                .background(MacSidebarSizing(visible: ui.sidebarVisible))
            VStack(spacing: 0) {
                if !model.macFocusedArtefact {
                MacSectionBar(sections: AppMode.visible(chat: showChat, agents: false, context: showContext))
                Divider()
                }
                sectionView(model.mode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.openMention, OpenMentionAction { kind, id in model.openRecord(kind: kind, id: id) })
        }
        .background(MacBackMonitor(model: model))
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

/// AppKit owns the entire Mac strip so native hit testing and scrolling share one coordinate space.
struct MacSectionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let sections: [AppMode]
    var body: some View {
        MacNavigationStrip(controls: controls, route: model.sectionStripRoute)
            .frame(maxWidth: .infinity)
            .frame(height: MacNavigationStrip.height())
            .background(Amb.card)
    }
    private var controls: [MacNavigationControl] {
        var items = [MacNavigationControl(id: "sidebar.toggle", title: "", image: "sidebar.left",
                                          label: ui.sidebarVisible ? "Hide Sidebar" : "Show Sidebar", width: 44) { ui.sidebarVisible.toggle() },
                     MacNavigationControl(id: "section.home", title: "Home", image: "globe",
                                          selected: model.workspaceHomeSelected) { model.showWorkspaceHome() }]
        items += sections.filter { $0 != .toolbox }.map { section in
            MacNavigationControl(id: "section.\(section.rawValue)", title: section.title, image: section.systemImage,
                                 selected: section == .deck ? model.deckDashboardSelected : model.mode == section) {
                if section == .deck { model.showDeckDashboard() }
                else if model.mode == section { model.popToRoot(section) } else { model.show(section) }
            }
        }
        return items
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
                if event.type == .swipe {
                    guard event.deltaX > 0, !event.phase.contains(.cancelled) else { return event }
                } else {
                    guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return event }
                    if event.phase.contains(.began) {
                        gesture = MacBackGesture()
                        // Leave horizontal controls, boards and embedded browsers in charge of their gestures.
                        var view = window.contentView?.hitTest(event.locationInWindow)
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
