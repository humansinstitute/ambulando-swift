import AmbulandoCore
import SwiftUI
import WebKit

// Toolbox (sol `toolbox-manager.js`): the viewer's personal WApps, listed natively. A WApp's UI is a web document its
// publisher owns at an HTTPS address; it opens as an in-app browser tab (`BrowserModel.launch`), as Context Tree
// artifact pages do, where `window.nostr` asks the user before anything is shared or signed. Canvas HTML File naplets
// stay in the bridge-free sandbox below. Workspace-installed bundles use the separate InstalledNappletView host
// and only their declared, currently authorized typed data capabilities.

struct ToolboxView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    #if os(macOS)
    @State private var addingLink: MacSiteListing?
    @State private var archived = LiveQuery<[PersonalWappRecord]>(initial: [])
    #endif
    @State private var wapps = LiveQuery<[PersonalWappRecord]>(initial: [])
    @State private var complete = LiveQuery<Bool>(initial: true)
    @State private var napplets = LiveQuery<[InstalledNapplet]>(initial: [])
    @AppStorage(AppModel.legacyScreeningPreference) private var legacyScreening = false

    var body: some View {
        let nappletKey = WorkspaceSync.nappletsKey(model.connection?.id ?? "", workspace.id)
        List {
            Section("Workspace apps") { RuntimeAppsSection(workspace: workspace, store: store, active: model.mode == .toolbox && model.toolboxPath.isEmpty, management: true) }
            #if os(macOS)
            let localRows = model.siteCards
            Section("Sites on this Mac") {
                Button("Add site…") {
                    if let scope = model.siteScope { addingLink = MacSiteListing(scope: scope) }
                }.accessibilityIdentifier("listing.add")
                ForEach(localRows.filter { $0.row.status == "active" }) { card in
                    let site = card.row
                    MacListingRow(row: .local(site), workspace: workspace, store: store) {
                        Button { model.openListing(site) } label: {
                            VStack(alignment: .leading) {
                                Text(site.draft.name)
                                Text(card.origin).font(.caption).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
            }
            .sheet(item: $addingLink) { site in
                ListingEditor(row: .local(site), workspace: workspace, store: store)
            }
            webListings
            if !archived.value.isEmpty || localRows.contains(where: { $0.row.status == "archived" }) {
                Section("Archived apps") {
                    ForEach(localRows.filter { $0.row.status == "archived" }) { card in
                        let site = card.row
                        MacListingRow(row: .local(site), workspace: workspace, store: store) { Text(site.draft.name) }
                    }
                    ForEach(archived.value) { app in
                        MacListingRow(row: .web(app), workspace: workspace, store: store) { Text(app.title) }
                    }
                }
            }
            #endif
            Section("File apps") { GenericAppsSection(workspace: workspace, store: store, active: model.mode == .toolbox && model.toolboxPath.isEmpty, management: true) }
            Section("Built-in apps") {
                NavigationLink(value: WorkRoute.webContent(workspaceId: workspace.id, source: .workspaceReport)) { Label("Workspace Report", systemImage: "chart.bar.doc.horizontal") }
                    .accessibilityIdentifier("apps.workspace-report")
                NavigationLink(value: WorkRoute.webContent(workspaceId: workspace.id, source: .dailyMetrics)) { Label("Daily Metrics", systemImage: "chart.bar.xaxis") }
                    .accessibilityIdentifier("apps.daily-tracker")
                Toggle("Show Daily Metrics in Apps", isOn: Binding(get: { model.dailyMetricsVisible(workspace) }, set: { model.setDailyMetricsVisible($0, in: workspace) }))
                Toggle("Place Daily Metrics last", isOn: Binding(get: { model.dailyMetricsLast(workspace) }, set: { model.setDailyMetricsLast($0, in: workspace) }))
                // Pilot fallback while the installed Screening Room is validated; remove at cutover.
                Toggle("Show built-in Screening Room (testing)", isOn: $legacyScreening).accessibilityIdentifier("apps.legacy-screening")
            }
            Section("Workspace napplets") {
                if let error = model.syncError(forKey: nappletKey) {
                    Label(error, systemImage: "exclamationmark.icloud").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    Button("Retry workspace napplets") { model.openToolbox(workspace, force: true) }
                }
                ForEach(napplets.value) { napplet in
                    NavigationLink(value: WorkRoute.webContent(workspaceId: workspace.id, source: .installedNapplet(key: napplet.key, title: napplet.title))) {
                        Label { VStack(alignment: .leading) { Text(napplet.title); Text("Installed napplet · version \(napplet.version)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground) } } icon: { Image(systemName: "app.badge") }
                    }.accessibilityIdentifier("napplet.\(napplet.key)")
                }
            }
            #if !os(macOS)
            webListings
            #endif
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        .navigationTitle(managementTitle)
        .refreshable { model.openToolbox(workspace, force: true) }
        .task {
            let w = workspace.id, store = store, connection = model.connection?.id ?? ""
            #if os(macOS)
            archived.start(store: store, matches: { $0.workspaceId == w && $0.table == .toolbox }) {
                try await store.reader.archivedListings(connectionId: connection, workspaceId: w)
            }
            #endif
            wapps.start(store: store, matches: { $0.workspaceId == w && $0.table == .toolbox }) { try await store.reader.personalWapps(connectionId: connection, workspaceId: w) }
            complete.start(store: store, matches: { $0.workspaceId == w && $0.table == .toolbox }) {
                try await store.reader.listSyncComplete(workspaceId: w, key: WorkspaceSync.toolboxKey(w)) ?? true
            }
            napplets.start(store: store, matches: { $0.table == .appState }) { try await store.reader.installedNapplets(connectionId: connection, workspaceId: w) }
            model.openToolbox(workspace)
        }
    }

    private var webListings: some View {
        let key = WorkspaceSync.toolboxKey(workspace.id)
        return Section {
            if let error = model.syncError(forKey: key) {
                Label(error, systemImage: "exclamationmark.icloud").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            } else if wapps.loaded && wapps.value.isEmpty {
                Text(model.canRead ? "WApps you add in the web app appear here." : "Unlock to load your Toolbox.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            }
            ForEach(wapps.value) { wapp in
                #if os(macOS)
                MacListingRow(row: .web(wapp), workspace: workspace, store: store) {
                    launchButton(wapp)
                }
                #else
                launchButton(wapp)
                #endif
            }
        } footer: {
            if !complete.value {
                Text("Tower lists at most \(TowerAPI.personalWappLimit) WApps, so this list may be incomplete.").font(.amb(.caption)).foregroundStyle(Amb.warning)
            }
            #if os(macOS)
            Text("Web apps open in Ambulando. Each signature requires your approval. Listing changes require a connection and write access.")
                .font(.amb(.caption)).fixedSize(horizontal: false, vertical: true)
            #else
            Text("WApps are web apps their publishers own. They open as tabs in the Ambulando browser, where a WApp must ask before it can see your Nostr key and you approve each signature. Adding, editing and placing WApps is done in the web app.")
                .font(.amb(.caption)).fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }

    @ViewBuilder private func launchButton(_ wapp: PersonalWappRecord) -> some View {
        if let url = wapp.safeLaunchURL {
            Button { model.launchAppListing(url) } label: { row(wapp, origin: WebContentPolicy.origin(of: url)) }
                .accessibilityIdentifier("wapp.\(wapp.title)")
        } else {
            row(wapp, origin: nil).opacity(0.6).accessibilityIdentifier("wapp.\(wapp.title)")
        }
    }

    private var managementTitle: String {
        "Manage apps"
    }

    private func row(_ wapp: PersonalWappRecord, origin: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "app.dashed").font(.amb(.title3)).foregroundStyle(Amb.primaryText).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(wapp.title).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                if let d = wapp.description { Text(d).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(2) }
                Text(origin.map { "Web content · \($0)" } ?? "Not opened: its address is not HTTPS").font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground)
            }
        }
    }
}

/// Resolves a web content source and shows it in the labelled view.
struct WebContentView: View {
    @Environment(AppModel.self) private var model
    let source: WebContentSource
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var resolved: Resolved?
    @State private var failure: String?

    enum Resolved: Equatable {
        case html(String, title: String)
    }

    var body: some View {
        Group {
            if case .screeningRoom = source {
                ScreeningRoomView(workspace: workspace, store: store)
                    .id(model.selectedWorkspaceBoundary?.id)
            } else if case .workspaceReport = source {
                WorkspaceReportAppView(workspace: workspace)
            } else if case .dailyMetrics = source {
                DailyMetricsAppView(workspace: workspace)
            } else if case .runtimeApp(let id, _) = source {
                NappletRuntimeView(workspace: workspace, id: id)
            } else if case .installedNapplet(let key, let title) = source {
                InstalledNappletView(key: key, title: title, workspace: workspace)
            } else if let resolved {
                switch resolved {
                case .html(let html, let title):
                    LabelledWebView(content: .html(html), title: title, label: "Web content · HTML artefact from this workspace (no network access)")
                }
            } else if let failure {
                EmptyNote(title: "Cannot open", systemImage: "lock", detail: failure)
            } else {
                ProgressView("Opening…")
            }
        }
        .inlineTitle()
        .task { await resolve() }
    }

    private func resolve() async {
        switch source {
        case .installedNapplet, .dailyMetrics, .workspaceReport, .runtimeApp, .screeningRoom: return
        case .htmlNaplet(let canvas, let naplet, let title):
            guard let sync = model.sync, let connection = model.connection, model.canRead else { failure = "Unlock to open this HTML artefact."; return }
            do {
                let page = try await sync.napletHTML(connection, workspace, canvasId: canvas, napletId: naplet)
                resolved = .html(page.html, title: page.title.isEmpty ? title : page.title)
            } catch {
                failure = (error as? LocalizedError)?.errorDescription ?? "This HTML artefact is not available to you."
            }
        }
    }
}

/// A WKWebView with a persistent label naming where the content comes from. It uses a non-persistent data store (no
/// cookies or storage shared with anything), registers no script bridge, and keeps every navigation — including server
/// redirects and new-window links — on its origin (`WebContentPolicy.decide`). Other HTTPS pages are only offered as
/// a separate tab of the in-app browser (`BrowserModel`, through `openURL`). HTML artefacts get sol's sandbox CSP (no network, frames, forms or plugins).
struct LabelledWebView: View {
    enum Content: Equatable { case url(URL), html(String) }
    let content: Content
    let title: String
    let label: String
    @State private var external: URL?
    @State private var loading = true
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "globe").font(.amb(.caption))
                Text(label).font(.amb(.caption)).lineLimit(2)
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.mini) }
            }
            .foregroundStyle(Amb.warning)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Amb.warningBackground)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("web.label")
            WebViewRepresentable(content: content, loading: $loading) { external = $0 }
        }
        .navigationTitle(title)
        .confirmationDialog("This link leaves \(title).", isPresented: Binding(get: { external != nil }, set: { if !$0 { external = nil } }), titleVisibility: .visible) {
            if let url = external { Button("Open \(url.host ?? "link") in a browser tab") { model.launchAppListing(url); external = nil } }
            Button("Stay here", role: .cancel) { external = nil }
        } message: {
            Text("It opens in a separate browser tab, outside \(title).")
        }
    }
}

