import AmbulandoCore
import SwiftUI
import WebKit
import UniformTypeIdentifiers

private final class BlossomDownload: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func fetch(_ hash: String) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: BlossomDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://nostr.download/")!.appendingPathComponent(hash)
        let (stream, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              response.expectedContentLength <= 8_388_608 else { throw NSiteFailure.unavailable }
        var data = Data()
        for try await byte in stream {
            guard data.count < 8_388_608 else { throw NSiteFailure.invalid }
            data.append(byte)
        }
        return data
    }
}

struct SiteRequest: Identifiable {
    let id = UUID()
    let scope: String
    let alias: String
    let candidates: [PublicNSite]
}

@MainActor @Observable final class MacPublicSites {
    var store = PublicSiteStore(root: URL.applicationSupportDirectory
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Ambulando")
        .appendingPathComponent("PublicSites"))
    var request: SiteRequest?
    var linksByScope: [String: [PrivateSiteLink]] = [:]
    var privateRequest: PrivateSite?
    var openingPrivateSite: UUID?
    var pins: [PublicNSite] = []
    var revision = 0
    var generation = 0
}

extension AppModel {
    var siteScope: String? {
        guard isUnlocked, canRead, !navigation.value.accessLost else { return nil }
        guard let boundary = selectedWorkspaceBoundary, currentSigner == boundary.signerNpub else { return nil }
        return boundary.id
    }

    func clearSites() {
        publicSites.request = nil
        publicSites.privateRequest = nil
        publicSites.openingPrivateSite = nil
        publicSites.generation += 1
        for tab in browser.tabs where tab.viewer != nil || tab.privateViewer != nil { browser.close(tab) }
    }

    func resolveSite(_ url: URL) {
        guard let scope = siteScope, let alias = NSiteAddress.alias(url) else {
            notice = NSiteAddress.recovery
            return
        }
        let generation = publicSites.generation
        Task {
            let matches = await publicSites.store.list(scope: scope).filter { $0.alias == alias }
            guard generation == publicSites.generation, siteScope == scope else { return }
            if privateAliasClaimed(alias, scope: scope) {
                guard matches.isEmpty, let site = installedPrivateSites.first(where: { $0.manifest?.label == alias }) else {
                    notice = "This private alias is unavailable or conflicts with a public site. Check Apps and File access."
                    return
                }
                requestPrivateSite(site)
                return
            }
            if matches.count == 1, let site = matches.first { openSite(site) }
            else { publicSites.request = SiteRequest(scope: scope, alias: alias, candidates: matches) }
        }
    }

    func openSite(_ site: PublicNSite) {
        guard siteScope == site.scope else { return }
        let generation = publicSites.generation
        Task {
            do {
                let assets = try await publicSites.store.assets(site)
                let config = WKWebViewConfiguration()
                let viewer = try await SiteViewer(site: site, assets: assets, configuration: config)
                guard await publicSites.store.active(site), generation == publicSites.generation, siteScope == site.scope else { return }
                if let prior = browser.tabs.first(where: { $0.viewer?.site.id == site.id }) {
                    if prior.viewer?.site.event.id == site.event.id {
                        browser.select(prior)
                        browser.presented = true
                        return
                    }
                    browser.close(prior)
                }
                let tab = browser.addTab(configuration: config)
                tab.viewer = viewer
                tab.webView.navigationDelegate = viewer
                tab.webView.uiDelegate = nil
                tab.webView.load(URLRequest(url: viewer.index))
                browser.presented = true
            } catch {
                if siteScope == site.scope { notice = "The saved site could not be verified. Retry from Manage apps." }
            }
        }
    }
}

struct SiteManager: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: SiteRequest
    @State private var input = ""
    @State private var candidate: PublicNSite?
    @State private var problem: String?
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.candidates.isEmpty ? "Add public site" : "Choose a publisher").font(.title2)
            Text("Workspace · " + (model.selectedWorkspace?.label ?? "Unavailable"))
            Text("Static pages only. No scripts, sign-in, private data or stock changes.")
            if !request.candidates.isEmpty {
                ForEach(request.candidates) { site in
                    Button {
                        dismiss()
                        model.openSite(site)
                    } label: { details(site) }
                }
            } else if let candidate {
                details(candidate)
                Text("Install or update this publisher’s copy. Other publishers keep separate cards. Public files will be requested by hash from nostr.download.")
                Button("Install or update") { install(candidate) }.disabled(job != nil)
                Button("Back") { self.candidate = nil }.disabled(job != nil)
            } else {
                if !request.alias.isEmpty { Text("No verified installation for \(request.alias).ambulando.") }
                Text("Paste a signed public NIP-5A manifest (JSON). Verify the full publisher key with the publisher before installing.")
                TextEditor(text: $input).frame(height: 130).font(.system(.body, design: .monospaced))
                Button("Verify publisher") { verify() }.disabled(job != nil || input.isEmpty)
            }
            if job != nil { ProgressView() }
            if let problem { Text(problem).foregroundStyle(.red) }
            Button("Cancel") { job?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(24).frame(width: 530)
        .onDisappear { job?.cancel() }
        .onChange(of: model.siteScope) { _, scope in if scope != request.scope { job?.cancel(); dismiss() } }
    }

    private func details(_ site: PublicNSite) -> some View {
        VStack(alignment: .leading) {
            Text("\(site.alias).ambulando · \(site.site ?? "Root site") · \(site.files.count) files")
            Text(site.event.pubkey).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
    }

    private func verify() {
        let text = input, scope = request.scope
        problem = nil
        job = Task {
            defer { job = nil }
            let result = await Task.detached {
                guard text.utf8.count <= 524288,
                      let event = try? JSONDecoder().decode(NostrEvent.self, from: Data(text.utf8)) else { return nil as PublicNSite? }
                return try? PublicNSite(event: event, scope: scope)
            }.value
            guard !Task.isCancelled, model.siteScope == scope else { return }
            guard let result, request.alias.isEmpty || result.alias == request.alias else {
                problem = "The signature, site name or static file list could not be verified."
                return
            }
            candidate = result
        }
    }

    private func install(_ site: PublicNSite) {
        guard model.siteScope == site.scope else { return }
        guard !model.privateAliasClaimed(site.alias, scope: site.scope) else {
            problem = "A private app already uses this alias."
            return
        }
        problem = nil
        job = Task {
            defer { job = nil }
            do {
                try await model.publicSites.store.install(site, startup: { assets in
                    try await SiteViewer.preflight(site, assets: assets)
                }, fetch: BlossomDownload.fetch)
                guard !Task.isCancelled, model.siteScope == site.scope else { return }
                model.publicSites.revision += 1
                dismiss()
                model.openSite(site)
            } catch {
                problem = "Installation failed. Check the release date and file availability, then retry."
            }
        }
    }
}

