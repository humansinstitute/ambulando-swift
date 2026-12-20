import AmbulandoCore
import SwiftUI
import WebKit
import UniformTypeIdentifiers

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
    @State private var files = [PersonalApp]()
    @State private var document: PersonalApp?
    @State private var kept = Set<String>()
    @State private var library = PersonalLibraryModel()
    @State private var editing: PersonalApp?
    @State private var adding = false
    @State private var details: PersonalApp?
    @State private var removing: PersonalApp?
    @State private var search = ""
    @State private var archived = false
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
                #if !GRANDPARENT_CHAT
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
                #if os(iOS) && !GRANDPARENT_CHAT
                if permitted, let scope = currentBoundary {
                    PhonePrivateApps(model: model, scope: scope, active: canLaunch).id(scope)
                }
                #endif
                if permitted {
                    personalGrid
                        .background {
                            GenericAppsSection(workspace:workspace,store:store,active:active || managing,cards:true,verified:{ verified in
                                files = verified.enumerated().compactMap { i,item in
                                    try? PersonalApp.make(kind:"file",ref:workspace.id.lowercased() + "/" + item.id.lowercased(),
                                        name:item.binding.title,order:i)
                                }
                            }).hidden().accessibilityHidden(true)
                        }
                        .task(id: migrationKey) { await library.importLegacy(legacy) }
                }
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
        .sheet(item:$document) { app in
            MarketplaceDocument(app:app)
        }
        .sheet(isPresented: $managing) {
            NavigationStack {
                management
                    .disabled(!permitted)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { managing = false } } }
                    .navigationDestination(for: WorkRoute.self) { WorkDestination(route: $0) }
            }
            #if os(macOS)
            .frame(width: 580, height: 600)
            #endif
        }
        .task(id: queryContext) { startLaunchers() }
        .modifier(NSiteAppsLifecycle(scope: currentBoundary, active: canLaunch) { await library.reload() })
        .task(id: [currentBoundary ?? "",String(permitted),String(scenePhase == .active)]) {
            guard permitted, let sync = model.sync, let connection = model.connection, let scope = currentBoundary else {
                library = PersonalLibraryModel()
                return
            }
            guard scenePhase == .active else { return }
            let controller = library.scope == scope ? library : PersonalLibraryModel()
            library = controller
            await controller.observe(scope:scope,connection:connection,sync:sync,root:model.fixture?.directory ?? URL.applicationSupportDirectory)
        }
        .onDisappear { launchers.stop() }
        .onChange(of: model.selectedWorkspaceBoundary?.id) { _, _ in managing = false; files = []; kept = [] }
        .onChange(of: model.toolboxPath) { _, _ in managing = false }
        .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { managing = false } }
        .onChange(of: model.canRead) { _, readable in if !readable { managing = false } }
        .onChange(of: model.navigation.value.accessLost) { _, lost in if lost { managing = false } }
    }
    #if !GRANDPARENT_CHAT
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
        guard active || managing else { launchers.pause(); return }
        if ownerBoundary != currentBoundary { launchers.stop() }
        ownerBoundary = currentBoundary
        let w = workspace.id, c = model.connection?.id ?? ""
        let context = model.connection.flatMap { connection in
            model.sync.flatMap { sync in (try? sync.runtimeContext(connection,workspace)).map { (connection,$0) } }
        }
        launchers.start(store:store,keepingValue:true,matches: {
            $0.table == .access || $0.table == .appState || ($0.workspaceId == w && $0.table == .toolbox)
        }) {
            var apps = try await store.reader.personalWapps(connectionId:c,workspaceId:w)
            #if os(macOS)
            apps += try await store.reader.archivedListings(connectionId:c,workspaceId:w)
            #endif
            let napplets = try await store.reader.installedNapplets(connectionId:c,workspaceId:w)
            var runtime = [RuntimeInstallation]()
            if let (connection,scope) = context {
                runtime = (try? await store.reader.runtimeApps(connection:connection,workspace:workspace,context:scope)) ?? []
            }
            return AppsSnapshot(apps:apps,runtime:runtime,napplets:napplets,
                complete:try await store.reader.listSyncComplete(workspaceId:w,key:WorkspaceSync.toolboxKey(w)) ?? true)
        }
        refresh()
    }
    private var refreshKeys: [String] {
        [WorkspaceSync.toolboxKey(workspace.id), WorkspaceSync.nappletsKey(model.connection?.id ?? "",workspace.id)]
    }
    private func refresh(force: Bool = false) {
        guard canLaunch else { return }
        #if !GRANDPARENT_CHAT
        if let entry = model.enabledWorkspaceEntries.first(where: { $0.id == currentBoundary }) {
            model.refreshPrivateSites(entry, replacePending: force)
        }
        #endif
        model.openToolbox(workspace, force: force)
        if let sync = model.sync, let c = model.connection { Task { await sync.scheduleRuntimeApps(c,workspace,force:force) } }
    }
}
/// Loads local installations and schedules one targeted, throttled metadata check per
/// installation. Launch never waits for it. Consent from elsewhere reloads the library.
private struct NSiteAppsLifecycle: ViewModifier {
    @Environment(AppModel.self) private var model
    let scope: String?
    let active: Bool
    let reload: () async -> Void

