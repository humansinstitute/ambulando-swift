import AmbulandoCore
import Foundation
import SwiftUI
import WebKit

/// Device-local private NSite installations for every boundary this session has opened.
/// SwiftUI reads only this in-memory projection of the file-backed store.
@MainActor @Observable final class NSiteModel {
    var installs: [String: [NSiteInstallation]] = [:]
    var revision = 0
    /// Bumped after explicit consent adds an Apps card, so the library reloads its local snapshot.
    var libraryRevision = 0
    #if os(iOS)
    var request: PrivateSite?
    var opening: UUID?
    #endif
    var info: NSiteInstallation?
    /// Installation awaiting confirmation of an uninstall started from its card.
    var uninstalling: NSiteInstallation?
    /// Installations whose user chose "Show in Apps" and whose card is not yet saved.
    /// Only these are projected into the library; other installs never write a card.
    var pendingCards = Set<String>()
    /// A load waiting to start per boundary (shared by callers that arrive meanwhile),
    /// and the most recent load, which the next one waits for.
    @ObservationIgnored var queuedLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var lastLoad: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var checking = Set<String>()
    @ObservationIgnored var checked: [String: Date] = [:]
    @ObservationIgnored var store: NSiteInstallStore?
}

/// Bytes are always fetched through a unique cache so a review never reuses an
/// earlier export, even for an unchanged digest.
func freshNSitePackage(_ sync: WorkspaceSync, _ connection: ConnectionRecord,
                       _ workspace: WorkspaceRecord, file: FileRecord) async throws -> Data {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("nsite-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try await sync.fileForExport(connection, workspace, file: file, cache: FileCache(root: root))
    try Task.checkCancellation()
    guard url.path.hasPrefix(root.path + "/") else { throw NSiteFailure.invalid }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
    guard bytes.count == file.sizeBytes else { throw NSiteFailure.invalid }
    return bytes
}

extension PrivateSite {
    init(installation i: NSiteInstallation) {
        scope = i.scope
        fileID = i.fileID
        manifest = SiteManifest(version: 1, name: i.name, alias: i.alias, origins: i.origins)
        revision = i.revision
        digest = i.sha256
        objectID = i.objectID
        channel = i.channelID
        sourceScope = i.sourceScopeID
        versionID = i.versionID
        installationNonce = i.installationNonce
        versionAuthor = i.versionAuthor
        permissionNonce = i.permissionNonce
    }

    func installation(workspaceID: String, sizeBytes: Int) throws -> NSiteInstallation {
        guard let manifest, let revision, let digest, let channel else { throw NSiteFailure.invalid }
        var record = NSiteInstallation(scope: scope, workspaceID: workspaceID, fileID: fileID, channelID: channel,
                                 sourceScopeID: sourceScope, name: manifest.name, alias: manifest.alias,
                                 origins: manifest.origins, revision: revision, sha256: digest, sizeBytes: sizeBytes,
                                 objectID: objectID, versionID: versionID, installationNonce: installationNonce)
        record.versionAuthor = versionAuthor
        record.permissionNonce = permissionNonce
        return record
    }
}

/// A verified candidate awaiting the user's decision.
struct NSiteReview {
    let site: PrivateSite
    let package: PrivatePackage
    let bytes: Data
    let decision: NSiteUpdateDecision
    let previous: NSiteInstallation?
}

extension NSiteUpdateRejection {
    var message: String {
        switch self {
        case .rollback: "This File is older than the version you already trusted. Nothing was changed."
        case .substitution: "This File changed without a new revision. Nothing was changed."
        case .continuity: "This File moved to a different workspace, channel or scope. Nothing was changed."
        case .aliasChanged: "This release uses a different address from the installed app. Nothing was changed."
        case .aliasTaken: "Another File in this workspace already uses this app address."
        case .corrupt: "The saved copy is damaged. Check for an update to repair it."
        }
    }
}

extension AppModel {
    // MARK: Platform state

    var nsiteOpening: UUID? {
        get {
            #if os(macOS)
            publicSites.openingPrivateSite
            #else
            nsites.opening
            #endif
        }
        set {
            #if os(macOS)
            publicSites.openingPrivateSite = newValue
            #else
            nsites.opening = newValue
            #endif
        }
    }

    var nsiteGeneration: Int {
        #if os(macOS)
        publicSites.generation
        #else
        wikiContextEpoch
        #endif
    }

    var nsiteRequest: PrivateSite? {
        get {
            #if os(macOS)
            publicSites.privateRequest
            #else
            nsites.request
            #endif
        }
        set {
            #if os(macOS)
            publicSites.privateRequest = newValue
            #else
            nsites.request = newValue
            #endif
        }
    }

    private var privateLinks: [String: [PrivateSiteLink]] {
        #if os(macOS)
        publicSites.linksByScope
        #else
        phonePrivateLinks
        #endif
    }

    func nsiteStore() -> NSiteInstallStore {
        if let store = nsites.store { return store }
        let root = fixture?.directory ?? URL.applicationSupportDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Ambulando", isDirectory: true)
        let store = NSiteInstallStore(root: root)
        nsites.store = store
        return store
    }

    // MARK: Local projection

    var installedPrivateSites: [PrivateSite] {
        _ = nsites.revision
        guard let scope = siteScope else { return [] }
        return (nsites.installs[scope] ?? []).map(PrivateSite.init(installation:)).filter { $0.accessible(self) }
    }

    var linkedPrivateSites: [PrivateSite] {
        _ = nsites.revision
        #if os(macOS)
        _ = publicSites.revision
        #endif
        guard let scope = siteScope, let links = privateLinks[scope] else { return [] }
        var known = Set((nsites.installs[scope] ?? []).map(\.fileID))
        return links.compactMap { link in
            guard known.insert(link.file_id).inserted, var site = PrivateSite(self, fileID: link.file_id),
                  !UserDefaults.standard.bool(forKey: site.hiddenKey),
                  SiteManifest(version: 1, name: link.title, alias: link.alias, origins: []).valid else { return nil }
            site.channel = link.channel_id
            site.link = link
            return site.accessible(self) ? site : nil
        }
    }

    func nsiteInstallation(fileID: String) -> NSiteInstallation? {
        _ = nsites.revision
        guard let scope = siteScope else { return nil }
        return nsites.installs[scope]?.first { $0.fileID == fileID.lowercased() }
    }

    func privateAliasClaimed(_ alias: String, scope: String) -> Bool {
        if alias == SiteManifest.legacy.label, UserDefaults.standard.string(forKey: "Muster." + scope) != nil { return true }
        return (nsites.installs[scope] ?? []).contains { $0.alias == alias + ".ambulando" }
    }

    /// Read installations for a boundary from local storage, migrating earlier local copies once.
    /// Loads are serialized per boundary and every caller waits for a read that starts after
    /// its call, so an earlier read can never overwrite a later commit. Callers that arrive
    /// before a queued read starts share it.
    func loadNSites(_ scope: String) async {
        if let queued = nsites.queuedLoads[scope] { await queued.value; return }
        let previous = nsites.lastLoad[scope]
        var task: Task<Void, Never>!
        task = Task { @MainActor in
            await previous?.value
            if nsites.queuedLoads[scope] == task { nsites.queuedLoads[scope] = nil }
            let store = nsiteStore()
            #if os(macOS)
            await migrateLegacyPrivateSites(scope, store: store)
            #endif
            guard let installs = try? await store.installs(scope: scope) else { return }
            if nsites.installs[scope] != installs {
                nsites.installs[scope] = installs
                nsites.revision += 1
            }
        }
        nsites.queuedLoads[scope] = task
        nsites.lastLoad[scope] = task
        await task.value
        if nsites.lastLoad[scope] == task { nsites.lastLoad[scope] = nil }
    }

    func ensureNSitesLoaded() async {
        guard let scope = siteScope, nsites.installs[scope] == nil else { return }
        await loadNSites(scope)
    }

    // MARK: Launch

    func closePrivateSite(_ site: PrivateSite) {
        for tab in browser.tabs where tab.installationID == site.id { browser.close(tab) }
    }

    /// A personal File card. Installed private apps launch locally; known packages open
    /// their install review; everything else keeps its File destination.
    func openFileApp(workspaceID: String, fileID: String) {
        guard workspaceID == selectedWorkspace?.id, siteScope != nil else { return }
        Task {
            await ensureNSitesLoaded()
            guard workspaceID == selectedWorkspace?.id else { return }
            if let site = installedPrivateSites.first(where: { $0.fileID == fileID.lowercased() }) {
                requestPrivateSite(site)
            } else if let link = linkedPrivateSites.first(where: { $0.fileID == fileID.lowercased() }) {
                nsiteRequest = link
            } else {
                push(.file(workspaceId: workspaceID, fileId: fileID), in: .toolbox)
            }
        }
    }

    /// Open an installed app from verified local bytes without waiting for the network.
    func requestPrivateSite(_ site: PrivateSite) {
        guard let installed = installedPrivateSites.first(where: { $0.id == site.id }),
              let install = nsiteInstallation(fileID: installed.fileID) else {
            nsiteRequest = linkedPrivateSites.first(where: { $0.id == site.id }) ?? site
            return
        }
        if let tab = browser.tabs.first(where: { $0.installationID == installed.id && !$0.closed }) {
            if tab.installationRevision == install.revision && tab.installationDigest == install.sha256 {
                browser.select(tab)
                browser.presented = true
                checkNSiteUpdate(install)
                return
            }
            // A warm tab from an older release is replaced, never reused.
            browser.close(tab)
        }
        guard nsiteOpening == nil else { return }
        let launch = UUID()
        nsiteOpening = launch
        let generation = nsiteGeneration
        Task {
            defer { if nsiteOpening == launch { nsiteOpening = nil } }
            do {
                try await checkLocalSource(install)
                let bytes = try await nsiteStore().archive(install)
                let package = try await Task.detached { try PrivatePackage(bytes) }.value
                guard package.digest == install.sha256, package.manifest.alias == install.alias,
                      package.manifest.origins == install.origins else { throw NSiteUpdateRejection.corrupt }
                try checkNetworkProfile(package, fileID: install.fileID, channel: install.channelID, revision: install.revision)
                let host = try await PrivateSiteViewer(package: package, profile: installed.profile) { self.browser.installSigner(in: $0) }
                // Status fields (an available update) may change meanwhile; the trusted release must not.
                guard nsiteOpening == launch, !Task.isCancelled, nsiteValid(installed, install, generation: generation) else {
                    throw NSiteFailure.invalid
                }
                present(host, site: installed, install: install, generation: generation, committed: false)
                checkNSiteUpdate(install)
            } catch NSiteUpdateRejection.corrupt {
                guard generation == nsiteGeneration else { return }
                notice = NSiteUpdateRejection.corrupt.message
                nsiteRequest = installed
            } catch {
                guard generation == nsiteGeneration, installed.scope == siteScope else { return }
                notice = "Couldn’t open \(install.name). Check File access in this workspace."
            }
        }
    }

    /// Local evidence of removal blocks launch without contacting the server. A newer row
    /// that is not a valid package keeps the last verified bytes usable.
    private func checkLocalSource(_ install: NSiteInstallation) async throws {
        guard let store, let row = try await store.reader.file(workspaceId: install.workspaceID, id: install.fileID) else { return }
        guard !Self.nsiteSourceBlocked(row, install) else { throw NSiteFailure.invalid }
        if row.rowVersion > install.revision, PrivateSite(installation: install).accepts(row), let digest = row.sha256 {
            await noteLatest(install, revision: row.rowVersion, sha256: digest)
        }
    }

    /// The File was archived or deleted.
    nonisolated static func nsiteSourceRemoved(_ file: FileRecord) -> Bool {
        file.archived || (try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any]).map {
            ($0["deleted_at"] as? String) != nil || ($0["record_state"] as? String) == "deleted"
        } == true
    }

    /// Launch and running pages stop when the source File is removed or leaves its
    /// workspace or channel. The trusted bytes are kept until confirmed revocation.
    nonisolated static func nsiteSourceBlocked(_ file: FileRecord, _ install: NSiteInstallation) -> Bool {
        file.id.lowercased() != install.fileID || nsiteSourceRemoved(file) ||
            file.workspaceId.lowercased() != install.workspaceID || file.channelId.lowercased() != install.channelID
    }

    private func checkNetworkProfile(_ package: PrivatePackage, fileID: String, channel: String, revision: Int) throws {
        #if os(iOS)
        guard let boundary = selectedWorkspaceBoundary else { throw NSiteFailure.invalid }
        let manifest = package.manifest
        if manifest.origins.isEmpty, manifest.alias != "socialplan.ambulando",
           fileID != PrivateRowsPolicy.plannerFile { return }
        guard PrivateRowsPolicy.approvedApp(manifest, origin: boundary.origin,
            workspaceID: boundary.workspaceId, app: boundary.appNpub, fileID: fileID, channel: channel,
            revision: revision, digest: package.digest) != nil else { throw NSiteFailure.invalid }
        #endif
    }

    private func nsiteValid(_ site: PrivateSite, _ install: NSiteInstallation, generation: Int) -> Bool {
        generation == nsiteGeneration && site.scope == siteScope && selectedWorkspaceBoundary?.id == site.scope &&
            selectedWorkspace?.id.lowercased() == install.workspaceID && site.accessible(self) &&
            nsiteInstallation(fileID: install.fileID)?.sameRelease(install) == true
    }

    /// Wire a viewer into a tab. Privileged bridges (signer, network, dialogs, downloads)
    /// answer only through a registered tab whose installation is still valid, so the
    /// boundary is checked before the tab exists. Returns false if the viewer was discarded.
    @discardableResult
    private func present(_ host: PrivateSiteViewer, site: PrivateSite, install: NSiteInstallation, generation: Int, committed: Bool) -> Bool {
        guard nsiteValid(site, install, generation: generation), let store else {
            host.web.stopLoading()
            return false
        }
        // The local File row is watched while the page runs: archive, delete or a move
        // out of its channel closes the tab and denies further key requests at once.
        let source = LiveQuery<FileRecord?>(initial: nil)
        let workspaceID = install.workspaceID, fileID = install.fileID
        source.start(store: store, matches: { $0.table == .access || ($0.workspaceId?.lowercased() == workspaceID && $0.table == .files) }) {
            try await store.reader.file(workspaceId: workspaceID, id: fileID)
        }
        let tab = browser.register(host.web)
        tab.privateViewer = host
        tab.installationID = site.id
        tab.installationRevision = install.revision
        tab.installationDigest = install.sha256
        tab.localPermissionOrigin = site.permissionOrigin
        tab.installationLabel = "\(selectedWorkspace?.label ?? "") · \(selectedWorkspaceBoundary?.origin ?? "") · File \(site.fileID) · Revision \(install.revision)"
        tab.installationValid = { [weak self] in
            guard self?.nsiteValid(site, install, generation: generation) == true, source.error == nil else { return false }
            guard let row = source.value else { return true }
            return !Self.nsiteSourceBlocked(row, install)
        }
        host.closeForReload = { [weak browser, weak tab] in if let tab { browser?.close(tab) } }
        host.committed = { [weak browser, weak tab] in if let tab { browser?.documentCommitted(tab) } }
        #if os(iOS)
        host.browser = browser
        host.network.boundary = selectedWorkspaceBoundary
        host.network.installation = install
        host.visible = { [weak browser, weak tab] in
            guard let tab, let browser else { return false }
            return browser.presented && browser.selected === tab && tab.webView.window != nil
        }
        host.valid = { [weak tab] in tab?.closed == false && tab?.installationValid?() == true && tab?.privateViewer?.visible() == true }
        #else
        host.visible = { [weak browser, weak tab] in
            guard let tab, let browser else { return false }
            return browser.presented && browser.selected === tab && tab.webView.window?.isVisible == true
        }
        host.valid = { [weak tab] in tab?.closed == false && tab?.installationValid?() == true }
        #endif
        observePrivateTab(tab)
        browser.select(tab)
        browser.presented = true
        if committed {
            // The staged viewer committed before this tab began observing it.
            tab.url = host.web.url
            tab.title = host.web.title ?? ""
            browser.documentCommitted(tab)
        } else { host.start() }
        return !tab.closed
    }

    /// Close a private tab as soon as its installation stops being valid.
    private func observePrivateTab(_ tab: BrowserTab) {
        guard !tab.closed else { return }
        let valid = withObservationTracking {
            tab.installationValid?() == true
        } onChange: { [weak self, weak tab] in
            Task { @MainActor in if let tab { self?.observePrivateTab(tab) } }
        }
        if !valid { browser.close(tab) }
    }

    // MARK: Background update check and revocation

    private func noteLatest(_ install: NSiteInstallation, revision: Int, sha256: String) async {
        guard let updated = try? await nsiteStore().noteLatest(scope: install.scope, fileID: install.fileID,
                                                               revision: revision, sha256: sha256) else { return }
        replaceLocal(updated)
    }

    private func replaceLocal(_ install: NSiteInstallation) {
        var list = nsites.installs[install.scope] ?? []
        guard let i = list.firstIndex(where: { $0.fileID == install.fileID }), list[i] != install else { return }
        list[i] = install
        nsites.installs[install.scope] = list
        nsites.revision += 1
    }

    /// One coalesced metadata read per installation. Never blocks launch, never changes trusted bytes.
    func checkNSiteUpdate(_ install: NSiteInstallation, force: Bool = false, report: Bool = false) {
        let key = install.id
        guard !nsites.checking.contains(key) else { return }
        if !force, let last = nsites.checked[key], Date().timeIntervalSince(last) < 60 { return }
        guard let sync, let connection, let workspace = selectedWorkspace, workspace.id == install.workspaceID,
              siteScope == install.scope else { return }
        nsites.checking.insert(key)
        Task {
            defer { nsites.checking.remove(key) }
            do {
                let file = try await sync.readFileRecord(connection, workspace, fileId: install.fileID)
                nsites.checked[key] = Date()
                guard siteScope == install.scope else { return }
                if Self.nsiteSourceRemoved(file) {
                    revokeNSite(install)
                    return
                }
                // A moved, oversized or incomplete source is never offered as an update; the
                // last verified bytes stay installed (launch still checks the local row).
                let site = PrivateSite(installation: install)
                if site.accepts(file), !Self.nsiteSourceBlocked(file, install), let digest = file.sha256 {
                    await noteLatest(install, revision: file.rowVersion, sha256: digest)
                    if report, let current = nsiteInstallation(fileID: install.fileID) {
                        notice = current.updateAvailable.map { "\(install.name) revision \($0) is available." }
                            ?? "\(install.name) is up to date (revision \(current.revision))."
                    }
                } else if report {
                    notice = "\(install.name) has no installable update. The installed version is unchanged."
                }
            } catch TowerError.http(let status, _, _) where [403, 404, 410].contains(status) {
                guard siteScope == install.scope else { return }
                revokeNSite(install)
            } catch {
                // Offline or transient: keep the verified local copy.
                if report, siteScope == install.scope { notice = "Couldn’t check for updates. The installed version still works." }
            }
        }
    }

    /// Confirmed loss of the source File: close running pages and remove local bytes.
    func revokeNSite(_ install: NSiteInstallation) {
        let site = PrivateSite(installation: install)
        closePrivateSite(site)
        browser.forget(origin: site.permissionOrigin)
        Task {
            _ = try? await nsiteStore().uninstall(scope: install.scope, fileID: install.fileID)
            await loadNSites(install.scope)
            if siteScope == install.scope { notice = "\(install.name) was removed because its File is no longer available." }
        }
    }

    /// Explicit uninstall. The Apps card, File and other devices are unchanged.
    func uninstallNSite(_ site: PrivateSite) {
        guard site.scope == siteScope else { return }
        nsites.pendingCards.remove(site.scope + "/" + site.fileID.lowercased())
        nsiteOpening = nil
        nsiteRequest = nil
        closePrivateSite(site)
        browser.forget(origin: site.permissionOrigin)
        UserDefaults.standard.set(true, forKey: site.hiddenKey)
        Task {
            _ = try? await nsiteStore().uninstall(scope: site.scope, fileID: site.fileID)
            await loadNSites(site.scope)
        }
    }

    func removePrivateSite(_ site: PrivateSite) {
        guard site.scope == siteScope else { return }
        nsiteOpening = nil
        nsiteRequest = nil
        closePrivateSite(site)
        if site.link != nil && nsiteInstallation(fileID: site.fileID) == nil {
            UserDefaults.standard.set(true, forKey: site.hiddenKey)
            nsites.revision += 1
        } else { uninstallNSite(site) }
    }

    func openNSiteSource(_ install: NSiteInstallation) {
        guard selectedWorkspace?.id == install.workspaceID else { notice = "Open the original workspace to use this app."; return }
        push(.file(workspaceId: install.workspaceID, fileId: install.fileID), in: .toolbox)
    }

    // MARK: Review and trust

    /// Fetch the current File and fresh bytes, verify them and evaluate the update policy.
    func review(_ site: PrivateSite, cached: Bool = false, latest: Bool = false) async throws -> (PrivateSite, PrivatePackage, Data) {
        let result = try await reviewNSite(site, latest: latest)
        return (result.site, result.package, result.bytes)
    }

    func reviewNSite(_ site: PrivateSite, latest: Bool = false) async throws -> NSiteReview {
        guard site.accessible(self), let sync, let connection, let workspace = selectedWorkspace else { throw NSiteFailure.invalid }
        let generation = nsiteGeneration
        let file = try await sync.readFileRecord(connection, workspace, fileId: site.fileID)
        guard site.accessible(self), site.accepts(file), file.workspaceId == workspace.id,
              generation == nsiteGeneration else { throw NSiteFailure.invalid }
        try site.checkSource(file, latest: latest)
        let bytes = try await freshNSitePackage(sync, connection, workspace, file: file)
        let package = try await Task.detached { try PrivatePackage(bytes) }.value
        var verified = try site.verified(file, package: package)
        verified.versionID = PrivateSite.version(file)
        if let link = site.link, !latest, package.manifest.alias != link.alias || package.manifest.name != link.title {
            throw NSiteFailure.stale
        }
        try checkNetworkProfile(package, fileID: file.id, channel: file.channelId, revision: file.rowVersion)
        #if os(macOS)
        let publicApps = await publicSites.store.list(scope: site.scope)
        guard !publicApps.contains(where: { $0.alias == package.manifest.label }) else { throw NSiteUpdateRejection.aliasTaken }
        #endif
        await loadNSites(site.scope)
        let previous = nsiteInstallation(fileID: site.fileID)
        verified.installationNonce = previous?.installationNonce
        let decision = try await nsiteStore().evaluate(try verified.installation(workspaceID: workspace.id, sizeBytes: bytes.count))
        guard verified.accessible(self), !Task.isCancelled, generation == nsiteGeneration else { throw NSiteFailure.invalid }
        return NSiteReview(site: verified, package: package, bytes: bytes, decision: decision, previous: previous)
    }

    /// After consent: recheck the source, start the new viewer, wait for its document to
    /// commit, then atomically replace the installation and swap tabs. Any failure before
    /// the commit leaves the previous installation and its tab untouched.
    func trustNSite(_ review: NSiteReview, addCard: Bool) async throws {
        guard let sync, let connection, let workspace = selectedWorkspace else { throw NSiteFailure.invalid }
        let launch = UUID()
        nsiteOpening = launch
        defer { if nsiteOpening == launch { nsiteOpening = nil } }
        let generation = nsiteGeneration
        let reviewed = review.site
        func active() -> Bool {
            nsiteOpening == launch && generation == nsiteGeneration && !Task.isCancelled && reviewed.accessible(self)
        }
        let file = try await sync.readFileRecord(connection, workspace, fileId: reviewed.fileID)
        guard active(), reviewed.accepts(file), file.workspaceId == workspace.id, file.channelId == reviewed.channel,
              file.scopeId == reviewed.sourceScope, file.storageObjectId == reviewed.objectID,
              file.rowVersion == reviewed.revision, file.sha256 == reviewed.digest,
              PrivateSite.version(file) == reviewed.versionID, PrivateSite.author(file) == reviewed.versionAuthor else { throw NSiteFailure.stale }
        var site = reviewed
        site.link = nil
        let repair = review.decision == .repair && review.previous != nil
        if repair, let previous = review.previous {
            site.permissionNonce = previous.permissionNonce
            site.versionAuthor = previous.versionAuthor
        } else {
            site.installationNonce = UUID()
            let release = try site.installation(workspaceID: workspace.id, sizeBytes: review.bytes.count)
            if let previous = review.previous, release.canContinuePermissions(from: previous) {
                site.permissionNonce = previous.permissionNonce
            } else {
                site.permissionNonce = site.versionAuthor == nil ? nil : UUID()
            }
        }
        let candidate = try site.installation(workspaceID: workspace.id, sizeBytes: review.bytes.count)
        _ = try await nsiteStore().evaluate(candidate)
        // The staged viewer has no tab, so it cannot reach the signer, network or dialogs
        // until `present` has checked the boundary again.
        let host = try await PrivateSiteViewer(package: review.package, profile: site.profile) { self.browser.installSigner(in: $0) }
        do {
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                try await host.startAndWaitForCommit()
            } onCancel: {
                Task { @MainActor in host.cancelCommit() }
            }
            guard active() else { throw NSiteFailure.invalid }
            try await nsiteStore().commit(candidate, archive: review.bytes, replacing: review.previous)
        } catch {
            host.web.stopLoading()
            throw error
        }
        let old = browser.tabs.filter { $0.installationID == site.id }
        if !repair, let previous = review.previous {
            let prior = PrivateSite(installation: previous).permissionOrigin
            if prior == site.permissionOrigin { browser.broker?.endLaunch(prior) }
            else { browser.forget(origin: prior) }
        }
        UserDefaults.standard.removeObject(forKey: site.hiddenKey)
        if addCard { nsites.pendingCards.insert(candidate.id) }
        // Serialized: this read starts after the commit above.
        await loadNSites(site.scope)
        guard let installed = nsiteInstallation(fileID: site.fileID), installed.sameRelease(candidate),
              generation == nsiteGeneration, siteScope == site.scope else {
            // Revoked, uninstalled or the workspace changed meanwhile; the staged page never gets privileges.
            host.web.stopLoading()
            return
        }
        if present(host, site: PrivateSite(installation: installed), install: installed, generation: generation, committed: true) {
            for tab in old { browser.close(tab) }
        }
        refreshLinkDirectory(site.scope)
        if addCard { await addNSiteCard(installed) }
    }

    private func refreshLinkDirectory(_ scope: String) {
        if let entry = enabledWorkspaceEntries.first(where: { $0.id == scope }) {
            refreshPrivateSites(entry, replacePending: true)
        }
    }

    /// The canonical card is the source File. Consent with "Show in Apps" adds it once or
    /// restores a removed card. Until saved, the Apps view projects only these chosen cards.
    func addNSiteCard(_ install: NSiteInstallation) async {
        guard let sync, let connection, siteScope == install.scope,
              let card = try? NSiteAppCard.entry(workspaceID: install.workspaceID, fileID: install.fileID, name: install.name) else { return }
        let root = fixture?.directory ?? URL.applicationSupportDirectory
        do {
            let library = try await Task.detached { try PersonalAppStore(connection: connection, sync: sync, root: root) }.value
            let snapshot = try await library.cached()
            let next = try await library.addInstalled(card, replacing: snapshot)
            nsites.pendingCards.remove(install.id)
            if next != snapshot { nsites.libraryRevision += 1 }
        } catch {
            // The chosen card stays projected and the library saves it when its review settles.
        }
    }

    // MARK: Alias

    /// `https://<alias>/` opens only a verified installation in the active boundary.
    func resolveInstalledAlias(_ url: URL) {
        guard let scope = siteScope, let alias = NSiteAddress.alias(url) else { notice = NSiteAddress.recovery; return }
        Task {
            await ensureNSitesLoaded()
            guard siteScope == scope else { return }
            let matches = installedPrivateSites.filter { $0.manifest?.label == alias }
            guard matches.count == 1, let site = matches.first else {
                notice = "Install this private NSite from its File in this workspace."
                return
            }
            requestPrivateSite(site)
        }
    }
}