/// WebKit has no connection to the ordinary browser's NIP-07 user content controller.
@MainActor final class SiteViewer: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    let site: PublicNSite
    let assets: [String: Data]
    let index: URL

    init(site: PublicNSite, assets: [String: Data], configuration: WKWebViewConfiguration) async throws {
        self.site = site
        self.assets = assets
        index = URL(string: "ambsite://\(site.id)/index.html")!
        super.init()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let rules = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ambsite://HOST/"},"action":{"type":"ignore-previous-rules"}}]"#
            .replacingOccurrences(of: "HOST", with: site.id)
        let filter = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "site-" + site.id, encodedContentRuleList: rules)
        guard let filter else { throw NSiteFailure.invalid }
        configuration.userContentController.add(filter)
        configuration.setURLSchemeHandler(self, forURLScheme: "ambsite")
    }

    private var finished = false

    static func preflight(_ site: PublicNSite, assets: [String: Data]) async throws {
        let config = WKWebViewConfiguration()
        let viewer = try await SiteViewer(site: site, assets: assets, configuration: config)
        let page = WKWebView(frame: .zero, configuration: config)
        page.navigationDelegate = viewer
        defer { page.stopLoading() }
        page.load(URLRequest(url: viewer.index))
        for _ in 0..<100 {
            if viewer.finished && page.url == viewer.index { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NSiteFailure.unavailable
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true, let url = action.request.url,
              url.scheme == "ambsite", url.host == site.id, assets[url.path] != nil,
              url.pathExtension == "html", !action.shouldPerformDownload else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == "ambsite", url.host == site.id,
              let data = assets[url.path], let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType,
              ["text/html","text/css","image/png","image/jpeg","image/webp","image/gif"].contains(mime),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                "Content-Type": mime, "X-Content-Type-Options": "nosniff",
                "Content-Security-Policy": "default-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; sandbox"
              ]) else { task.didFailWithError(NSiteFailure.invalid); return }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

#if DEBUG
extension MacThreadRegression {
    static func publicSiteCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let fixture = model.fixture, let scope = model.siteScope,
              let raw = ProcessInfo.processInfo.environment["AMBULANDO_PUBLIC_MANIFEST"] else {
            throw Failure(description: "Isolated test app and signed public sample required")
        }
        let root = fixture.directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        model.publicSites.store = PublicSiteStore(root: root)
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(raw.utf8))
        let site = try PublicNSite(event: event, scope: scope)
        try require(model.browser.reservedFilterReady, "ordinary browser reserved domain filter")
        try await model.publicSites.store.install(site, startup: { assets in
            try await SiteViewer.preflight(site, assets: assets)
        }, fetch: BlossomDownload.fetch)
        model.publicSites.revision += 1
        model.sidebarOpen = true
        await settle()
        try press(window, "sidebar.apps")
        await settle()
        try press(window, "apps.site.\(site.id)")
        for _ in 0..<60 {
            if let tab = model.browser.selected, tab.viewer != nil, !tab.loading, tab.webView.title?.isEmpty == false { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let tab = model.browser.selected, tab.viewer?.site.id == site.id,
              tab.webView.title?.isEmpty == false, !tab.webView.configuration.websiteDataStore.isPersistent,
              !tab.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript else {
            throw Failure(description: "Expected verified static page in ephemeral tab")
        }
        _ = model.handleAppLink(URL(string: "https://\(site.alias).ambulando")!)
        await settle()
        try require(model.browser.selected === tab && model.browser.tabs.count == 1, "alias focuses original tab")
        await model.lock()
        try require(model.browser.tabs.isEmpty && model.publicSites.request == nil, "lock clears public tabs")
        print("PASS NSite public download, Apps card, ephemeral static page, chat tab reuse and lock")
    }
}
#endif