    func body(content: Content) -> some View {
        #if GRANDPARENT_CHAT
        content
        #else
        content
            .task(id: [scope ?? "", String(active)]) {
                guard active, let scope else { return }
                await model.ensureNSitesLoaded()
                for install in model.nsites.installs[scope] ?? [] { model.checkNSiteUpdate(install) }
            }
            .onChange(of: model.nsites.libraryRevision) { _, _ in Task { await reload() } }
        #endif
    }
}

private struct AppsSnapshot: Equatable, Sendable {
    var apps: [PersonalWappRecord] = []
    var runtime: [RuntimeInstallation] = []
    var napplets: [InstalledNapplet] = []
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

@MainActor @Observable private final class PersonalLibraryModel {
    var scope = ""
    var ready = false
    var snapshot: PersonalAppStore.Snapshot?
    var store: PersonalAppStore?
    var error: String?
    var entries: [PersonalApp] { snapshot?.entries ?? [] }

    func observe(scope: String, connection: ConnectionRecord, sync: WorkspaceSync,root:URL) async {
        self.scope = scope
        do {
            let local = try await Task.detached { try PersonalAppStore(connection:connection,sync:sync,root:root) }.value
            try Task.checkCancellation()
            store = local
            snapshot = try await local.cached()
            while !Task.isCancelled {
                await refresh()
                try await Task.sleep(for:.seconds(30))
            }
        } catch { if !Task.isCancelled { self.error = "Couldn’t read your saved apps." } }
    }

    /// Another writer (installation consent) committed to the same local snapshot.
    func reload() async {
        guard let store, let local = try? await store.cached() else { return }
        snapshot = local
        await refresh()
    }

    func refresh() async {
        guard let store else { return }
        do {
            _ = try await store.refresh()
            try Task.checkCancellation()
            snapshot = try await store.cached()
            error = nil
            ready = true
        } catch {
            if !Task.isCancelled {
                if case TowerError.http(let status,_,_) = error, [404,405,501].contains(status) {
                    self.error = "Personal Apps sync is unavailable on this NStack. Changes stay on this device."
                } else if case LibraryFailure.full = error { self.error = "Library exceeds 65,535 bytes. Shorten descriptions or links to resume sync." }
                else { self.error = "Sync paused. Your changes stay on this device." }
            }
        }
    }

    func importLegacy(_ entries: [PersonalApp]) async {
        guard ready, let store, let snapshot, !entries.isEmpty else { return }
        do {
            let next = try await store.migrate(entries,replacing:snapshot)
            if next != snapshot {
                self.snapshot = next
                if next.pending { Task { await refresh() } }
            }
        } catch { if !Task.isCancelled { self.error = "Review existing apps in Add app." } }
    }

    func save(_ app: PersonalApp, readd: Bool = false, move: Int = 0, displayed: [PersonalApp]? = nil) {
        guard let store, let snapshot else { return }
        var list = displayed ?? snapshot.entries
        if let index = list.firstIndex(where: { $0.id == app.id }) {
            list[index] = app
            if move != 0 {
                let visible = list.indices.filter { list[$0].state == app.state }
                guard let i = visible.firstIndex(of:index), visible.indices.contains(i + move) else { return }
                list.swapAt(index,visible[i + move])
                for i in list.indices where list[i].state != .removed { list[i].order = i }
            }
        } else { list.append(app) }
        Task {
            do {
                self.snapshot = try await store.edit(list,replacing:snapshot,readd:readd ? app.id : nil)
                await refresh()
            } catch { self.error = "Couldn’t save. Review your library and try again." }
        }
    }
}

private extension AppsView {
    /// An installation whose user chose "Show in Apps" projects its File card until the library saves it.
    /// Installations without that choice (including migrated ones) never write a card.
    var installedNSiteCards: [PersonalApp] {
        #if GRANDPARENT_CHAT
        return []
        #else
        guard permitted, let scope = currentBoundary else { return [] }
        return (model.nsites.installs[scope] ?? []).filter {
            $0.workspaceID == workspace.id.lowercased() && model.nsites.pendingCards.contains($0.id)
        }.compactMap {
            try? NSiteAppCard.entry(workspaceID: $0.workspaceID, fileID: $0.fileID, name: $0.name)
        }
        #endif
    }
    func installation(_ app: PersonalApp) -> NSiteInstallation? {
        #if GRANDPARENT_CHAT
        return nil
        #else
        guard let file = NSiteAppCard.fileID(of: app, workspaceID: workspace.id) else { return nil }
        return model.nsiteInstallation(fileID: file)
        #endif
    }
    var legacy: [PersonalApp] {
        let sources = available
        var result = sources.filter { ["file","napplet"].contains($0.definition.kind) }
        let projected = Set(result.map(\.id))
        result += installedNSiteCards.filter { !projected.contains($0.id) }
        #if os(macOS)
        result += sources.filter { ["web","nsite"].contains($0.definition.kind) }
        #endif
        let owned = Set(snapshot.apps.filter { $0.ownerNpub == model.connection?.signerNpub && $0.ownerNpub != nil }.map { "wapp:" + workspace.id.lowercased() + "/" + $0.id })
        result += sources.filter { owned.contains($0.id) }
        return result
    }
    var displayedEntries: [PersonalApp] {
        guard let saved = library.snapshot, library.scope == currentBoundary else { return [] }
        return saved.entries + PersonalAppStore.missingInstallations(legacy, in:saved.entries + saved.suggestions)
    }

