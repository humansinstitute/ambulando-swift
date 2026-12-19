import Compression
import CryptoKit
import WebKit

/// Compatibility decoder for the original installation without a manifest.
enum MusterRelease {
    static let digest = "5526374af353b51d5eef4b8184600f74a402060a84a27d483119d6906ea8ad4c"
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Pin both the archive and its single executable member. Never extract paths or parse
    // attacker-controlled ZIP offsets. In this release index.html starts after 30 + 10 bytes.
    static func page(_ zip: Data) throws -> String {
        guard zip.count == 14893, hash(zip) == digest else { throw CocoaError(.fileReadCorruptFile) }
        var html = Data(count: 34831)
        let count = html.withUnsafeMutableBytes { dst in
            zip.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, 34831,
                    src.bindMemory(to: UInt8.self).baseAddress! + 40, 13499, nil, COMPRESSION_ZLIB)
            }
        }
        html.count = count
        guard count == 34830, hash(html) == "2978c6b2f396ad714e43c657d25a5ff2f8b7e2f48e4a45919ff1213374e82aa4",
              let source = String(data: html, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return source
            .replacingOccurrences(of: "script-src 'unsafe-inline'", with: "script-src 'sha256-F2q8Fb6Ix9cfo505gp9YiP5657hkYh7iNOi+EkCPmrU='")
            .replacingOccurrences(of: "style-src 'unsafe-inline'", with: "style-src 'sha256-cgCRMQQoc1wPZfKTpNd1iOP0Lda+c6l6ZbSXKNt2xSY='")
            .replacingOccurrences(of: "connect-src 'self' https://sb4.otherstuff.studio", with: "connect-src 'none'")
    }
}

@MainActor final class PrivateSiteViewer: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let web: WKWebView
    private var starting = true
    let origin: URL
    let manifest: SiteManifest
    let network = PrivateFetch()
    var valid: () -> Bool = { false }

    var visible: () -> Bool = { false }
    private weak var confirmation: NSWindow?

    func revoke() {
        network.revoke()
        if let confirmation { confirmation.sheetParent?.endSheet(confirmation, returnCode: .cancel) }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard frame.isMainFrame, frame.securityOrigin.protocol == "https", frame.securityOrigin.host == origin.host,
              webView === web, web.url == origin, valid(), visible(), let window = web.window,
              window.attachedSheet == nil, message.count <= 2000 else { return false }
        let alert = NSAlert()
        alert.messageText = manifest.alias
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        confirmation = alert.window
        defer { confirmation = nil }
        let response = await alert.beginSheetModal(for: window)
        return response == .alertFirstButtonReturn && valid() && visible() && web.url == origin
    }

    var committed: (() -> Void)?
    private let html: String

    convenience init(zip: Data, profile: UUID, configure: ((WKUserContentController) -> Void)? = nil) async throws {
        let package = try await Task.detached { try PrivatePackage(zip) }.value
        try await self.init(package: package, profile: profile, configure: configure)
    }

    init(package: PrivatePackage, profile: UUID, configure: ((WKUserContentController) -> Void)? = nil) async throws {
        manifest = package.manifest
        origin = URL(string: "https://"+manifest.label+".invalid/")!
        let policy = "default-src 'none'; connect-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; worker-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'"
        html = "<!doctype html><meta charset=utf-8><meta http-equiv=Content-Security-Policy content=\"" + policy + "\">" + package.html
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: profile)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        guard let filter = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "private-site-offline", encodedContentRuleList: rules) else { throw CocoaError(.fileReadUnknown) }
        config.userContentController.add(filter)
        if !manifest.origins.isEmpty {
            config.userContentController.addScriptMessageHandler(network, contentWorld: .page, name: "privateFetch")
            config.userContentController.addUserScript(WKUserScript(source: PrivateFetch.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configure?(config.userContentController)
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        network.viewer = self
        web.navigationDelegate = self
        web.uiDelegate = self
        if configure == nil { start() }
    }

    func start() { web.loadHTMLString(html, baseURL: origin) }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView.url == origin { committed?() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if starting, action.targetFrame?.isMainFrame == true, action.request.url == origin {
            starting = false
            decisionHandler(.allow)
        } else if action.sourceFrame.isMainFrame, action.shouldPerformDownload,
                  action.request.url?.absoluteString.hasPrefix("blob:" + origin.absoluteString) == true {
            decisionHandler(.download)
        } else { decisionHandler(.cancel) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        guard frame.isMainFrame, let window = webView.window else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .json]
        panel.beginSheetModal(for: window) { result in completionHandler(result == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    #if PRIVATE_SITE_CHECK
    var testDestination: URL?
    #endif

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard response.url?.absoluteString.hasPrefix("blob:" + origin.absoluteString) == true,
              response.mimeType == "application/json", (1...10_000_000).contains(response.expectedContentLength) else { return nil }
        #if PRIVATE_SITE_CHECK
        return testDestination
        #else
        guard let window = web.window else { return nil }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        guard await panel.beginSheetModal(for: window) == .OK, web.window === window else { return nil }
        return panel.url
        #endif
    }
}