#if os(macOS)
extension AppModel {
    /// Move installations saved by earlier Mac builds into the file-backed store.
    /// Earlier keys are removed only after the exact bytes are stored and verified.
    fileprivate func migrateLegacyPrivateSites(_ scope: String, store: NSiteInstallStore) async {
        let defaults = UserDefaults.standard
        guard let workspace = selectedWorkspace, selectedWorkspaceBoundary?.id == scope else { return }
        var sites = (defaults.data(forKey: "PrivateApps." + scope).flatMap {
            try? JSONDecoder().decode([PrivateSite].self, from: $0)
        } ?? []).filter { $0.scope == scope && $0.manifest?.valid == true }
        if let file = defaults.string(forKey: "Muster." + scope), MusterRelease.matches(file),
           var old = PrivateSite(self, fileID: file), !sites.contains(where: { $0.id == old.id }) {
            old.manifest = .legacy
            old.digest = MusterRelease.digest
            old.revision = 1
            if let row = navigation.value.channels(in: .home).first(where: {
                SHA256Hex.of($0.scopeId + "|" + $0.id) == "996bda40ad1070d74af6ed6b067be433baadabcf65032cba9279f166aa5764a6"
            }) {
                old.channel = row.id
                old.sourceScope = row.scopeId
                sites.append(old)
            }
        }
        guard !sites.isEmpty else { return }
        var remaining = [PrivateSite]()
        for site in sites {
            do {
                guard let bytes = defaults.data(forKey: site.key) else { throw NSiteFailure.invalid }
                let package = try await Task.detached { try PrivatePackage(bytes) }.value
                guard package.digest == site.digest, package.manifest == site.manifest else { throw NSiteFailure.invalid }
                let install = try site.installation(workspaceID: workspace.id, sizeBytes: bytes.count)
                try await store.commit(install, archive: bytes)
                defaults.removeObject(forKey: site.key)
                if MusterRelease.matches(site.fileID) { defaults.removeObject(forKey: "Muster." + scope) }
            } catch { remaining.append(site) }
        }
        // Leave the original catalogue untouched unless an entry actually moved. The pinned Muster
        // entry is synthesized from its own key and is never written to the catalogue.
        guard remaining.count < sites.count else { return }
        let saved = remaining.filter { !MusterRelease.matches($0.fileID) || $0.objectID != nil }
        if saved.isEmpty { defaults.removeObject(forKey: "PrivateApps." + scope) }
        else if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: "PrivateApps." + scope) }
    }
}
#endif