    #if os(macOS)
    // Installation identity, edits and archive state stay in the scoped Mac catalog.
    var privateCards: [AppModel.SiteCard] {
        guard permitted else { return [] }
        let installed = Set((model.installedPrivateSites + model.linkedPrivateSites).map(\.id))
        return model.siteCards.filter { installed.contains($0.row.id) }
    }
    /// The source File card is canonical. Older local listings stay saved and manageable but are not shown twice.
    var gridPrivateCards: [AppModel.SiteCard] {
        let fileCards = Set(displayedEntries.filter { $0.state != .removed }.compactMap { NSiteAppCard.fileID(of: $0, workspaceID: workspace.id) })
        let replaced = Set(model.installedPrivateSites.filter { fileCards.contains($0.fileID) }.map(\.id))
        return privateCards.filter { !replaced.contains($0.row.id) }
    }
    #endif

    var migrationKey: [String] {
        [currentBoundary ?? "",String(library.ready),String(library.snapshot?.pending ?? false), String(library.snapshot?.review != nil)] +
        legacy.map { $0.id + $0.title + $0.state.rawValue }
    }
    var personalGrid: some View {
        let entries = displayedEntries.filter { $0.state == .active }
        #if os(macOS)
        let local = gridPrivateCards.filter { $0.row.status == "active" }
        let empty = entries.isEmpty && local.isEmpty
        #else
        let empty = entries.isEmpty
        #endif
        return VStack(alignment:.leading,spacing:14) {
            if library.scope == currentBoundary {
                if let error = library.error { Text(error).foregroundStyle(.secondary) }
                if let error = library.error, !error.isEmpty, !library.ready {
                    existingChoices
                }
                if empty && library.snapshot != nil {
                    Button("Discover apps") { managing = true }
                }
                if library.snapshot?.review != nil { Text("Changes on another device need review in Manage apps.") }
                if library.snapshot?.suggestions.isEmpty == false { Text("Some older customizations need review in Manage apps.") }
                if empty && library.snapshot != nil {
                    ContentUnavailableView("Choose your apps",systemImage:"square.grid.2x2",description:Text("Discover apps or add a link in Manage apps."))
                }
                AppCardGrid {
                    ForEach(entries) { app in
                        let install = installation(app)
                        Button { launch(app) } label: {
                            AppCard(title:app.title,subtitle:install?.cardSubtitle ?? app.summary,
                                    sources:app.thumbnail.flatMap { LauncherLogoSource($0) }.map { [$0] } ?? [],workspace:workspace)
                        }.accessibilityIdentifier(app.definition.kind == "file" ? "generic.app." + String(app.definition.ref.split(separator:"/").last ?? "") : "library." + app.id)
                        .contextMenu {
                            #if !GRANDPARENT_CHAT
                            if let install { NSiteCardMenu(install: install) }
                            #endif
                            Button("Manage apps") { managing = true }
                        }
                    }
                    #if os(macOS)
                    ForEach(local) { card in
                        Button { if canLaunch { model.openListing(card.row) } } label: {
                            AppCard(title:card.row.draft.name,subtitle:card.subtitle,
                                    sources:LauncherLogoSource(card.row.draft.thumbnail).map { [$0] } ?? [],workspace:workspace)
                        }.accessibilityIdentifier(card.identifier)
                        .contextMenu { Button("Manage apps") { managing = true } }
                    }
                    #endif
                }.disabled(!canLaunch)
            }
        }
    }

