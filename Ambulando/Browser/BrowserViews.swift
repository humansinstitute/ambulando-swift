import AmbulandoCore
import SwiftUI
import WebKit
import UniformTypeIdentifiers

/// The full-screen browser. All chrome is one compact bar at the bottom: **Ambulando** (always returns to the app
/// exactly as it was), back, forward, the site/address field, the tab switcher and an overflow menu for everything else.
struct BrowserView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var address = ""
    @FocusState private var editing: Bool

    private var browser: BrowserModel { model.browser }

    var body: some View {
        @Bindable var browser = browser
        VStack(spacing: 0) {
            FixtureBanner()
            ZStack {
                if let tab = browser.selected {
                    WebViewHost(webView: tab.webView).id(tab.id)
                    if tab.isBlank && !tab.loading { BrowserStartPage() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let refusal = browser.selected?.refusal { notice(refusal, systemImage: "exclamationmark.triangle").accessibilityIdentifier("browser.refusal") }
            if browser.locked {
                notice("Ambulando is locked. Websites cannot use your Nostr key until you unlock.", systemImage: "lock")
                    .accessibilityIdentifier("browser.locked")
            }
            if let tab = browser.selected, tab.privateViewer != nil {
                privatePermissions(tab)
            }
            if browser.grantSaveFailed {
                HStack {
                    Text("Key permissions could not be saved. Retry before quitting.")
                    Button("Retry save") { browser.retryGrantSave() }
                }.font(.callout).padding(8)
            }
            bottomBar
        }
        .background(Amb.background)
        .onAppear { syncAddress() }
        .onChange(of: browser.selected?.url) { _, _ in if !editing { syncAddress() } }
        .onChange(of: browser.selectedId) { _, _ in syncAddress() }
        .sheet(item: Binding(get: { browser.prompt }, set: { value in
            // Swiped away: the same as rejecting.
            if value == nil, let prompt = browser.prompt { browser.answer(prompt, .deny(remember: false)) }
        })) { prompt in
            let scope = browser.tabs.first { $0.id == prompt.context.tabId }?.installationLabel
            NostrApprovalSheet(prompt: prompt, installation: scope) { browser.answer(prompt, $0) }
        }
        .modifier(BrowserDownloadExporter(browser: browser))
        .sheet(isPresented: $browser.showingTabs) { BrowserTabsView() }
        .confirmationDialog("Open in another app?", isPresented: Binding(get: { browser.pendingExternal != nil }, set: { if !$0 { browser.pendingExternal = nil } }),
                            titleVisibility: .visible, presenting: browser.pendingExternal) { url in
            Button("Open \(url.scheme ?? "link"):") { openURL(url); browser.pendingExternal = nil }
            Button("Cancel", role: .cancel) { browser.pendingExternal = nil }
        } message: { url in Text(String(url.absoluteString.prefix(300))) }
        .alert(browser.dialog?.origin ?? "", isPresented: Binding(get: { browser.dialog != nil }, set: { if !$0 { browser.dialog?.reply(false); browser.dialog = nil } }),
               presenting: browser.dialog) { dialog in
            if dialog.confirm { Button("Cancel", role: .cancel) { dialog.reply(false); browser.dialog = nil } }
            Button("OK") { dialog.reply(true); browser.dialog = nil }
        } message: { dialog in Text(dialog.message) }
    }

    private func privatePermissions(_ tab: BrowserTab) -> some View {
        let origin = tab.localPermissionOrigin
        let permissions = browser.permissions(origin: origin)
        let windows = browser.keyWindows.filter { $0.key.hasPrefix(origin + "|") }
        return TimelineView(.periodic(from: .now, by: 1)) { clock in
            let remaining = windows.values.map { $0.remaining(at: clock.date) }.filter { $0 > .zero }.max()
            if remaining != nil || !permissions.isEmpty {
                HStack {
                    Image(systemName: "key.fill")
                    VStack(alignment: .leading) {
                        if let remaining {
                            Text("All key requests · \(remaining.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated))) left")
                                .monospacedDigit()
                                .accessibilityIdentifier("nostr.remaining")
                        }
                        if !permissions.isEmpty {
                            Menu(permissions.count == 1 ? permissions[0].label + " until revoked" : "\(permissions.count) remembered key permissions") {
                                ForEach(permissions, id: \.key) { item in
                                    Button("Revoke " + item.label) { browser.revoke(grant: item.key) }
                                }
                            }.fixedSize()
                        }
                    }
                    Spacer()
                    Button("Revoke all key approvals") { browser.forget(origin: origin) }
                        .accessibilityIdentifier("nostr.revokeAll")
                }.font(.callout).padding(8)
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 2) {
            if !editing {
                Button { browser.presented = false } label: {
                    Image("PassageMark").resizable().scaledToFit().frame(width: 22, height: 22).barTarget()
                }
                .accessibilityLabel("Back to Ambulando")
                .accessibilityIdentifier("browser.return")
                Button { browser.selected?.webView.goBack() } label: { Image(systemName: "chevron.left").barTarget() }
                    .disabled(!(browser.selected?.canGoBack ?? false)).accessibilityLabel("Back").accessibilityIdentifier("browser.back")
                #if os(macOS)
                if let tab = browser.selected, tab.canGoForward {
                    Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right").barTarget() }
                        .accessibilityLabel("Forward").accessibilityIdentifier("browser.forward")
                }
                #else
                Button { browser.selected?.webView.goForward() } label: { Image(systemName: "chevron.right").barTarget() }
                    .disabled(!(browser.selected?.canGoForward ?? false)).accessibilityLabel("Forward").accessibilityIdentifier("browser.forward")
                #endif
            }
            addressField
            if editing {
                Button("Cancel") { editing = false }.font(.amb(.subheadline)).padding(.leading, 8).frame(minHeight: 44)
                    .accessibilityIdentifier("browser.address.cancel")
            } else {
                #if os(macOS)
                if let tab = browser.selected, tab.privateViewer == nil, !tab.isBlank, let url = tab.url {
                    Button { browser.reload(url, in: tab) } label: { Image(systemName: "arrow.clockwise").barTarget() }
                        .accessibilityLabel("Refresh page").help("Refresh page")
                        .accessibilityIdentifier("browser.refresh")
                }
                #endif
                Button { browser.showingTabs = true } label: {
                    Text("\(browser.tabs.count)").font(.amb(.caption).weight(.bold)).frame(minWidth: 20, minHeight: 20)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Amb.foreground, lineWidth: 1.5))
                        .barTarget()
                }
                .accessibilityLabel("\(browser.tabs.count) open \(browser.tabs.count == 1 ? "tab" : "tabs")")
                .accessibilityIdentifier("browser.tabs")
                if browser.downloadTransfer != nil {
                    Button { browser.downloadTransfer?.cancel() } label: { Image(systemName: "xmark.circle").barTarget() }
                        .accessibilityLabel("Cancel download")
                }
                menu
                #if os(macOS)
                MacRefreshDataButton()
                #endif
            }
        }
        .font(.amb(.body).weight(.medium))
        .tabletReadingWidth()
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Amb.card.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            if let tab = browser.selected, tab.loading {
                ProgressView(value: tab.progress).progressViewStyle(.linear).tint(Amb.primary).frame(height: 2)
            } else {
                Rectangle().fill(Amb.border).frame(height: 0.5)
            }
        }
    }

    private var addressField: some View {
        HStack(spacing: 6) {
            Image(systemName: browser.selected?.origin != nil ? "lock.fill" : "globe").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            TextField("Search or enter address", text: $address)
                .focused($editing)
                .urlEntry()
                .autocorrectionDisabled()
                .submitLabel(.go)
                .font(.amb(.subheadline))
                .onSubmit {
                    guard let tab = browser.selected else { return }
                    if browser.go(address, in: tab) { editing = false }
                }
                .onChange(of: editing) { _, on in
                    #if os(macOS)
                    if browser.selected?.privateViewer != nil { address = hostLabel; return }
                    #endif
                    address = on ? (browser.selected?.url.flatMap { $0.scheme == "about" ? nil : $0.absoluteString } ?? "") : hostLabel
                }
                .accessibilityIdentifier("browser.address")
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .background(Amb.muted, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 4)
    }

    /// Everything that is not used on every page, grouped: the current page, the tab, the site and browsing data.
    /// Page-level actions (such as saving the page as a favourite) are in `pageActions`; the bar itself stays at six controls.
    private var menu: some View {
        Menu {
            if let tab = browser.selected {
                Section { pageActions(tab) }
                Section {
                    Button { browser.open(nil) } label: { Label("New tab", systemImage: "plus.square.on.square") }
                    Button(role: .destructive) { browser.close(tab) } label: { Label("Close tab", systemImage: "xmark") }
                }
                if let origin = tab.origin, browser.sites[origin] != nil || !browser.permissions(origin: origin).isEmpty {
                    Section("Site permissions") {
                        ForEach(browser.permissions(origin: origin), id: \.key) { permission in
                            Button("Revoke " + permission.label, role: .destructive) { browser.revoke(grant: permission.key) }
                        }
                        Button(role: .destructive) { browser.forget(origin: origin) } label: {
                            Label("Forget Nostr permission for \(URL(string: origin)?.host ?? origin)", systemImage: "key.slash")
                        }
                    }
                }
            } else {
                Button { browser.open(nil) } label: { Label("New tab", systemImage: "plus.square.on.square") }
            }
            Section {
                Button(role: .destructive) { Task { await browser.clearBrowsingData() } } label: { Label("Clear browsing data", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis.circle").barTarget()
        }
        .accessibilityLabel("Browser menu")
        .accessibilityIdentifier("browser.menu")
    }

    @ViewBuilder private func pageActions(_ tab: BrowserTab) -> some View {
        #if os(macOS)
        if tab.privateViewer == nil { webActions(tab) }
        #else
        webActions(tab)
        #endif
    }

    @ViewBuilder private func webActions(_ tab: BrowserTab) -> some View {
        if tab.loading {
            Button { tab.webView.stopLoading() } label: { Label("Stop loading", systemImage: "xmark") }
        } else if let url = tab.url, !tab.isBlank {
            Button { browser.reload(url, in: tab) } label: {
                #if os(macOS)
                Label("Reload web page", systemImage: "arrow.clockwise")
                #else
                Label("Reload", systemImage: "arrow.clockwise")
                #endif
            }
        }
        if let url = tab.url, url.scheme == "https" {
            if browser.favourites.favourite(for: url) != nil {
                Button { browser.toggleFavourite(tab) } label: { Label("Remove from Favourites", systemImage: "star.slash") }
            } else {
                Button { browser.toggleFavourite(tab) } label: { Label("Add to Favourites", systemImage: "star") }
            }
            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
            Button { browser.openInSystemBrowser(url) } label: { Label("Open in Safari", systemImage: "safari") }
                .accessibilityIdentifier("browser.openInSafari")
        }
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage).font(.amb(.caption)).foregroundStyle(Amb.foreground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Amb.muted)
    }

    private var hostLabel: String {
        #if os(macOS)
        if let site = browser.selected?.viewer?.site {
            return "\(site.alias).ambulando · \(site.event.pubkey.prefix(12))"
        }
        #endif
        guard let url = browser.selected?.url, url.scheme != "about" else { return "" }
        return browser.selected?.displayHost ?? url.absoluteString
    }

    private func syncAddress() { address = editing ? address : hostLabel }
}

private extension View {
    /// A 44-point touch target for an icon in the browser bar.
    func barTarget() -> some View { frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
}

extension BrowserModel {
    func reload(_ url: URL, in tab: BrowserTab) {
        if let sample = samplePage, url.host == sample.url.host { load(url, in: tab) } else { tab.webView.reload() }
    }
}

/// Hosts a tab's existing `WKWebView`; switching tabs swaps which view is inside, never recreating one.
@MainActor
private struct WebViewHost {
    let webView: WKWebView

    private func attach(to container: PlatformView) {
        guard webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

#if os(iOS)
extension WebViewHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .systemBackground
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) { attach(to: container) }
}
#else
extension WebViewHost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) { attach(to: container) }
}
#endif

/// Ambulando first, then every open tab.
struct BrowserTabsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let browser = model.browser
        NavigationStack {
            List {
                Section {
                    Button {
                        browser.showingTabs = false
                        browser.presented = false
                    } label: {
                        Label { Text("Ambulando").font(.amb(.body).weight(.semibold)) } icon: { Image("PassageMark").resizable().scaledToFit().frame(width: 22, height: 22) }
                    }
                    .accessibilityIdentifier("browser.tabs.ambulando")
                }
                Section("Tabs") {
                    ForEach(browser.tabs) { tab in
                        HStack {
                            Button { browser.select(tab) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.displayTitle).font(.amb(.subheadline).weight(tab.id == browser.selected?.id ? .semibold : .regular)).lineLimit(1)
                                    if let host = tab.displayHost { Text(host).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Button { browser.close(tab) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Amb.mutedForeground) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Close \(tab.displayTitle)")
                        }
                        .accessibilityIdentifier("browser.tabs.item")
                    }
                }
            }
            .navigationTitle("Tabs")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { browser.showingTabs = false; browser.open(nil) } label: { Label("New tab", systemImage: "plus") }
                        .accessibilityIdentifier("browser.tabs.new")
                }
            }
        }
        // Without a size the Mac sheet collapsed to its toolbar and showed no tabs.
        .macSheetSize(minWidth: 440, idealWidth: 520, minHeight: 360, idealHeight: 480)
    }
}

