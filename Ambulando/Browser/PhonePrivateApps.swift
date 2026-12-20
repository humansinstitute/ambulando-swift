#if os(iOS)
import AmbulandoCore
import SwiftUI
import WebKit

private struct PrivateCard: Codable {
    let title: String
    let icon: Data?
    let revision: Int
    let alias: String
}

extension AppModel {
    var siteScope: String? {
        guard isUnlocked, canRead, !navigation.value.accessLost, let boundary = selectedWorkspaceBoundary,
              currentSigner == boundary.signerNpub, enabledWorkspaceEntries.contains(where: { $0.boundary == boundary }) else { return nil }
        return boundary.id
    }

    func refreshPrivateSites(_ entry: EnabledWorkspaceEntry, replacePending: Bool = false) {
        guard isUnlocked, entry.enabled, let runtime = entry.runtime, runtime.writeActivity.isEnabled,
              currentSigner == entry.boundary.signerNpub else { return }
        let scope = entry.boundary.id
        let sync = runtime.sync
        Task {
            await sync.refreshPrivateSiteLinks(replacePending: replacePending, installed: { [] }) { [weak self, weak entry] links in
                guard let self, let entry, entry.enabled, self.isUnlocked, self.currentSigner == entry.boundary.signerNpub,
                      self.enabledWorkspaceEntries.contains(where: { $0 === entry }) else { return }
                if self.phonePrivateLinks[scope] != links { self.phonePrivateLinks[scope] = links }
            }
        }
    }

    func canUse(_ site: PrivateSite) -> Bool {
        guard let link = site.link, site.accessible(self), !UserDefaults.standard.bool(forKey: site.hiddenKey),
              phonePrivateLinks[site.scope]?.contains(link) == true else { return false }
        return true
    }

    fileprivate func reviewPhoneSite(_ site: PrivateSite) async throws -> PhoneReview {
        guard canUse(site), let sync, let connection, let workspace = selectedWorkspace,
              let boundary = selectedWorkspaceBoundary, let link = site.link else { throw NSiteFailure.invalid }
        let epoch = wikiContextEpoch
        let file = try await sync.readFileRecord(connection, workspace, fileId: site.fileID)
        guard canUse(site), epoch == wikiContextEpoch, site.accepts(file), file.workspaceId == workspace.id,
              file.rowVersion >= link.revision else { throw NSiteFailure.invalid }
        // Schema 1 discovery rows are create-only. Only the authorized File can supply a newer release.
        try site.checkSource(file, latest: file.rowVersion > link.revision)
        let url = try await fileForExport(file, in: workspace)
        let package = try await Task.detached {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
            guard bytes.count == file.sizeBytes else { throw NSiteFailure.invalid }
            return try PrivatePackage(bytes)
        }.value
        var verified = try site.verified(file, package: package)
        verified.link = link
        verified.installationNonce = UUID()
        guard epoch == wikiContextEpoch, canUse(verified), !Task.isCancelled,
              package.manifest.alias == link.alias, file.rowVersion > link.revision || package.manifest.name == link.title,
              package.manifest.origins.isEmpty || PrivateRowsPolicy.supports(package.manifest, origin: boundary.origin,
                  workspaceID: boundary.workspaceId, app: boundary.appNpub) else { throw NSiteFailure.invalid }
        return PhoneReview(site: verified, package: package, epoch: epoch)
    }

    private func observePrivateTab(_ tab: BrowserTab) {
        guard !tab.closed else { return }
        let valid = withObservationTracking {
            tab.installationValid?() == true
        } onChange: { [weak self, weak tab] in
            Task { @MainActor in
                if let tab { self?.observePrivateTab(tab) }
            }
        }
        if !valid { browser.close(tab) }
    }

    fileprivate func openPhoneSite(_ review: PhoneReview) async throws {
        let site = review.site
        guard canUse(site), let sync, let connection, let workspace = selectedWorkspace, let store,
              let boundary = selectedWorkspaceBoundary, review.epoch == wikiContextEpoch else { throw NSiteFailure.invalid }
        let host = try await PrivateSiteViewer(package: review.package, profile: site.profile) { self.browser.installSigner(in: $0) }
        guard canUse(site), review.epoch == wikiContextEpoch else { throw NSiteFailure.invalid }
        let file = try await sync.readFileRecord(connection, workspace, fileId: site.fileID)
        guard !Task.isCancelled, canUse(site), review.epoch == wikiContextEpoch, site.accepts(file),
              file.workspaceId == workspace.id, file.channelId == site.channel, file.scopeId == site.sourceScope,
              file.storageObjectId == site.objectID, file.rowVersion == site.revision, file.sha256 == site.digest,
              PrivateSite.version(file) == site.versionID else { throw NSiteFailure.stale }
        for tab in browser.tabs where tab.installationID == site.id { browser.close(tab) }
        let card = PrivateCard(title: review.package.manifest.name, icon: review.package.iconPNG,
                               revision: file.rowVersion, alias: review.package.manifest.alias)
        UserDefaults.standard.set(try JSONEncoder().encode(card), forKey: "PhonePrivateCard." + site.id)
        let tab = browser.register(host.web)
        tab.privateViewer = host
        tab.installationID = site.id
        tab.localPermissionOrigin = site.permissionOrigin
        tab.installationLabel = "\(workspace.label) · \(boundary.origin) · File \(site.fileID) · Revision \(file.rowVersion)"
        let epoch = review.epoch
        let latest = LiveQuery<FileRecord?>(initial: nil)
        // Directory links can precede File hydration. Once a local row has been observed,
        // a later deletion must revoke the running page as well as its key requests.
        var observedFile = false
        latest.onLoad = { [weak browser, weak tab] row in
            if row != nil { observedFile = true }
            else if observedFile, let tab { browser?.close(tab) }
        }
        latest.start(store: store, matches: { $0.table == .access || ($0.workspaceId == workspace.id && $0.table == .files) }) {
            try await store.reader.file(workspaceId: workspace.id, id: site.fileID)
        }
        tab.installationValid = { [weak self] in
            guard self?.wikiContextEpoch == epoch, self?.canUse(site) == true, latest.error == nil else { return false }
            guard let row = latest.value, row.rowVersion >= file.rowVersion else { return true }
            return site.accepts(row) && row.rowVersion == file.rowVersion && row.sha256 == file.sha256 &&
                row.storageObjectId == file.storageObjectId && row.channelId == file.channelId && row.scopeId == file.scopeId &&
                PrivateSite.version(row) == site.versionID
        }
        observePrivateTab(tab)
        guard !tab.closed else { throw NSiteFailure.invalid }
        host.browser = browser
        host.network.boundary = boundary
        host.visible = { [weak browser, weak tab] in
            guard let tab, let browser else { return false }
            return browser.presented && browser.selected === tab && tab.webView.window != nil
        }
        host.valid = { [weak tab] in tab?.closed == false && tab?.installationValid?() == true && tab?.privateViewer?.visible() == true }
        host.closeForReload = { [weak browser, weak tab] in
            if let tab { browser?.close(tab) }
        }
        host.committed = { [weak browser, weak tab] in
            if let tab { browser?.documentCommitted(tab) }
        }
        browser.select(tab)
        browser.presented = true
        host.start()
    }
}