    var existingChoices: some View {
        let existingIDs = Set(displayedEntries.map(\.id))
        let rows = available.filter { $0.state == .active && !existingIDs.contains($0.id) }
        return DisclosureGroup("Existing workspace apps") {
            Text("Open an existing item without importing it. Your saved choices are unchanged.")
                .font(.caption)
            ForEach(rows.indices,id:\.self) { index in
                Button(rows[index].title) { launch(rows[index],existing:true) }
            }
        }
    }

    func launch(_ app: PersonalApp, existing: Bool = false) {
        guard canLaunch, library.scope == currentBoundary else { return }
        if existing {
            guard !library.ready,library.error != nil,available.contains(app),!library.entries.contains(where:{ $0.id == app.id }) else { return }
        } else if !displayedEntries.contains(app) { return }
        switch app.id {
        case "builtin:goals": model.openGoals()
        case "builtin:workspace-report": model.openWorkspaceReport(in:workspace)
        case "builtin:daily-metrics": model.openDailyMetrics(in:workspace)
        default:
            if ["web","nsite"].contains(app.definition.kind), let url = WebContentPolicy.launchURL(app.destination) {
                #if !os(macOS) && !GRANDPARENT_CHAT
                if app.definition.kind == "nsite" || NSiteAddress.reserved(url) {
                    // Private aliases open only a verified installation in this workspace.
                    model.resolveInstalledAlias(url)
                    return
                }
                #endif
                model.launchAppListing(url)
                return
            }
            if app.definition.kind == "github" { document = app; return }
            let prefix = workspace.id.lowercased() + "/"
            guard app.definition.ref.hasPrefix(prefix) else { model.notice = "Open the original workspace to use this app."; return }
            let key = String(app.definition.ref.dropFirst(prefix.count))
            switch app.definition.kind {
            case "file":
                #if GRANDPARENT_CHAT
                model.push(.file(workspaceId: workspace.id, fileId: key), in: .toolbox)
                #else
                model.openFileApp(workspaceID: workspace.id, fileID: key)
                #endif
            case "wapp":
                if let url = snapshot.apps.first(where: { $0.id == key && $0.status == "active" })?.safeLaunchURL { model.launchAppListing(url) }
                else { model.notice = "App unavailable in this workspace." }
            case "napplet":
                if let installed = snapshot.napplets.first(where: { $0.key == key }) {
                    model.push(.webContent(workspaceId:workspace.id,source:.installedNapplet(key:key,title:installed.title)),in:.toolbox)
                } else if snapshot.runtime.contains(where: { $0.id == key }) {
                    model.push(.webContent(workspaceId:workspace.id,source:.runtimeApp(id:key,title:app.title)),in:.toolbox)
                } else { model.notice = "Check the app installation in its original workspace." }
            default: model.notice = "No approved release is available."
            }
        }
    }
}

private extension AppsView {
    var management: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) { managementRows }.padding()
        }
        .navigationTitle("Manage apps")
        .sheet(item:$editing) { app in
            PersonalEditor(app:app) { library.save($0) }
        }
        .sheet(item:$details) { app in
            VStack(alignment:.leading,spacing:12) {
                Text(app.title).font(.title2)
                Text(app.summary)
                Text(app.id).textSelection(.enabled)
                Text(app.destination).textSelection(.enabled)
                Text(app.definition.publisher ?? "Publisher unavailable")
                Text(app.definition.version ?? "No version")
                Text("Permissions · " + (app.definition.permissions.isEmpty ? "None declared" : app.definition.permissions.joined(separator:", ")))
                if let snap = library.snapshot, snap.suggestions.contains(app),snap.review == nil,
                   let local = library.store {
                    Button("Use this customization") {
                        Task {
                            do {
                                library.snapshot = try await local.review(app,use:true,replacing:snap)
                                details = nil
                                await library.refresh()
                            } catch { library.error = "Review the latest app before applying changes." }
                        }
                    }
                    Button("Keep current version") {
                        Task {
                            do { library.snapshot = try await local.review(app,use:false,replacing:snap); details = nil }
                            catch { library.error = "Review the latest app before applying changes." }
                        }
                    }
                }
                Button("Done") { details = nil }
            }.padding()
        }
        .alert("Remove from your library?",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),presenting:removing) { app in
            Button("Remove",role:.destructive) {
                var changed = app
                changed.state = .removed
                library.save(changed)
            }
            Button("Cancel",role:.cancel) {}
        } message: { _ in Text("The app and its data will be kept.") }
        .sheet(isPresented:$adding) {
            NavigationStack {
                PersonalDiscovery(workspace:workspace,store:store,library:library,candidates:available,displayed:displayedEntries)
                    .toolbar { Button("Done") { adding = false } }
                    .navigationDestination(for:WorkRoute.self) { WorkDestination(route:$0) }
            }
            #if os(macOS)
            .frame(width:560,height:550)
            #endif
        }
    }

    @ViewBuilder var managementRows: some View {
        let rows = displayedEntries
        #if os(macOS)
        let local = privateCards
        let localActive = local.filter { $0.row.status == "active" }.count
        let localArchived = local.count - localActive
        #else
        let localActive = 0, localArchived = 0
        #endif
        Group {
            TextField("Search apps",text:$search).textFieldStyle(.roundedBorder)
            if let message = library.error { Text(message).foregroundStyle(.secondary) }
            if let remote = library.snapshot?.review {
                Section("Another device changed your library") {
                    Text("Your edits remain on this device. Compare them with these saved apps before discarding local edits.")
                    ForEach(remote) { item in
                        Button(item.title + " · " + item.state.rawValue) { details = item }
                    }
                    ForEach(library.entries.filter { local in
                        !remote.contains(local) && !remote.contains { $0.id == local.id && $0.state == .removed }
                    }) { local in
                        Toggle("Keep local · " + local.title + " · " + local.state.rawValue,isOn:Binding(
                            get:{ kept.contains(local.id) },
                            set:{ if $0 { kept.insert(local.id) } else { kept.remove(local.id) } }))
                    }
                    Button("Use server version except selected changes") {
                        guard let old = library.snapshot, let store = library.store else { return }
                        Task {
                            do { library.snapshot = try await store.reconcile(old,keeping:kept); kept = []; await library.refresh() }
                            catch { library.error = "Reopen Apps to review changes." }
                        }
                    }
                }
            }
            if let suggestions = library.snapshot?.suggestions, !suggestions.isEmpty {
                Section("Review older customizations") {
                    ForEach(suggestions.indices,id:\.self) { i in
                        Button(suggestions[i].title) { details = suggestions[i] }
                    }
                }
            }
            Section {
                Button("Add app",systemImage:"plus") { adding = true }.accessibilityIdentifier("library.add")
                Picker("Show",selection:$archived) {
                    Text("Active (\(rows.filter { $0.state == .active }.count + localActive))").tag(false)
                    Text("Archived (\(rows.filter { $0.state == .archived }.count + localArchived))").tag(true)
                }.pickerStyle(.segmented)
                #if os(macOS)
                ForEach(local.filter {
                    $0.row.status == (archived ? "archived" : "active") &&
                    (search.isEmpty || $0.row.draft.name.localizedCaseInsensitiveContains(search))
                }) { card in
                    MacListingRow(row:.local(card.row),workspace:workspace,store:store) {
                        VStack(alignment:.leading) {
                            Text(card.row.draft.name).font(.headline)
                            Text(card.subtitle).foregroundStyle(.secondary)
                        }
                    }
                }
                #endif
                ForEach(rows.filter {
                    $0.state == (archived ? .archived : .active) && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search))
                }) { app in
                    HStack {
                        LauncherLogoView(sources:app.thumbnail.flatMap { LauncherLogoSource($0) }.map { [$0] } ?? [],
                                         initials:PersonInitials.of(app.title),workspace:workspace,size:34)
                        VStack(alignment:.leading) {
                            Text(app.title).font(.headline)
                            Text(app.summary).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { editing = app }.buttonStyle(.borderless)
                            .accessibilityIdentifier("library.edit." + app.id)
                        Menu {
                            Button("Details") { details = app }
                            Button("Move up") { library.save(app,move:-1,displayed:rows) }
                            Button("Move down") { library.save(app,move:1,displayed:rows) }
                            Button(archived ? "Restore" : "Archive") {
                                var changed = app
                                changed.state = archived ? .active : .archived
                                library.save(changed)
                            }
                            Button("Remove from library",role:.destructive) { removing = app }
                        } label: { Image(systemName:"ellipsis.circle") }.accessibilityLabel("Manage " + app.title)
                    }
                }
            }.disabled(library.snapshot == nil || library.snapshot?.review != nil)
        }
    }

    var available: [PersonalApp] {
        var result = files.filter { $0.definition.ref.hasPrefix(workspace.id.lowercased() + "/") }
        let prefix = workspace.id.lowercased() + "/"
        for app in snapshot.apps where app.safeLaunchURL != nil {
            if var entry = try? PersonalApp.make(kind:"wapp",ref:prefix + app.id,name:app.title,description:app.description ?? "",order:max(app.sortOrder,0)) {
                if let url = app.iconURL, url.hasPrefix("https://") { entry.overrides["thumbnail_url"] = url }
                #if os(macOS)
                if app.hidesThumbnail { entry.overrides.updateValue(nil,forKey:"thumbnail_url") }
                #endif
                if app.status == "archived" { entry.state = .archived }
                guard (try? entry.validate()) != nil else { continue }
                result.append(entry)
            }
        }
        // Match the host precedence in launch(_:existing:) when both catalogs use the same key.
        let installedKeys = Set(snapshot.napplets.map(\.key))
        for runtime in snapshot.runtime where !runtime.removed && !installedKeys.contains(runtime.id) {
            if let entry = try? PersonalApp.make(kind:"napplet",ref:prefix + runtime.id,name:runtime.manifest.title) {
                result.append(entry)
            }
        }
        for app in snapshot.napplets {
            if let entry = try? PersonalApp.make(kind:"napplet",ref:prefix + app.key,name:app.title) { result.append(entry) }
        }
        #if os(macOS)
        let privateIDs = Set((model.installedPrivateSites + model.linkedPrivateSites).map(\.id))
        for row in model.siteRows where !privateIDs.contains(row.id) {
            let draft = row.draft
            guard let url = URL(string:draft.normalizedDestination), row.target == nil || model.publicSites.pins.contains(where: { $0.id == row.target }),
                  var entry = try? PersonalApp.make(kind:NSiteAddress.reserved(url) ? "nsite" : "web",
                    ref:draft.normalizedDestination,name:draft.name,description:draft.detail,
                    thumbnail:draft.thumbnail.isEmpty ? nil : draft.thumbnail) else { continue }
            if row.status == "archived" { entry.state = .archived }
            if draft.clearThumbnail { entry.overrides.updateValue(nil,forKey:"thumbnail_url") }
            result.append(entry)
        }
        #endif
        return result
    }
}

