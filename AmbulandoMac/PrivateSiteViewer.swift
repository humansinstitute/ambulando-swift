import Compression
import CryptoKit
import WebKit

/// Only reviewed releases can run script. Neither a chat label nor package metadata grants execution.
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
    private static let origin = URL(string: "https://muster.invalid/")!

    var committed: (() -> Void)?
    private let html: String

    init(zip: Data, profile: UUID, configure: ((WKUserContentController) -> Void)? = nil) async throws {
        html = try MusterRelease.page(zip)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: profile)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        guard let filter = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "private-site-offline", encodedContentRuleList: rules) else { throw CocoaError(.fileReadUnknown) }
        config.userContentController.add(filter)
        configure?(config.userContentController)
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        if configure == nil { start() }
    }

    func start() { web.loadHTMLString(html, baseURL: Self.origin) }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView.url == Self.origin { committed?() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if starting, action.targetFrame?.isMainFrame == true, action.request.url == Self.origin {
            starting = false
            decisionHandler(.allow)
        } else if action.sourceFrame.isMainFrame, action.shouldPerformDownload,
                  action.request.url?.absoluteString.hasPrefix("blob:https://muster.invalid/") == true {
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
        guard response.url?.absoluteString.hasPrefix("blob:https://muster.invalid/") == true,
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