/// sol `CANVAS_HTML_CSP`.
private let htmlArtefactCSP = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; media-src data: blob:; frame-src 'none'; child-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"

@MainActor
private struct WebViewRepresentable {
    let content: LabelledWebView.Content
    @Binding var loading: Bool
    let offerExternal: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        #endif
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        view.allowsLinkPreview = false
        switch content {
        case .url(let url):
            coordinator.origin = WebContentPolicy.origin(of: url) ?? ""
            view.load(URLRequest(url: url))
        case .html(let html):
            coordinator.origin = "about:blank"
            let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(htmlArtefactCSP)\"><meta name=\"referrer\" content=\"no-referrer\">"
            view.loadHTMLString(csp + html, baseURL: nil)
        }
        return view
    }


    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let parent: WebViewRepresentable
        var origin = ""
        init(_ parent: WebViewRepresentable) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            // HTML artefacts load once from a string and may not navigate anywhere.
            if origin == "about:blank" {
                if action.navigationType == .other, action.request.url?.absoluteString == "about:blank" { return .allow }
                if let url = action.request.url, let safe = WebContentPolicy.launchURL(url.absoluteString) { await MainActor.run { parent.offerExternal(safe) } }
                return .cancel
            }
            // Subframes follow the same origin rule as the page.
            switch WebContentPolicy.decide(action.request.url, within: origin, newWindow: action.targetFrame == nil) {
            case .allow: return .allow
            case .refuse(let external):
                if let external, action.targetFrame?.isMainFrame != false { await MainActor.run { parent.offerExternal(external) } }
                return .cancel
            }
        }

        /// `target=_blank` and `window.open`: never a second web view. Same-origin targets load in place.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            switch WebContentPolicy.decide(action.request.url, within: origin, newWindow: true) {
            case .allow: if origin != "about:blank" { webView.load(action.request) }
            case .refuse(let external): if let external { parent.offerExternal(external) }
            }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { parent.loading = true }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.loading = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { parent.loading = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { parent.loading = false }
    }
}