private struct PersonalDiscovery: View {
    let workspace: WorkspaceRecord
    let store: LocalStore
    let library: PersonalLibraryModel
    let candidates: [PersonalApp]
    let displayed: [PersonalApp]
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @State private var siteRequest: SiteRequest?
    #endif
    @State private var release: AppMarketplace.Release?
    @State private var releaseError = false
    @State private var offers: WorkspaceAppOffers?
    @State private var unavailable = false
    @State private var withdraw: WorkspaceAppOffers.Row?
    @State private var tab = "Explore"
    @State private var search = ""
    @State private var link = ""
    @State private var name = ""
    @State private var error = false
    @Environment(\.dismiss) private var dismiss

    private var choices: [PersonalApp] {
        let defaults = [("goals","Goals"),("daily-metrics","Daily Metrics"),("workspace-report","Workspace Report")]
        var result = tab == "Explore" ? defaults.compactMap { try? PersonalApp.make(kind:"builtin",ref:$0.0,name:$0.1) } : candidates
        if tab == "Workspace" { result += offers?.rows.map(\.app) ?? [] }
        result += library.entries.filter { $0.state == .removed }
        result = result.filter { $0.definition.kind != "github" && $0.definition.permissions.isEmpty }
        var seen = Set(displayed.filter { $0.state != .removed }.map(\.id))
        return result.filter { seen.insert($0.id).inserted && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        VStack {
            Picker("Source",selection:$tab) {
                ForEach(["Explore","Workspace","From link","From file"],id:\.self) { Text($0) }
            }.pickerStyle(.segmented).padding(.horizontal)
            if tab == "From file" {
                AddGenericNappletView(workspace:workspace,store:store,onInstall:{ id,title in
                    if let entry = try? PersonalApp.make(kind:"file",ref:workspace.id.lowercased() + "/" + id.lowercased(),name:title) { add(entry) }
                })
            } else {
                List {
                    if tab == "Explore" {
                        Button("Add NSite") { tab = "From link" }.accessibilityIdentifier("library.add.nsite")
                        Button("Add Napplet from File") { tab = "From file" }.accessibilityIdentifier("library.add.napplet")
                        Button("Browse workspace installations and offers") { tab = "Workspace" }
                    }
                    if tab != "From link" { TextField("Search available apps",text:$search).textFieldStyle(.roundedBorder) }
                    if tab == "From link" {
                        #if os(macOS)
                        Text("For a private NSite, open its .nsite File and choose Install NSite.").font(.caption)
                        Button("Verify signed NSite manifest") {
                            if let scope = model.siteScope { siteRequest = SiteRequest(scope:scope,alias:"",candidates:[]) }
                        }.sheet(item:$siteRequest) { SiteManager(request:$0) }
                        #endif
                        TextField("Name",text:$name)
                        TextField("HTTPS address",text:$link)
                        Button("Add app") {
                            var address = link.trimmingCharacters(in:.whitespacesAndNewlines)
                            if !address.contains("://"), address.lowercased().hasSuffix(".ambulando") {
                                address = "https://" + address
                            }
                            let kind = URL(string:address)?.host?.lowercased().hasSuffix(".ambulando") == true ? "nsite" : "web"
                            #if os(macOS)
                            if let url = URL(string:address), NSiteAddress.reserved(url) {
                                guard let alias = NSiteAddress.alias(url), let scope = model.siteScope,
                                      !model.privateAliasClaimed(alias,scope:scope),
                                      !model.linkedPrivateSites.contains(where: { $0.link?.alias == alias + ".ambulando" })
                                else { error = true; return }
                            }
                            #endif
                            guard let app = try? PersonalApp.make(kind:kind,ref:address,name:name),
                                  !displayed.contains(where: { $0.id == app.id && $0.state != .removed }) else { error = true; return }
                            add(app)
                        }
                        if error { Text("Enter a name and a new HTTPS address without credentials or private tokens. Manage private NSites through Files.") }
                    } else {
                        if tab == "Explore" {
                            Section("Marketplace") {
                                if let releases = try? AppMarketplace.releases(), !releases.isEmpty {
                                    ForEach(releases) { item in
                                        Button(item.definition.name + " · " + (item.definition.version ?? "")) { release = item }
                                            .disabled(!item.definition.permissions.isEmpty)
                                    }
                                } else { Text("No approved releases yet.").foregroundStyle(.secondary) }
                                if releaseError { Text("Couldn’t verify the release. Your installed apps are unchanged.") }
                            }
                        }
                        ForEach(choices) { app in
                            HStack {
                                VStack(alignment:.leading) { Text(app.title); Text(app.definition.ref).font(.caption) }
                                Spacer()
                                Button("Add") { add(app) }
                            }
                        }
                        if tab == "Workspace" {
                            if unavailable { Text("Workspace offers unavailable.") }
                            if let offers, offers.canCurate {
                                Section("Curate workspace offers") {
                                    Text("Share only public app information. Members choose whether to add it.")
                                    ForEach(offers.rows) { row in
                                        if row.app.definition.kind == "web" {
                                            NavigationLink("Edit offer · " + row.app.title) {
                                                PublicOfferForm(existing:row) { definition in await load(.update(row,definition)) }
                                            }
                                        }
                                        Button("Withdraw " + row.app.title,role:.destructive) { withdraw = row }
                                    }
                                    NavigationLink("Offer a public link") {
                                        PublicOfferForm { definition in await load(.publish(definition)) }
                                    }
                                }
                            }
                            NavigationLink("Manage existing installations") { ToolboxView(workspace:workspace,store:store) }
                        }
                    }
                }
            }
        }.navigationTitle("Add app")
        .sheet(item:$release) { item in
            VStack(alignment:.leading,spacing:12) {
                Text(item.definition.name).font(.title2)
                Text(item.definition.ref + " · " + (item.definition.version ?? ""))
                Text(item.commit).textSelection(.enabled)
                Text(item.path)
                Text(item.digest).textSelection(.enabled)
                Text("Static document · No permissions")
                Button("Download and add this release") {
                    guard let sync = model.sync, let boundary = model.selectedWorkspaceBoundary?.id else { return }
                    Task {
                        do {
                            try await sync.installApprovedApp(item)
                            guard model.selectedWorkspaceBoundary?.id == boundary,model.isUnlocked,model.canRead else { return }
                            release = nil
                            var entry = library.entries.first { $0.id == item.app.id } ?? item.app
                            entry.definition = item.definition
                            if entry.state == .removed { entry.state = .active }
                            library.save(entry,readd:true)
                            dismiss()
                        } catch { release = nil; releaseError = true }
                    }
                }.disabled(!item.definition.permissions.isEmpty)
                Button("Cancel") { release = nil }
            }.padding()
        }
        .task(id:tab) {
            offers = nil
            guard tab == "Workspace" else { return }
            while !Task.isCancelled {
                await load(nil)
                do { try await Task.sleep(for:.seconds(30)) } catch { return }
            }
        }
        .alert("Withdraw this offer?",isPresented:Binding(get:{withdraw != nil},set:{if !$0 {withdraw = nil}}),presenting:withdraw) { row in
            Button("Withdraw",role:.destructive) { Task { await load(.withdraw(row)) } }
            Button("Cancel",role:.cancel) {}
        } message: { _ in Text("Existing personal libraries will be kept.") }
    }

    func load(_ change: WorkspaceAppOffers.Change?) async {
        guard let sync = model.sync, let connection = model.connection, model.canRead,
              model.selectedWorkspace?.id == workspace.id, model.isUnlocked else { offers = nil; return }
        do {
            let result = try await sync.appOffers(connection,workspace,change:change)
            guard !Task.isCancelled, model.connection == connection, model.selectedWorkspace?.id == workspace.id,
                  model.canRead,model.isUnlocked else { offers = nil; return }
            offers = result
            unavailable = false
        } catch { offers = nil; unavailable = true }
    }
    func add(_ app: PersonalApp) {
        guard !displayed.contains(where: { $0.id == app.id && $0.state != .removed }) else {
            library.error = "This app is already in your library. Check Active and Archived."
            dismiss()
            return
        }
        let prior = library.entries.first { $0.id == app.id }
        var entry = prior ?? app
        entry.definition = app.definition
        entry.state = .active
        if prior == nil { entry.order = (library.entries.map(\.order).max() ?? -1) + 1 }
        library.save(entry,readd:true)
        dismiss()
    }
}

private struct PersonalEditor: View {
    let app: PersonalApp
    let save: (PersonalApp) -> Void
    @Environment(AppModel.self) private var model
    @State private var choosing = false
    @State private var uploadFile: URL?
    @State private var publishing = false
    @State private var uploading = false
    @State private var uploadError = false
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var summary: String
    @State private var thumbnail: String
    @State private var destination: String
    @State private var error: String?

