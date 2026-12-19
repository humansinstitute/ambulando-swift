import AmbulandoCore
import SwiftUI
import WebKit

/// Installed bundle host. It is never used for arbitrary canvas HTML or publisher-owned URLs.
@MainActor @Observable
final class InstalledNappletHost {
    private(set) var page: NappletPage?
    private(set) var failure: String?
    private(set) var authorizing = false
    private(set) var writing = false
    private(set) var dirty = false
    private var authority: Data?
    private var snapshot: NappletSnapshot?
    private var generation = 0
    private var closed = false
    private var request: Task<Void, Never>?
    private var writeRequest: Task<Void, Never>?
    private var refreshPending = false
    private var pendingError: String?
    let key: String
    let read: () async throws -> NappletSnapshot
    let write: (String, String, Data) async throws -> Void
    var requestClose: () -> Void = {}
    var requestRefresh: () -> Void = {}

    init(key: String, read: @escaping () async throws -> NappletSnapshot, write: @escaping (String, String, Data) async throws -> Void) {
        self.key = key; self.read = read; self.write = write
    }
    func restore(_ result: NappletSnapshot) {
        guard !closed, let bundle = result.installations.first(where: { $0.key == key }), let html = result.html[key] else { return }
        authority = result.authority; snapshot = result
        let p = NappletPage(html: html, capabilities: bundle.capabilities) { [weak self] in self?.receive($0) }
        page = p; p.didFail = { [weak self] in self?.destroy($0) }; p.install()
    }
    func destroy(_ error: String? = nil) {
        generation += 1; request?.cancel(); request = nil; writeRequest?.cancel(); writeRequest = nil; refreshPending = false; pendingError = nil
        page?.destroy(); page = nil; authority = nil; snapshot = nil
        authorizing = false; writing = false; dirty = false; failure = error
    }
    func close() { closed = true; destroy() }
    func refresh(background: Bool = false, saveError: String? = nil) {
        guard !closed, background || !writing else { return }
        if authorizing { refreshPending = true; pendingError = saveError ?? pendingError; return }
        authorizing = true; failure = nil; generation += 1
        let current = generation, prior = authority, oldPage = page
        if !background { page?.destroy(); page = nil; dirty = false }
        if !background || snapshot == nil { send(status: "loading", retainDraft: background && dirty) }
        request = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await read()
                guard !Task.isCancelled, !closed, current == generation else { return }
                guard let bundle = result.installations.first(where: { $0.key == key }), let html = result.html[key] else { throw TowerError.malformed("installed napplet unavailable") }
                // A changed permission/reference/installation boundary destroys even uncooperative script state.
                if prior != result.authority {
                    oldPage?.destroy(); page = nil; dirty = false
                    writeRequest?.cancel(); writeRequest = nil; writing = false
                }
                authority = result.authority; snapshot = result; authorizing = false
                if refreshPending {
                    refreshPending = false; let nextError = pendingError; pendingError = nil
                    refresh(background: true, saveError: nextError); return
                }
                if page == nil {
                    let newPage = NappletPage(html: html, capabilities: bundle.capabilities) { [weak self] intent in self?.receive(intent) }
                    page = newPage
                    newPage.didFail = { [weak self] reason in self?.destroy("The napplet could not open. " + reason) }
                    newPage.install()
                }
                if page?.ready == true && !writing {
                    send(status: saveError == nil ? "ready" : "error", retainDraft: saveError != nil && prior == result.authority, error: saveError)
                    page?.visible = true
                }
            } catch {
                guard !Task.isCancelled, !closed, current == generation else { return }
                authorizing = false
                if CachedContentFailure.invalidates(error) || page == nil { destroy(error.localizedDescription) }
                else { send(status: "error", retainDraft: true, error: "Refresh could not complete. Showing saved content."); page?.visible = true }
            }
        }
    }
    private func send(status: String, retainDraft: Bool = false, error: String? = nil) {
        guard let page else { return }
        var state: [String: Any] = ["version": 1, "session": page.session, "type": "state", "status": status,
                                    "view": "bundle:" + key, "retainDraft": retainDraft]
        if let error { state["error"] = error }
        if page.capabilities.contains("org_data.read"), let snapshot,
           status == "ready" || status == "error" && retainDraft {
            state["projection"] = try? JSONSerialization.jsonObject(with: snapshot.projection)
        }
        page.send(state)
    }
    private func receive(_ intent: NappletIntent) {
        guard !closed, let page else { return }
        switch intent {
        case .ready:
            guard !page.ready else { return }
            page.ready = true
            guard !writing, snapshot != nil else { return }
            page.visible = true; send(status: "ready")
        case .dirty(let value): dirty = value
        case .refresh: if !writing { requestRefresh() }
        case .close: if !writing { requestClose() }
        case .write(let path, let method, let body):
            if authorizing { send(status: "error", retainDraft: true, error: "Access is still being checked. Your changes are kept."); return }
            guard page.ready, !authorizing, !writing, snapshot != nil else { return }
            writing = true
            let writeSession = page.session
            writeRequest = Task { [weak self] in
                guard let self else { return }
                do {
                    try await write(path, method, body)
                    guard !Task.isCancelled, !closed, self.page?.session == writeSession else { return }
                    writing = false; dirty = false; refresh(background: true)
                } catch {
                    guard !Task.isCancelled, !closed, self.page?.session == writeSession else { return }
                    writing = false
                    if case TowerError.http(let status, _, _) = error, status == 403 || status == 404 {
                        destroy("Organisation data access denied.")
                    } else {
                        // Retain the exact original expected_revision and operation_id only after an unchanged authority read.
                        refresh(background: true, saveError: error.localizedDescription)
                    }
                }
            }
        }
    }
}