#if os(iOS)
extension WebViewRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
extension WebViewRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

/// Apps reuses the Toolbox route so saved links keep their native destinations.
struct AppsView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var launchers = LiveQuery<AppsSnapshot>(initial: AppsSnapshot())
    @State private var managing = false
    #if os(macOS)
    @State private var addingSite: SiteRequest?
    #endif
    @AppStorage(AppModel.legacyScreeningPreference) private var legacyScreening = false
    @State private var ownerBoundary: String?
    @Environment(\.scenePhase) private var scenePhase
    private var active: Bool { model.mode == .toolbox && model.toolboxPath.isEmpty && !managing && scenePhase == .active }
    private var currentBoundary: String? { model.selectedWorkspaceBoundary?.id }
    private var permitted: Bool {
        model.isUnlocked && model.canRead && !model.navigation.value.accessLost && currentBoundary != nil &&
        workspace.id == model.selectedWorkspace?.id && workspace.appNpub == model.selectedWorkspace?.appNpub && ownerBoundary == currentBoundary
    }
    private var canLaunch: Bool { permitted && active }
    private var snapshot: AppsSnapshot { permitted ? launchers.value : AppsSnapshot() }
    private var queryContext: [String] {
        [currentBoundary ?? "", String(model.isUnlocked), String(model.canRead), String(model.navigation.value.accessLost), String(active)]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Apps").font(.amb(.largeTitle).weight(.bold))
                    }
                    Spacer()
                    Button("Manage apps", systemImage: "slider.horizontal.3") { if permitted { managing = true } }.disabled(!permitted)
                        .accessibilityIdentifier("apps.manage")
                }
                #if os(macOS)
                if permitted, let scope = currentBoundary {
                    let key = "private-site-links:" + scope
                    if let error = model.syncError(forKey: key) {
                        privateSyncWarning(error.contains("app_not_found")
                            ? "Private apps need an enabled workspace app registration."
                            : "Couldn’t sync private apps. Check workspace protection and app access.")
                    } else if model.syncStatus.connectionFailures.contains(key) {
                        privateSyncWarning("Couldn’t sync private apps. Check your connection.")
                    }
                }
                #endif
                AppCardGrid {
                    Button { if canLaunch { model.openGoals() } } label: {
                        AppCard(title: "Goals", subtitle: "Your goals and progress", symbol: "target")
                    }.accessibilityIdentifier("apps.goals")
                    Button { if canLaunch { model.openWorkspaceReport(in: workspace) } } label: {
                        AppCard(title: "Workspace Report", subtitle: "Workspace activity at a glance", symbol: "chart.bar.doc.horizontal")
                    }.accessibilityIdentifier("apps.workspace-report")
                    if legacyScreening {
                        Button { if canLaunch { model.openScreeningRoom(in: workspace) } } label: {
                            AppCard(title: "Screening Room (built-in)", subtitle: "Testing fallback", symbol: "film.stack")
                        }.accessibilityIdentifier("apps.screening-room")
                    }
                    if model.dailyMetricsVisible(workspace), !model.dailyMetricsLast(workspace) { dailyMetrics }
                    #if os(macOS)
                    ForEach(permitted ? model.siteCards.filter { $0.row.status == "active" } : []) { card in
                        let site = card.row
                        Button { if canLaunch { model.openListing(site) } } label: {
                            AppCard(title: site.draft.name,
                                    subtitle: card.subtitle,
                                    sources: LauncherLogoSource(site.draft.thumbnail).map { [$0] } ?? [], workspace: workspace)
                        }.accessibilityIdentifier(card.identifier)
                    }
                    #endif
                    ForEach(snapshot.apps) { app in
                        Button { if canLaunch, let url = app.safeLaunchURL { model.launchAppListing(url) } } label: {
                            AppCard(title: app.title, subtitle: app.safeLaunchURL == nil ? "Secure launch URL unavailable" : (app.description ?? "Web app"), sources: app.logoCandidates, workspace: workspace)
                        }.disabled(app.safeLaunchURL == nil).accessibilityIdentifier("wapp.\(app.title)")
                    }
                    #if !os(macOS)
                    ForEach(snapshot.agents, id: \.npub) { agent in
                        Button { if canLaunch, let url = agent.safeURL { model.launchAppListing(url) } } label: {
                            AppCard(title: snapshot.people.name(agent.npub), subtitle: agent.safeURL == nil ? "Secure launch URL unavailable" : "Dive deeper in Autopilot", person: snapshot.people.person(agent.npub))
                        }.disabled(agent.safeURL == nil).accessibilityIdentifier("apps.agent.\(agent.npub)")
                    }
                    #endif
                    ForEach(snapshot.napplets) { app in
                        Button { if canLaunch { model.push(.webContent(workspaceId: workspace.id, source: .installedNapplet(key: app.key, title: app.title)), in: .toolbox) } } label: {
                            AppCard(title: app.title, subtitle: "Workspace napplet", symbol: "app.badge")
                        }.accessibilityIdentifier("napplet.\(app.key)")
                    }
                }.disabled(!canLaunch)
                RuntimeAppsSection(workspace: workspace, store: store, active: active && permitted, cards: true).disabled(!canLaunch)
                GenericAppsSection(workspace: workspace, store: store, active: active && permitted, cards: true).disabled(!canLaunch)
                if model.dailyMetricsVisible(workspace), model.dailyMetricsLast(workspace) { AppCardGrid { dailyMetrics }.disabled(!canLaunch) }
                if !model.isUnlocked || !model.canRead || model.navigation.value.accessLost {
                    Text(model.isUnlocked && model.canRead ? "Workspace access is unavailable." : "Unlock to open your apps.").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
                }
                if let error = launchers.error {
                    Label("Saved apps could not be read: \(error)", systemImage: "exclamationmark.triangle")
                        .font(.amb(.caption)).foregroundStyle(Amb.warning)
                    Button("Retry saved apps") { startLaunchers() }
                }
                if !snapshot.complete {
                    Text("The app list may be incomplete.").font(.amb(.caption)).foregroundStyle(Amb.warning)
                }
                ForEach(refreshKeys, id: \.self) { key in
                    if let error = model.syncError(forKey: key) {
                        HStack {
                            Label(error, systemImage: "exclamationmark.icloud").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            Button("Retry") { refresh(force: true) }
                        }
                    }
                }
            }.padding(24).frame(maxWidth: 1400, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Amb.canvas)
        .navigationTitle("Apps")
        .accessibilityIdentifier("apps.hub")
        #if os(macOS)
        .task(id: [model.siteScope ?? "", String(model.publicSites.revision)]) {
            guard let scope = model.siteScope else { model.publicSites.pins = []; return }
            let saved = await model.publicSites.store.list(scope: scope)
            if !Task.isCancelled && scope == model.siteScope { model.publicSites.pins = saved }
        }
        #endif
        .sheet(isPresented: $managing) {
            NavigationStack {
                ToolboxView(workspace: workspace, store: store)
                    #if os(macOS)
                    .toolbar {
                        Button("Add public site") {
                            if let scope = model.siteScope {
                                addingSite = SiteRequest(scope: scope, alias: "", candidates: [])
                            }
                        }
                    }
                    .sheet(item: $addingSite) { SiteManager(request: $0) }
                    #endif
                    .disabled(!permitted)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { managing = false } } }
                    .navigationDestination(for: WorkRoute.self) { WorkDestination(route: $0) }
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
        .task(id: queryContext) { startLaunchers() }
        .onDisappear { launchers.stop() }
        .onChange(of: model.selectedWorkspaceBoundary?.id) { _, _ in managing = false }
        .onChange(of: model.toolboxPath) { _, _ in managing = false }
        .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { managing = false } }
        .onChange(of: model.canRead) { _, readable in if !readable { managing = false } }
        .onChange(of: model.navigation.value.accessLost) { _, lost in if lost { managing = false } }
    }
    #if os(macOS)
    private func privateSyncWarning(_ message: String) -> some View {
        HStack {
            Label(message, systemImage: "exclamationmark.icloud")
            Button("Retry") { refresh(force: true) }.disabled(!canLaunch).accessibilityIdentifier("apps.private.retry")
        }
    }
    #endif
    private func startLaunchers() {
        guard model.isUnlocked, model.canRead, !model.navigation.value.accessLost, currentBoundary != nil,
              workspace.id == model.selectedWorkspace?.id, workspace.appNpub == model.selectedWorkspace?.appNpub else {
            launchers.stop(); ownerBoundary = nil; return
        }
        guard active else { launchers.pause(); return }
        if ownerBoundary != currentBoundary { launchers.stop() }
        ownerBoundary = currentBoundary
        let w = workspace.id, c = model.connection?.id ?? ""
        #if !os(macOS)
        let agentKey = WorkspaceSync.personalAgentsKey(c, w)
        #endif
        launchers.start(store: store, keepingValue: true, matches: {
            $0.table == .access || $0.table == .appState || $0.table == .profiles || ($0.workspaceId == w && [.toolbox, .members, .agents].contains($0.table))
        }) {
            let apps = try await store.reader.personalWapps(connectionId: c, workspaceId: w)
            #if os(macOS)
            let agents: [PersonalAgentLauncher] = []
            let people = PeopleDirectory()
            #else
            let people = try await store.reader.people(workspaceId: w)
            let saved = try await store.reader.state(agentKey)
            let agents = saved.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([PersonalAgentLauncher].self, from: $0) } ?? []
            #endif
            let napplets = try await store.reader.installedNapplets(connectionId: c, workspaceId: w)
            // Durable identity within each source; equal display names and URLs are not identities.
            var appIDs = Set<String>(), agentIDs = Set<String>(), nappletIDs = Set<String>()
            return AppsSnapshot(apps: apps.filter { appIDs.insert($0.id).inserted },
                agents: agents.filter { agentIDs.insert($0.npub).inserted },
                napplets: napplets.filter { nappletIDs.insert($0.key).inserted },
                people: people,
                complete: try await store.reader.listSyncComplete(workspaceId: w, key: WorkspaceSync.toolboxKey(w)) ?? true)
        }
        refresh()
    }
    private var dailyMetrics: some View {
        Button { if canLaunch { model.openDailyMetrics(in: workspace) } } label: {
            AppCard(title: "Daily Metrics", subtitle: "Your personal daily tracker", symbol: "chart.bar.xaxis")
        }.accessibilityIdentifier("apps.daily-tracker")
    }
    private var refreshKeys: [String] {
        let keys = [WorkspaceSync.toolboxKey(workspace.id), WorkspaceSync.nappletsKey(model.connection?.id ?? "", workspace.id)]
        #if os(macOS)
        return keys
        #else
        return keys + [WorkspaceSync.personalAgentsKey(model.connection?.id ?? "", workspace.id)]
        #endif
    }
    private func refresh(force: Bool = false) {
        guard canLaunch else { return }
        #if os(macOS)
        if let entry = model.enabledWorkspaceEntries.first(where: { $0.id == currentBoundary }) {
            model.refreshPrivateSites(entry, replacePending: force)
        }
        #endif
        model.openToolbox(workspace, force: force)
        #if !os(macOS)
        if let sync = model.sync, let c = model.connection { Task { await sync.refreshPersonalAgentLaunchers(c, workspace, force: force) } }
        #endif
    }
}
private struct AppsSnapshot: Equatable, Sendable {
    var apps: [PersonalWappRecord] = []
    var agents: [PersonalAgentLauncher] = []
    var napplets: [InstalledNapplet] = []
    var people = PeopleDirectory()
    var complete = true
}