    private func upload() {
        guard let url = uploadFile, let sync = model.sync, let connection = model.connection else { return }
        uploading = true
        uploadError = false
        Task {
            defer { uploading = false }
            do {
                let image = try await Task.detached {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try AppThumbnailUpload(file:url)
                }.value
                guard model.isUnlocked, model.connection == connection else { return }
                thumbnail = try await image.upload(identity:sync.identity,signer:connection.signerNpub).absoluteString
            } catch { uploadError = true }
        }
    }

    init(app: PersonalApp, save: @escaping (PersonalApp) -> Void) {
        self.app = app
        self.save = save
        _name = State(initialValue:app.title)
        _summary = State(initialValue:app.summary)
        _thumbnail = State(initialValue:app.thumbnail ?? "")
        _destination = State(initialValue:app.destination)
    }

    var body: some View {
        Form {
            TextField("Name",text:$name)
            TextField("Description",text:$summary,axis:.vertical)
            if ["web","nsite"].contains(app.definition.kind) { TextField("Destination",text:$destination) }
            TextField("Thumbnail URL",text:$thumbnail)
            Button("Clear thumbnail") { thumbnail = "" }
            Button("Upload thumbnail…") { choosing = true }
                .fileImporter(isPresented:$choosing,allowedContentTypes:[.jpeg,.png,.heic]) { result in
                    if case .success(let url) = result { uploadFile = url; publishing = true }
                }
                .confirmationDialog("Publish this image publicly on Blossom? Anyone with the link can see it.",isPresented:$publishing,titleVisibility:.visible) {
                    Button("Publish public image") { upload() }
                }
            if uploadError { Text("Upload failed. Choose a JPEG, PNG or HEIC under 10 MB.") }
            if uploading { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.accessibilityIdentifier("library.cancel")
                Button("Save") {
                    do {
                        save(try app.edited(name: name, description: summary, destination: destination, thumbnail: thumbnail))
                        dismiss()
                    } catch let issue as PersonalApp.EditError {
                        self.error = issue.rawValue
                    } catch {
                        self.error = "This app’s saved details are invalid."
                    }
                }.accessibilityIdentifier("library.save")
            }
        }.padding().disabled(uploading)
        #if os(macOS)
        .frame(width:480,height:350)
        #endif
    }
}

private struct PublicOfferForm: View {
    var existing: WorkspaceAppOffers.Row? = nil
    let publish: (AppDefinitionV1) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var confirm = false
    var body: some View {
        Form {
            TextField("Public app name",text:$name)
            TextField("Public HTTPS link",text:$address).disabled(existing != nil)
            if let app = try? PersonalApp.make(kind:"web",ref:address,name:name) {
                Text(app.definition.ref)
                Button("Share with workspace") { confirm = true }
                    .confirmationDialog("Publish this name and address to workspace members?",isPresented:$confirm,titleVisibility:.visible) {
                        Button("Publish offer") { Task { await publish(app.definition); dismiss() } }
                    }
            }
        }.padding()
        .onAppear {
            if let existing { name = existing.app.title; address = existing.app.definition.ref }
        }
    }
}

private struct MarketplaceDocument: View {
    let app: PersonalApp
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    var body: some View {
        VStack {
            Text(app.title).font(.title)
            ScrollView { Text(verbatim:text).textSelection(.enabled) }
            Button("Done") { dismiss() }
        }.padding()
        .task(id:app.id) {
            do { text = try await AppMarketplace.read(app.definition) }
            catch { text = "This release needs a verified local installation." }
        }
    }
}