/// The native question for `window.nostr`: which site is asking and, for a signature, exactly what is signed.
struct NostrApprovalSheet: View {
    let prompt: NIP07Prompt
    var installation: String? = nil
    private var operation: String {
        switch prompt.kind {
        case .connect: "public key requests"
        case .sign(let event): "kind \(event.kind) signatures"
        case .encrypt: "self-encryption requests"
        case .decrypt: "self-decryption requests"
        }
    }
    let decide: (NIP07Decision) -> Void
    private var host: String { URL(string: prompt.context.origin)?.host ?? prompt.context.origin }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Text(navigationTitle).font(.title2.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 20)
            review.formStyle(.grouped)
            Divider()
            continuingDisclosure
            HStack(spacing: 12) {
                Button("Deny", role: .cancel) { decide(.deny(remember: false)) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("nostr.deny")
                Spacer()
                approvalButtons
            }
            .padding(20)
        }
        .macSheetSize(minWidth: 500, idealWidth: 580, minHeight: 500, idealHeight: 640)
        #else
        NavigationStack {
            review.navigationTitle(navigationTitle).inlineTitle()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 8) {
                        continuingDisclosure
                        HStack { approvalButtons }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        Button("Deny", role: .cancel) { decide(.deny(remember: false)) }
                            .accessibilityIdentifier("nostr.deny")
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal).padding(.top, 8)
                    .background(.bar)
                }
        }
        .presentationDetents([.large])
        #endif
    }

    @ViewBuilder private var continuingDisclosure: some View {
        if !prompt.requiresPeerApproval && prompt.context.origin.hasPrefix("local://") && prompt.context.origin.contains("/continuing/") {
            Text("Until revoked includes \(operation) on verified updates from the same author with unchanged network access.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal)
        }
    }

    @ViewBuilder private var approvalButtons: some View {
        if !prompt.requiresPeerApproval {
            let local = prompt.context.origin.hasPrefix("local://")
            Button { decide(.allow(remember: true)) } label: {
                Text("Allow until revoked")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier(local ? "nostr.allowType" : "nostr.alwaysAllow")
        }
        Button("Allow once") { decide(.allow(remember: false)) }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("nostr.allow")
    }

    private var review: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    #if os(macOS)
                    Label(host, systemImage: "lock.fill").font(.headline)
                        .accessibilityIdentifier("nostr.origin")
                    Text(verbatim: prompt.context.origin.hasPrefix("local://") ? "Verified local installation" : prompt.context.origin).font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    if let installation, !installation.isEmpty { Text(verbatim: installation) }
                    Text("This site " + summary).padding(.top, 4)
                    #else
                    Label(host, systemImage: "lock.fill").font(.amb(.title3).weight(.semibold)).foregroundStyle(Amb.foreground)
                        .accessibilityIdentifier("nostr.origin")
                    Text(prompt.context.origin.hasPrefix("local://") ? "Verified local installation" : prompt.context.origin).font(.amb(.caption, design: .monospaced)).foregroundStyle(Amb.mutedForeground)
                    if let installation, !installation.isEmpty { Text(verbatim: installation).font(.caption) }
                    Text(summary).font(.amb(.subheadline)).foregroundStyle(Amb.foreground)
                    #endif
                }
                #if os(macOS)
                .fixedSize(horizontal: false, vertical: true)
                #endif
                .padding(.vertical, 4)
            }
            if case .sign(let event) = prompt.kind {
                Section("What will be signed") {
                    LabeledContent("Kind", value: "\(event.kind) · \(Self.kindName(event.kind))")
                    LabeledContent("Time", value: Date(timeIntervalSince1970: TimeInterval(event.createdAt)).formatted(date: .abbreviated, time: .standard))
                    if event.content.isEmpty {
                        Text("No content").foregroundStyle(Amb.mutedForeground)
                    } else {
                        ScrollView {
                            #if os(macOS)
                            Text(verbatim: event.content).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                .font(.amb(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            #else
                            Text(String(event.content.prefix(4000)) + (event.content.count > 4000 ? "…" : ""))
                                .font(.amb(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            #endif
                        }
                            .frame(maxHeight: 180)
                            .accessibilityIdentifier("nostr.content")
                    }
                }
                if !event.tags.isEmpty {
                    Section("Tags (\(event.tags.count))") {
                        ScrollView {
                            Text(verbatim: String(reflecting: event.tags))
                                .font(.amb(.caption, design: .monospaced)).lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }.frame(maxHeight: 150)
                    }
                }
            }
            if let detail = cipherDetail {
                Section(detail.title) {
                    if prompt.requiresPeerApproval {
                        Text(verbatim: NostrKeys.npub(publicKeyHex: detail.peer) ?? detail.peer)
                            .font(.amb(.footnote, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        LabeledContent("With", value: detail.isSelf ? "Your own key (private data)" : shortNpub(NostrKeys.npub(publicKeyHex: detail.peer) ?? detail.peer))
                    }
                    LabeledContent("Size", value: "\(detail.bytes) bytes")
                }
            }
            if let npub = prompt.npub {
                Section("Your key") { Text(shortNpub(npub)).font(.amb(.footnote, design: .monospaced)) }
            }
            #if os(macOS)
            Section("Access") {
                Text(permissionExplanation).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if prompt.context.origin.hasPrefix("local://") && !prompt.requiresPeerApproval {
                    Text("Allow timed access except peer encryption and decryption")
                    HStack {
                        Button("60 minutes") { decide(.allowAll(.hour)) }
                            .accessibilityIdentifier("nostr.allowHour")
                        Button("24 hours") { decide(.allowAll(.day)) }
                            .accessibilityIdentifier("nostr.allowDay")
                        Button("1 week") { decide(.allowAll(.week)) }
                            .accessibilityIdentifier("nostr.allowWeek")
                    }
                    .buttonStyle(.bordered)
                }
            }
            #else
            Section {
                if prompt.context.origin.hasPrefix("local://") && !prompt.requiresPeerApproval {
                    Button("Allow key requests for this launch (up to 60 minutes)") { decide(.allowAll(.hour)) }
                }
            } footer: {
                Text(permissionExplanation)
            }
            #endif
        }
    }

    private var permissionExplanation: String {
        if prompt.requiresPeerApproval {
            return "Allow only this request with the displayed peer. Each peer request needs separate approval."
        }
        let scope: String
        switch prompt.kind {
        case .connect: scope = "Only share your public key. Signing, encrypting and decrypting still ask separately."
        case .sign(let event): scope = "Only sign events of kind \(event.kind). Other kinds, encryption and decryption still ask separately."
        case .encrypt: scope = "Only encrypt, including messages with any key. Decryption and signing still ask separately."
        case .decrypt: scope = "Only decrypt, including messages with any key. Encryption and signing still ask separately."
        }
        if prompt.context.origin.hasPrefix("local://") {
            let duration = prompt.context.origin.contains("/continuing/")
                ? "Includes verified updates by the same author with unchanged network access."
                : "For this installed version only."
            let saved = "Until revoked covers only \(operation) for this installation, workspace and key. \(duration) Revoke above the browser bar."
            #if os(macOS)
            return saved + " HTTP signatures cover all methods and paths on declared origins. Timed access allows public key access, any signing kind, self-encryption and self-decryption. Lock or quit ends it early."
            #else
            return saved + " Timed access allows public key requests, workspace HTTP signatures and encryption or decryption with your own key."
            #endif
        }
        return scope + " Allow until revoked remembers this exact site and active account after restart. Revoke in the browser’s Site permissions menu."
    }

    private var summary: String {
        switch prompt.kind {
        case .connect: "wants to know your public Nostr key, so it can recognise you."
        case .sign: "asks you to sign this event with your Nostr key."
        case .encrypt(_, let isSelf, _): isSelf ? "asks to encrypt private data for you with your Nostr key." : "asks to encrypt a message to another key with your Nostr key."
        case .decrypt(_, let isSelf, _): isSelf ? "asks to read private data encrypted to you with your Nostr key." : "asks to decrypt a message from another key with your Nostr key."
        }
    }

    private var cipherDetail: (title: String, peer: String, isSelf: Bool, bytes: Int)? {
        switch prompt.kind {
        case .encrypt(let peer, let isSelf, let bytes): ("What will be encrypted", peer, isSelf, bytes)
        case .decrypt(let peer, let isSelf, let bytes): ("What will be decrypted", peer, isSelf, bytes)
        default: nil
        }
    }

    private var navigationTitle: String {
        switch prompt.kind {
        case .connect: "Connect to Nostr"
        case .sign: "Sign with Nostr"
        case .encrypt: "Encrypt with Nostr"
        case .decrypt: "Decrypt with Nostr"
        }
    }

    static func kindName(_ kind: Int) -> String {
        switch kind {
        case 0: "Profile"
        case 1: "Note"
        case 3: "Follow list"
        case 4: "Direct message (NIP-04)"
        case 5: "Deletion"
        case 6: "Repost"
        case 7: "Reaction"
        case 1111: "Comment"
        case 9734: "Zap request"
        case 10002: "Relay list"
        case 22242: "Relay sign-in (NIP-42)"
        case 24242: "Blossom authorisation"
        case 27235: "HTTP sign-in (NIP-98)"
        case 30023: "Article"
        default: "Other"
        }
    }
}

private struct BrowserDownloadExporter: ViewModifier {
    @Bindable var browser: BrowserModel
    func body(content: Content) -> some View {
        content.fileExporter(isPresented: $browser.exportingDownload, document: browser.downloadFile,
                             contentType: UTType.data, defaultFilename: browser.downloadFilename) { result in
            if case .failure(let error) = result { browser.selected?.refusal = "Could not save download: \(error.localizedDescription)" }
            browser.downloadFile = nil
        }
        .onChange(of: browser.exportingDownload) { _, exporting in
            if !exporting { browser.downloadFile = nil }
        }
    }
}