struct AppCardGrid<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 16)], spacing: 16, content: content)
            .buttonStyle(.plain)
    }
}

struct AppCard: View {
    let title: String
    let subtitle: String
    var symbol = "app"
    var textIcon: String? = nil
    var sources: [LauncherLogoSource] = []
    var workspace: WorkspaceRecord? = nil
    var person: PersonDisplay? = nil
    @State private var hovering = false
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if let person { PersonAvatar(person: person, size: 44) }
                else if let workspace {
                    LauncherLogoView(sources: sources, initials: PersonInitials.of(title), workspace: workspace, size: 44)
                        #if os(macOS)
                        .id(sources)
                        #endif
                }
                else if let textIcon { Text(textIcon).font(.amb(.title)) }
                else { Image(systemName: symbol).font(.amb(.title2)).foregroundStyle(Amb.primaryText) }
            }
            .frame(width: 48, height: 48).background(Amb.selectedFill, in: RoundedRectangle(cornerRadius: 12)).clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.amb(.headline)).foregroundStyle(Amb.itemHeading).lineLimit(2)
                Text(subtitle).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(3)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .multilineTextAlignment(.leading).padding(18)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .background(hovering ? Amb.selectedFill : Amb.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(hovering ? Amb.primaryText.opacity(0.45) : Amb.border, lineWidth: 1))
        .shadow(color: .black.opacity(hovering ? 0.08 : 0.03), radius: 8, y: 3)
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onHover { hovering = $0 }
    }
}

private extension AppModel {
    func launchAppListing(_ url: URL) {
        #if os(macOS)
        if NSiteAddress.reserved(url) { resolveSite(url); return }
        #endif
        browser.launch(url)
    }
}