private struct PhoneReview: Identifiable {
    let site: PrivateSite
    let package: PrivatePackage
    let epoch: Int
    var id: String { site.id }
}

struct PhonePrivateApps: View {
    let model: AppModel
    let scope: String
    let active: Bool
    @State private var review: PhoneReview?
    @State private var busy = false
    @State private var failed = false
    @State private var cards: [String: PrivateCard] = [:]
    @State private var hidden = Set<String>()

    private var sites: [PrivateSite] {
        guard model.siteScope == scope else { return [] }
        return (model.phonePrivateLinks[scope] ?? []).compactMap { link in
            guard var site = PrivateSite(model, fileID: link.file_id),
                  SiteManifest(version: 1, name: link.title, alias: link.alias, origins: []).valid else { return nil }
            site.link = link
            site.channel = link.channel_id
            return site.accessible(model) ? site : nil
        }
    }

    var body: some View {
        if !sites.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Private apps").font(.headline)
                ForEach(sites) { site in
                    if let link = site.link, !hidden.contains(site.id) {
                        HStack {
                            Button {
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do { review = try await model.reviewPhoneSite(site) }
                                    catch { failed = true }
                                }
                            } label: {
                                Label {
                                    Text(cards[site.id]?.title ?? link.title)
                                } icon: {
                                    if let png = cards[site.id]?.icon, let icon = UIImage(data: png) {
                                        Image(uiImage: icon).resizable().frame(width: 36, height: 36).clipShape(RoundedRectangle(cornerRadius: 8))
                                    } else { Image(systemName: "lock.app") }
                                }.font(.headline)
                            }
                            Spacer()
                            Menu {
                                Button("Hide on this phone") {
                                    for tab in model.browser.tabs where tab.installationID == site.id { model.browser.close(tab) }
                                    UserDefaults.standard.set(true, forKey: site.hiddenKey)
                                    hidden.insert(site.id)
                                }
                            } label: { Image(systemName: "ellipsis.circle") }
                        }
                    }
                }
                if !hidden.isEmpty {
                    Button("Restore hidden private apps") {
                        for site in sites { UserDefaults.standard.removeObject(forKey: site.hiddenKey) }
                        hidden.removeAll()
                    }
                }
                if busy { ProgressView("Verifying private app…") }
            }
            .onChange(of: sites, initial: true) { _, _ in
                cards.removeAll()
                for site in sites {
                    if let data = UserDefaults.standard.data(forKey: "PhonePrivateCard." + site.id),
                       let card = try? JSONDecoder().decode(PrivateCard.self, from: data),
                       card.alias == site.link?.alias, card.revision >= (site.link?.revision ?? 0) { cards[site.id] = card }
                }
                hidden = Set(sites.filter { UserDefaults.standard.bool(forKey: $0.hiddenKey) }.map(\.id))
            }
            .disabled(!active || busy)
            .alert("Private app unavailable", isPresented: $failed) {
                Button("OK") {}
            } message: { Text("Check your connection and File access. Only verified, compatible packages can open.") }
            .alert("Review private app", isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }), presenting: review) { item in
                Button("Trust and open") {
                    guard active else { return }
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await model.openPhoneSite(item)
                            cards[item.id] = PrivateCard(title: item.package.manifest.name, icon: item.package.iconPNG,
                                                         revision: item.site.revision ?? 0, alias: item.package.manifest.alias)
                        }
                        catch { failed = true }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { item in
                let access = item.package.manifest.origins.isEmpty ? "Offline app" :
                    "Allow signed Tracker requests on " + PrivateRowsPolicy.server + " for data app " + PrivateRowsPolicy.dataApp
                Text("\(item.package.manifest.name) · \(item.package.manifest.alias)\nFile \(item.site.fileID) · Revision \(item.site.revision ?? 0)\n\(access)\nOpen only if you trust this source. Key requests require separate approval.")
            }
        }
    }
}
#endif
