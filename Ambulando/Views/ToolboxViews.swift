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
    @State private var wapps = LiveQuery<[PersonalWappRecord]>(initial: [])
    @State private var complete = LiveQuery<Bool>(initial: true)
    @State private var napplets = LiveQuery<[InstalledNapplet]>(initial: [])

    var body: some View {
        let key = WorkspaceSync.toolboxKey(workspace.id)
        let nappletKey = WorkspaceSync.nappletsKey(model.connection?.id ?? "", workspace.id)
        List {
            Section("Workspace apps") { RuntimeAppsSection(workspace: workspace, store: store, active: model.mode == .toolbox && model.toolboxPath.isEmpty, management: true) }
            Section("File apps") { GenericAppsSection(workspace: workspace, store: store, active: model.mode == .toolbox && model.toolboxPath.isEmpty, management: true) }
            Section("Built-in apps") {
                NavigationLink(value: WorkRoute.webContent(workspaceId: workspace.id, source: .workspaceReport)) { Label("Workspace Report", systemImage: "chart.bar.doc.horizontal") }
                    .accessibilityIdentifier("apps.workspace-report")
                NavigationLink(value: WorkRoute.webContent(workspaceId: workspace.id, source: .dailyMetrics)) { Label("Daily Metrics", systemImage: "chart.bar.xaxis") }
                    .accessibilityIdentifier("apps.daily-tracker")
                Toggle("Show Daily Metrics in Apps", isOn: Binding(get: { model.dailyMetricsVisible(workspace) }, set: { model.setDailyMetricsVisible($0, in: workspace) }))
                Toggle("Place Daily Metrics last", isOn: Binding(get: { model.dailyMetricsLast(workspace) }, set: { model.setDailyMetricsLast($0, in: workspace) }))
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
            Section {
                if let error = model.syncError(forKey: key) {
                    Label(error, systemImage: "exclamationmark.icloud").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                } else if wapps.loaded && wapps.value.isEmpty {
                    Text(model.canRead ? "WApps you add in the web app appear here." : "Unlock to load your Toolbox.").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
                ForEach(wapps.value) { wapp in
                    if let url = wapp.safeLaunchURL {
                        Button { model.browser.launch(url) } label: { row(wapp, origin: WebContentPolicy.origin(of: url)) }
                            .accessibilityIdentifier("wapp.\(wapp.title)")
                    } else {
                        row(wapp, origin: nil).opacity(0.6)
                            .accessibilityIdentifier("wapp.\(wapp.title)")
                    }
                }
            } footer: {
                if !complete.value {
                    Text("Tower lists at most \(TowerAPI.personalWappLimit) WApps, so this list may be incomplete.").font(.amb(.caption)).foregroundStyle(Amb.warning)
                }
                Text("WApps are web apps their publishers own. They open as tabs in the Ambulando browser, where a WApp must ask before it can see your Nostr key and you approve each signature. Adding, editing and placing WApps is done in the web app.")
                    .font(.amb(.caption)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        .navigationTitle("Toolbox")
        .refreshable { model.openToolbox(workspace, force: true) }
        .task {
            let w = workspace.id, store = store, connection = model.connection?.id ?? ""
            wapps.start(store: store, matches: { $0.workspaceId == w && $0.table == .toolbox }) { try await store.reader.personalWapps(connectionId: connection, workspaceId: w) }
            complete.start(store: store, matches: { $0.workspaceId == w && $0.table == .toolbox }) {
                try await store.reader.listSyncComplete(workspaceId: w, key: WorkspaceSync.toolboxKey(w)) ?? true
            }
            napplets.start(store: store, matches: { $0.table == .appState }) { try await store.reader.installedNapplets(connectionId: connection, workspaceId: w) }
            model.openToolbox(workspace)
        }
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
            if case .workspaceReport = source {
                WorkspaceReportAppView(workspace: workspace)
            } else if case .dailyMetrics = source {
                DailyMetricsAppView(workspace: workspace)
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
        case .installedNapplet, .dailyMetrics, .workspaceReport: return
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
            if let url = external { Button("Open \(url.host ?? "link") in a browser tab") { model.browser.launch(url); external = nil } }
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