struct InstalledNappletView: View {
    #if os(macOS)
    @Environment(\.macArtefactSession) private var macSession
    #endif
    @State private var deferredClose: (() -> Void)?
    @State private var navigationOwner = UUID()
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let key: String
    let title: String
    let workspace: WorkspaceRecord
    @State private var host: InstalledNappletHost?
    @State private var confirmation: String?
    @State private var discovery = LiveQuery<String?>(initial: nil)

    var body: some View {
        VStack(spacing: 0) {
            NappletTopRow(label: "Workspace napplet · private", systemImage: "app.badge", busy: host?.writing == true || host?.authorizing == true, menuId: "installed.menu", closeId: "installed.close", closeDisabled: host?.writing == true, close: { confirm("close") }) {
                Button("Reload") { confirm("refresh") }.disabled(host?.writing == true).accessibilityIdentifier("installed.reload")
            }.background(Amb.card)
            if let host, let page = host.page {
                InstalledNappletWebView(page: page).id(page.session)
                    .opacity(page.visible && scenePhase == .active ? 1 : 0)
                    .allowsHitTesting(page.visible && scenePhase == .active && model.isUnlocked && !host.writing)
                    .overlay { if !page.visible { ProgressView("Authorizing napplet…") } }
            } else if let error = host?.failure {
                EmptyNote(title: "Napplet unavailable", systemImage: "lock", detail: error)
                Button("Retry") { host?.refresh() }.padding()
            } else { ProgressView("Opening napplet…").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .navigationTitle(title).inlineTitle()
        .navigationBarBackButtonHidden(host?.dirty == true || host?.writing == true)
        .confirmationDialog("Discard unsaved changes?", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { let action = confirmation; confirmation = nil; perform(action ?? "close") }
            Button("Keep editing", role: .cancel) { confirmation = nil; deferredClose = nil }
        }
        .task(id: hostContext) { await runHost() }
        .onChange(of: discovery.value) { _, _ in host?.refresh(background: true) }
        .onChange(of: model.isUnlocked) { _, canRead in if !canRead { host?.close() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { host?.refresh(background: true) }
            else { host?.page?.visible = false }
        }
        .onAppear {
            #if os(macOS)
            if macSession?.detached == true { return }
            #endif
            model.fileNappletNavigationOwner = navigationOwner
            model.fileNappletNavigation = { action in
                guard host?.writing != true else { return true }
                guard host?.dirty == true else { return false }
                deferredClose = action
                confirmation = "navigation"
                return true
            }
            model.fileNappletContextLost = { deferredClose = nil; confirmation = nil; host?.close() }
        }
        .onDisappear {
            if model.fileNappletNavigationOwner == navigationOwner { model.clearFileNappletForContextLoss() }
            host?.close()
        }
        #if os(macOS)
        .onChange(of: host?.dirty, initial: true) { _, _ in updateWindowGuard() }
        .onChange(of: host?.writing) { _, _ in updateWindowGuard() }
        .onChange(of: host?.page?.session) { _, _ in updateWindowGuard() }
        #endif
    }
    #if os(macOS)
    private func updateWindowGuard() {
        macSession?.canDetach = host?.dirty != true && host?.writing != true
        macSession?.checkpoint = { host?.writing != true }
        macSession?.requestClose = { action in
            if host?.writing == true { return true }
            if host?.dirty == true { deferredClose = action; confirmation = "window"; return true }
            return false
        }
    }
    #endif
    private var hostContext: [String] {
        let connection = model.connection
        let selected = model.selectedWorkspace
        return [connection?.id ?? "", connection?.origin ?? "", connection?.signerNpub ?? "", connection?.towerNpub ?? "",
                selected?.id ?? "", selected?.appNpub ?? "", String(describing: model.identity), String(model.canRead), String(model.wikiContextEpoch)]
    }
    private func runHost() async {
            host?.close()
            guard model.isUnlocked, model.selectedWorkspace?.id == workspace.id,
                  let sync = model.sync, let connection = model.connection else { return }
            let discoveryKey = WorkspaceSync.nappletsKey(connection.id, workspace.id)
            if let store = model.store {
                discovery.start(store: store, matches: { $0.table == .appState }) { try await store.reader.state(discoveryKey) }
            }
            let epoch = model.wikiContextEpoch
            let current: () -> Bool = { model.isUnlocked && model.wikiContextEpoch == epoch && model.selectedWorkspace?.id == workspace.id }
            let h = InstalledNappletHost(key: key, read: {
                guard current() else { throw CancellationError() }
                let result = try await sync.readNapplets(connection, workspace)
                guard current() else { throw CancellationError() }; return result
            }, write: { path, method, body in
                guard current(), model.isUnlocked else { throw IdentityError.locked }
                try await sync.writeNapplet(connection, workspace, path: path, method: method, body: body)
                guard current() else { throw CancellationError() }
            })
            h.requestClose = { confirm("close") }; h.requestRefresh = { confirm("refresh") }
            host = h
            if let cached = await sync.cachedNapplets(connection, workspace), current() { h.restore(cached) }
            h.refresh(background: h.page != nil)
            // A visible authorized document must recheck even without an event connection. Cancellation on disappearance
            // or context changes invalidates in-flight reads and destroys its browsing context.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                guard current() else { break }
                if scenePhase == .active { h.refresh(background: true) }
            }
            h.close()
    }
    private func confirm(_ action: String) {
        guard host?.writing != true else { return }
        if host?.dirty == true { confirmation = action } else { perform(action) }
    }
    private func perform(_ action: String) {
        if action == "refresh" { host?.refresh() } else {
            guard host?.writing != true else { return }
            if action == "navigation" {
                let next = deferredClose
                deferredClose = nil
                if model.fileNappletNavigationOwner == navigationOwner { model.clearFileNappletForContextLoss() }
                next?()
                return
            }
            host?.close()
            #if os(macOS)
            if action == "window" { let next = deferredClose; deferredClose = nil; next?() }
            else if let macSession, macSession.detached { macSession.window?.performClose(nil) }
            else { dismiss() }
            #else
            dismiss()
            #endif
        }
    }
}

/// Host-owned parent document forwards only its own opaque sandbox's messages. The bundle never sees a credential,
/// native signer, Tower URL or arbitrary request API. Native validates the main-frame sender and exact message again.
@MainActor @Observable
final class NappletPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let session: String
    let capabilities: [String]
    private let html: String
    private let receive: (NappletIntent) -> Void
    private var reportReceive: ((WorkspaceReportRequest) -> Void)?
    private var reportIDs = Set<String>()
    private var fileReceive: ((FileNappletRequest) -> Void)?
    private var runtimeManifest: NappletRuntimeManifest?
    private var runtimeReceive: ((NappletRuntimeRequest) -> Bool)?
    #if os(macOS)
    weak var network: MacNappletNetwork?
    #endif
    private var runtimeIDs = Set<String>()
    private var genericBinding: GenericNappletBinding?
    private var genericReceive: ((GenericNappletRequest) -> Bool)?
    private var genericIDs = Set<String>()
    private var initialMain = false
    private var initialFrame = false
    private var initialEmptyFrame = false
    private(set) var webView: WKWebView?
    var ready = false
    var visible = false
    var didFail: (String) -> Void = { _ in }
    private var timeout: Task<Void, Never>?
    /// Host-observed activation inside this document. A frame cannot synthesize it.
    private var lastGesture: Date?
    private var gestureMonitor: Any?
    #if DEBUG
    /// Post-build checks inspect the bundle document in place; never used by production code paths.
    private(set) var bundleFrame: WKFrameInfo?
    #endif

    init(html: String, capabilities: [String], receive: @escaping (NappletIntent) -> Void) {
        self.session = UUID().uuidString + UUID().uuidString
        self.html = html; self.capabilities = capabilities; self.receive = receive
    }
    init(html: String, fileReceive: @escaping (FileNappletRequest) -> Void) {
        self.session = UUID().uuidString + UUID().uuidString
        self.html = html; self.capabilities = []; self.receive = { _ in }; self.fileReceive = fileReceive
    }
    init(html: String, reportReceive: @escaping (WorkspaceReportRequest) -> Void) {
        self.session = UUID().uuidString + UUID().uuidString
        self.html = html; self.capabilities = []; self.receive = { _ in }; self.reportReceive = reportReceive
    }
    init(html: String, binding: GenericNappletBinding, genericReceive: @escaping (GenericNappletRequest) -> Bool) {
        self.session = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.html = html; self.capabilities = []; self.receive = { _ in }
        self.genericBinding = binding; self.genericReceive = genericReceive
    }
    init(html: String, manifest: NappletRuntimeManifest, runtimeReceive: @escaping (NappletRuntimeRequest) -> Bool) {
        self.session = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.html = html; self.capabilities = []; self.receive = { _ in }
        self.runtimeManifest = manifest; self.runtimeReceive = runtimeReceive
    }
    static func json(_ value: Any) -> String {
        let bytes = try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")
    }
    func install() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(WeakMessageHandler(self), name: "napplet")
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view; view.navigationDelegate = self; view.uiDelegate = self; view.allowsLinkPreview = false
        observeGestures(view)
        // Resource blocking complements CSP and the navigation delegate; all bundle resources are inline/data.
        let rules = """
        [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]
        """
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "installed-napplet-no-network-v1", encodedContentRuleList: rules) { [weak self, weak view] list, error in
            Task { @MainActor in
                guard let self, let view, self.webView === view else { return }
                guard error == nil, let list else { self.didFail(error?.localizedDescription ?? "Resource policy unavailable."); return }
                configuration.userContentController.add(list)
                let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"
                // Local opaque WK documents do not expose the secure-context-only randomUUID API. Published
                // bundles use it for durable mutation IDs. Supply RFC 4122 v4 from WebCrypto's CSPRNG, never Math.random.
                var bootstrap = """
                Object.defineProperty(window,'nappletSession',{value:\(Self.json(self.session)),writable:false});
                if(typeof crypto.randomUUID!=='function')Object.defineProperty(crypto,'randomUUID',{value:()=>{
                  const b=crypto.getRandomValues(new Uint8Array(16));b[6]=(b[6]&15)|64;b[8]=(b[8]&63)|128;
                  const h=Array.from(b,x=>x.toString(16).padStart(2,'0')).join('');
                  return h.slice(0,8)+'-'+h.slice(8,12)+'-'+h.slice(12,16)+'-'+h.slice(16,20)+'-'+h.slice(20);
                }});
                """
                #if os(macOS)
                if self.network != nil { bootstrap += MacNappletNetwork.script }
                #endif
                let lifecycle = (self.fileReceive == nil && self.reportReceive == nil && self.genericReceive == nil && self.runtimeReceive == nil) ? "" : "addEventListener('pagehide',()=>parent.postMessage({type:'wingman-napplet-lifecycle',session:window.nappletSession},'*'),{once:true});"
                let code = "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"\(csp)\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><script>\(bootstrap)\(lifecycle)</script>" + self.html
                let forward = self.genericReceive == nil && self.runtimeReceive == nil ? "window.webkit.messageHandlers.napplet.postMessage(e.data)" : """
                (()=>{const d=e.data;
                  if(d?.operation==='save'||d?.operation==='create'||d?.operation==='update'){
                    let nodes=0;const scalar=s=>!/[\\uD800-\\uDBFF](?![\\uDC00-\\uDFFF])|(?<![\\uD800-\\uDBFF])[\\uDC00-\\uDFFF]/u.test(s);
                    const check=(v,depth)=>{if(++nodes>50000||depth>32)throw 0;
                      if(v===null||typeof v==='boolean')return;
                      if(typeof v==='number'){if(!Number.isFinite(v)||Object.is(v,-0)||Math.abs(v)>9007199254740991)throw 0;return;}
                      if(typeof v==='string'){if(!scalar(v)||new TextEncoder().encode(v).length>65536)throw 0;return;}
                      if(!v||typeof v!=='object'||(!Array.isArray(v)&&Object.getPrototypeOf(v)!==Object.prototype&&Object.getPrototypeOf(v)!==null))throw 0;
                      if(Array.isArray(v)){if(v.length>50000||Object.keys(v).length!==v.length)throw 0;for(let i=0;i<v.length;i++)if(!Object.hasOwn(v,i))throw 0;}
                      for(const k of Object.keys(v)){if(['__proto__','prototype','constructor'].includes(k)||!scalar(k)||new TextEncoder().encode(k).length>65536)throw 0;check(v[k],depth+1);}
                    };
                    try{if(!d.value||typeof d.value!=='object'||Array.isArray(d.value))return;check(d.value,1);}catch{return;}
                  }
                  const raw=JSON.stringify(d);if(typeof raw==='string'&&new TextEncoder().encode(raw).length<=1049600)window.webkit.messageHandlers.napplet.postMessage(raw);
                })()
                """
                let parent = """
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><style>html,body{margin:0;height:100%;overflow:hidden}iframe{border:0;width:100%;height:100%}</style><iframe id="napplet" sandbox="allow-scripts" title="Workspace napplet"></iframe><script>
                const frame=document.getElementById('napplet');
                window.addEventListener('message', e=>{if(e.source===frame.contentWindow&&e.origin==='null'&&e.data?.session===\(Self.json(self.session))) \(forward)});
                frame.srcdoc=\(Self.json(code));
                </script>
                """
                view.loadHTMLString(parent, baseURL: nil)
            }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, !ready else { return }; didFail("The document did not complete its ready handshake. Retry to reauthorize.")
        }
    }
    func send(_ state: [String: Any]) {
        guard let webView else { return }
        webView.evaluateJavaScript("document.getElementById('napplet')?.contentWindow.postMessage(\(Self.json(state)),'*')", completionHandler: nil)
    }
    /// Validated JSON bytes stay textual through the bridge to preserve scalar-distinct object keys.
    func sendGeneric(_ header:[String:Any], value:Data) {
        guard let webView else { return }
        let head = Self.json(header)
        let result = String(head.dropLast()) + ",\"value\":" + String(decoding:value,as:UTF8.self) + "}"
        webView.evaluateJavaScript("document.getElementById('napplet')?.contentWindow.postMessage(" + result + ",'*')",completionHandler:nil)
    }
    func sendRuntime(_ header: [String:Any], result: Data) {
        guard let webView else { return }
        let head = Self.json(header)
        let body = String(head.dropLast()) + ",\"result\":" + String(decoding:result,as:UTF8.self) + "}"
        webView.evaluateJavaScript("document.getElementById('napplet')?.contentWindow.postMessage(" + body + ",'*')",completionHandler:nil)
    }
    /// One host-observed tap, click or key press within five seconds authorizes one host-owned presentation.
    func consumeGesture(now: Date = Date()) -> Bool {
        guard let at = lastGesture, now.timeIntervalSince(at) >= 0, now.timeIntervalSince(at) <= 5 else { return false }
        lastGesture = nil; return true
    }
    private func observeGestures(_ view: WKWebView) {
        #if os(macOS)
        gestureMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self, weak view] event in
            if let self, let view, event.window === view.window, view.window != nil {
                if event.type == .keyDown { if view.window?.firstResponder.map({ ($0 as? NSView)?.isDescendant(of: view) == true }) == true { self.lastGesture = Date() } }
                else if view.bounds.contains(view.convert(event.locationInWindow, from: nil)) { self.lastGesture = Date() }
            }
            return event
        }
        #else
        let tap = UITapGestureRecognizer(target: self, action: #selector(recordGesture))
        tap.cancelsTouchesInView = false; tap.delaysTouchesBegan = false; tap.delaysTouchesEnded = false; tap.delegate = self
        view.addGestureRecognizer(tap)
        #endif
    }
    @objc private func recordGesture() { lastGesture = Date() }
    func destroy() {
        #if os(macOS)
        if let gestureMonitor { NSEvent.removeMonitor(gestureMonitor) }
        #endif
        gestureMonitor = nil; lastGesture = nil
        timeout?.cancel(); timeout = nil; visible = false; ready = false
        if let view = webView {
            view.stopLoading(); view.configuration.userContentController.removeScriptMessageHandler(forName: "napplet")
            view.navigationDelegate = nil; view.uiDelegate = nil; view.removeFromSuperview(); view.loadHTMLString("", baseURL: nil)
        }
        webView = nil
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let runtimeReceive, let runtimeManifest {
            guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.absoluteString == "about:blank",
                  let raw = message.body as? String, raw.utf8.count <= GenericJSON.maxBytes + 1024 else { return }
            let data = Data(raw.utf8)
            if let body = try? JSONSerialization.jsonObject(with:data) as? [String:Any], Set(body.keys) == ["type","session"], body["type"] as? String == "wingman-napplet-lifecycle", body["session"] as? String == session {
                didFail("The napplet document closed."); return
            }
            #if os(macOS)
            if let network, data.count <= 32768,
               let body = try? JSONSerialization.jsonObject(with: data) as? [String:String],
               body["type"] == "napplet-network" {
                network.receive(body)
                return
            }
            #endif
            guard let request = try? NappletRuntimeRequest.parse(data,session:session,manifest:runtimeManifest),
                  runtimeIDs.count < 10000, !runtimeIDs.contains(request.id) else { return }
            if runtimeReceive(request) { runtimeIDs.insert(request.id); ready = true }
            return
        }
        if let genericReceive, let genericBinding {
            guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.absoluteString == "about:blank",
                  let raw = message.body as? String, raw.utf8.count <= GenericJSON.maxBytes + 1024 else { return }
            let data = Data(raw.utf8)
            if let body = try? JSONSerialization.jsonObject(with:data) as? [String:Any], Set(body.keys) == ["type", "session"], body["type"] as? String == "wingman-napplet-lifecycle", body["session"] as? String == session {
                didFail("The napplet document closed."); return
            }
            guard let request = try? GenericNappletRequest.parse(data, session: session, binding: genericBinding),
                  genericIDs.count < 10000, !genericIDs.contains(request.id) else { return }
            // Busy requests do not consume IDs. Host performs no awaits before accepting.
            if genericReceive(request) { genericIDs.insert(request.id); ready = true }
            return
        }
        if let reportReceive {
            guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.absoluteString == "about:blank",
                  JSONSerialization.isValidJSONObject(message.body), let data = try? JSONSerialization.data(withJSONObject: message.body) else { return }
            if let body = message.body as? [String: Any], Set(body.keys) == ["type", "session"], body["type"] as? String == "wingman-napplet-lifecycle", body["session"] as? String == session {
                didFail("The report document closed."); return
            }
            guard let request = try? WorkspaceReportRequest.parse(data, session: session), reportIDs.count < 10000,
                  reportIDs.insert(request.id).inserted else { return }
            ready = true; reportReceive(request); return
        }
        if let fileReceive {
            guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.absoluteString == "about:blank",
                  JSONSerialization.isValidJSONObject(message.body),
                  let data = try? JSONSerialization.data(withJSONObject: message.body) else { return }
            if let body = message.body as? [String: Any], Set(body.keys) == ["type", "session"], body["type"] as? String == "wingman-napplet-lifecycle", body["session"] as? String == session {
                didFail("The napplet document closed."); return
            }
            guard let intent = try? FileNappletRequest.parse(data, session: session) else { return }
            if intent.operation == "read" { ready = true }
            fileReceive(intent); return
        }
        guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.absoluteString == "about:blank",
              JSONSerialization.isValidJSONObject(message.body), let data = try? JSONSerialization.data(withJSONObject: message.body),
              let intent = try? NappletIntent.parse(data, session: session, capabilities: capabilities) else { return }
        receive(intent)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url?.absoluteString
        if fileReceive != nil || reportReceive != nil || genericReceive != nil || runtimeReceive != nil {
            if navigationAction.navigationType == .other, url == "about:blank", navigationAction.targetFrame?.isMainFrame == true, !initialMain {
                initialMain = true; return .allow
            }
            if navigationAction.navigationType == .other, url == "about:blank", navigationAction.targetFrame?.isMainFrame == false, !initialEmptyFrame, !initialFrame, !ready {
                initialEmptyFrame = true; return .allow
            }
            if navigationAction.navigationType == .other, url == "about:srcdoc", navigationAction.targetFrame?.isMainFrame == false, !initialFrame {
                initialFrame = true
                #if DEBUG
                bundleFrame = navigationAction.targetFrame
                #endif
                return .allow
            }
            didFail("Navigation ended the napplet session."); return .cancel
        }
        return navigationAction.navigationType == .other && (url == "about:blank" || url == "about:srcdoc") ? .allow : .cancel
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { didFail("The napplet process stopped.") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { didFail(error.localizedDescription) }
}

#if os(iOS)
private struct InstalledNappletWebView: UIViewRepresentable {
    let page: NappletPage
    func makeUIView(context: Context) -> WKWebView { page.webView ?? WKWebView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: ()) { view.stopLoading() }
}
#else
private struct InstalledNappletWebView: NSViewRepresentable {
    let page: NappletPage
    func makeNSView(context: Context) -> WKWebView { page.webView ?? WKWebView() }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: ()) { view.stopLoading() }
}
#endif

#if os(iOS)
extension NappletPage: UIGestureRecognizerDelegate {
    nonisolated func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
