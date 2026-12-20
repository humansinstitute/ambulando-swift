import CryptoKit
import AmbulandoCore
import SwiftUI
import WebKit
import os

struct PrivateSite: Identifiable, Codable, Equatable, Sendable {
    let scope: String
    let fileID: String
    var manifest: SiteManifest?
    var revision: Int?
    var digest: String?
    var objectID: String?
    var channel: String?
    var sourceScope: String?
    var link: PrivateSiteLink?
    var versionID: String?
    var hiddenKey: String { "HiddenPrivateSite." + id }
    var installationNonce: UUID?
    var permissionOrigin: String {
        let version = WorkspaceBoundary.digest([id, installationNonce?.uuidString ?? "legacy",
                                                objectID ?? "", String(revision ?? 0), digest ?? ""])
        return "local://" + (manifest?.alias ?? "") + "/" + version
    }
    // The original profile seed is part of the installed storage contract.
    var id: String { WorkspaceBoundary.digest([scope, fileID, MusterRelease.matches(fileID) ? MusterRelease.digest : "private-v1"]) }
    var key: String { "PrivateSite." + id }
    var profile: UUID {
        let seed = MusterRelease.matches(fileID) && digest != MusterRelease.digest ? id + ".manifest" : id
        let bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    @MainActor func accessible(_ model: AppModel) -> Bool {
        guard model.siteScope == scope else { return false }
        #if DEBUG
        if model.fixture != nil, PrivateSiteFixture.enabled, model.selectedWorkspaceId == FixtureTower.studio {
            return model.navigation.value.channel(FixtureTower.generalChannel) != nil
        }
        #endif
        guard let channel else { return manifest == nil }
        guard let row = model.navigation.value.channel(channel) else { return false }
        return row.workspaceId == model.selectedWorkspaceId && (sourceScope == nil || sourceScope == row.scopeId)
    }

    @MainActor init?(_ model: AppModel, fileID: String) {
        guard UUID(uuidString: fileID) != nil, let scope = model.siteScope else { return nil }
        self.scope = scope
        self.fileID = fileID
    }

    func accepts(_ file: FileRecord) -> Bool {
        file.id == fileID && !file.archived && file.storageObjectId != nil &&
        file.rowVersion > 0 && (1...8_388_608).contains(file.sizeBytes ?? 0) && file.sha256?.count == 64 &&
        (try? JSONSerialization.jsonObject(with: file.raw) as? [String:Any]).map {
            ($0["deleted_at"] as? String) == nil && ($0["record_state"] as? String) != "deleted"
        } == true
    }

    static func version(_ file: FileRecord) -> String? {
        guard let row = try? JSONSerialization.jsonObject(with: file.raw) as? [String: Any],
              let value = row["current_version_id"] as? String ?? (row["current_version"] as? [String: Any])?["id"] as? String,
              UUID(uuidString: value) != nil else { return nil }
        return value.lowercased()
    }

    func checkSource(_ file: FileRecord, latest: Bool) throws {
        guard channel == nil || channel == file.channelId else { throw NSiteFailure.invalid }
        guard let link, !latest else { return }
        guard link.workspace_id == file.workspaceId, link.file_id == file.id,
              link.channel_id == file.channelId else { throw NSiteFailure.invalid }
        guard link.sha256 == file.sha256, link.revision == file.rowVersion,
              link.version_id == nil || link.version_id == Self.version(file) else { throw NSiteFailure.stale }
    }

    func verified(_ file: FileRecord, package: PrivatePackage) throws -> Self {
        guard accepts(file), file.sha256 == package.digest else { throw NSiteFailure.invalid }
        var copy = self
        copy.link = nil
        if manifest == nil || versionID != nil { copy.versionID = Self.version(file) }
        copy.manifest = package.manifest
        copy.revision = file.rowVersion
        copy.digest = package.digest
        copy.objectID = file.storageObjectId
        copy.channel = file.channelId
        copy.sourceScope = file.scopeId
        return copy
    }

    static func mentionKind(_ kind: String, id: String, label: String) -> String {
        kind == "file" && label.hasPrefix("Install ") && UUID(uuidString: id) != nil ? "private-site-install" : kind
    }
}

extension MusterRelease {
    static func matches(_ fileID: String) -> Bool {
        SHA256Hex.of(fileID) == "feba5bb4c1850d0a4fe7a1023218e75c864540254643bf62353819ad7320ece9"
    }
}

extension AppModel {
    func refreshPrivateSites(_ entry: EnabledWorkspaceEntry, replacePending: Bool = false) {
        guard isUnlocked, entry.enabled, let runtime = entry.runtime, runtime.writeActivity.isEnabled,
              currentSigner == entry.boundary.signerNpub else { return }
        let scope = entry.boundary.id
        let workspace = entry.boundary.workspaceId
        let sync = runtime.sync
        Task {
            await sync.refreshPrivateSiteLinks(replacePending: replacePending) { [weak self, weak entry] in
                guard let self, let entry, entry.enabled, self.isUnlocked,
                      entry.boundary.signerNpub == self.currentSigner else { return [] }
                return self.catalogue(scope).compactMap { site in
                    guard let manifest = site.manifest, let channel = site.channel,
                          let digest = site.digest, let revision = site.revision else { return nil }
                    return PrivateSiteLink(workspace: workspace, file: site.fileID, channel: channel,
                                           title: manifest.name, alias: manifest.alias, sha256: digest,
                                           revision: revision, version: site.versionID)
                }
            } receive: { [weak self, weak entry] links in
                guard let self, let entry, entry.enabled, self.isUnlocked,
                      entry.boundary.signerNpub == self.currentSigner else { return }
                if self.publicSites.linksByScope[scope] != links { self.publicSites.linksByScope[scope] = links }
            }
        }
    }

    var linkedPrivateSites: [PrivateSite] {
        _ = publicSites.revision
        guard let scope = siteScope, let links = publicSites.linksByScope[scope] else { return [] }
        var known = Set(catalogue(scope).map { $0.fileID.lowercased() })
        return links.compactMap { link in
            guard known.insert(link.file_id).inserted, var site = PrivateSite(self, fileID: link.file_id),
                  !UserDefaults.standard.bool(forKey: site.hiddenKey),
                  SiteManifest(version: 1, name: link.title, alias: link.alias, origins: []).valid else { return nil }
            site.channel = link.channel_id
            site.link = link
            return site.accessible(self) ? site : nil
        }
    }

    private func catalogue(_ scope: String) -> [PrivateSite] {
        let defaults = UserDefaults.standard
        var sites = (defaults.data(forKey: "PrivateApps." + scope).flatMap {
            try? JSONDecoder().decode([PrivateSite].self, from: $0)
        } ?? []).filter { $0.scope == scope && $0.manifest?.valid == true }
        if scope == siteScope, let file = defaults.string(forKey: "Muster." + scope), MusterRelease.matches(file),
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
        return sites
    }

    func privateAliasClaimed(_ alias: String, scope: String) -> Bool {
        if alias == SiteManifest.legacy.label, UserDefaults.standard.string(forKey: "Muster." + scope) != nil { return true }
        return catalogue(scope).contains { $0.manifest?.label == alias }
    }

    var installedPrivateSites: [PrivateSite] {
        _ = publicSites.revision
        guard let scope = siteScope else { return [] }
        return catalogue(scope).filter { $0.accessible(self) }
    }

    private func save(_ site: PrivateSite, zip: Data?) throws {
        let existing = catalogue(site.scope)
        var sites = existing.filter { $0.id != site.id }
        if let zip {
            if let label = site.manifest?.label, privateAliasClaimed(label, scope: site.scope),
               !catalogue(site.scope).contains(where: { $0.id == site.id && $0.manifest?.label == label }) {
                throw NSiteFailure.invalid
            }
            guard !sites.contains(where: { $0.manifest?.alias == site.manifest?.alias }) else { throw NSiteFailure.invalid }
            sites.append(site)
            UserDefaults.standard.set(zip, forKey: site.key)
        } else {
            UserDefaults.standard.removeObject(forKey: site.key)
        }
        UserDefaults.standard.set(try JSONEncoder().encode(sites), forKey: "PrivateApps." + site.scope)
        if MusterRelease.matches(site.fileID) { UserDefaults.standard.removeObject(forKey: "Muster." + site.scope) }
        if let old = existing.first(where: { $0.id == site.id }) {
            browser.forget(origin: old.permissionOrigin)
        }
        let defaults = UserDefaults.standard
        if zip == nil { defaults.set(true, forKey: site.hiddenKey) }
        else {
            defaults.removeObject(forKey: site.hiddenKey)
            if let entry = enabledWorkspaceEntries.first(where: { $0.id == site.scope }) {
                refreshPrivateSites(entry, replacePending: true)
            }
        }
        publicSites.revision += 1
    }

    func removePrivateSite(_ site: PrivateSite) {
        guard site.scope == siteScope else { return }
        publicSites.openingPrivateSite = nil
        publicSites.privateRequest = nil
        closePrivateSite(site)
        if site.link != nil {
            UserDefaults.standard.set(true, forKey: site.hiddenKey)
            publicSites.revision += 1
        } else { try? save(site, zip: nil) }
    }

    fileprivate func review(_ site: PrivateSite, cached: Bool, latest: Bool = false) async throws -> (PrivateSite, PrivatePackage, Data) {
        guard site.accessible(self), let sync, let connection, let workspace = selectedWorkspace else { throw NSiteFailure.invalid }
        let file = try await sync.readFileRecord(connection, workspace, fileId: site.fileID)
        guard site.accessible(self), site.accepts(file), file.workspaceId == workspace.id else { throw NSiteFailure.invalid }
        try site.checkSource(file, latest: latest)
        let url = cached ? nil : try await fileForExport(file, in: workspace)
        let (package, data) = try await Task.detached {
            let bytes: Data
            if let url {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                bytes = try handle.read(upToCount: 8_388_609) ?? Data()
            } else {
                guard let value = UserDefaults.standard.data(forKey: site.key) else { throw NSiteFailure.invalid }
                bytes = value
            }
            guard bytes.count == file.sizeBytes else { throw NSiteFailure.invalid }
            return (try PrivatePackage(bytes), bytes)
        }.value
        var verified = try site.verified(file, package: package)
        if !cached { verified.versionID = PrivateSite.version(file) }
        if let link = site.link, !latest, package.manifest.alias != link.alias || package.manifest.name != link.title {
            throw NSiteFailure.stale
        }
        if !cached {
            let publicApps = await publicSites.store.list(scope: site.scope)
            guard !publicApps.contains(where: { $0.alias == package.manifest.label }) else { throw NSiteFailure.invalid }
        }
        guard verified.accessible(self), !Task.isCancelled else { throw NSiteFailure.invalid }
        return (verified, package, data)
    }

    func requestPrivateSite(_ site: PrivateSite) {
        guard let installed = installedPrivateSites.first(where: { $0.id == site.id }) else {
            publicSites.privateRequest = linkedPrivateSites.first(where: { $0.id == site.id }) ?? site
            return
        }
        guard publicSites.openingPrivateSite == nil else { return }
        let generation = publicSites.generation
        let launch = UUID()
        publicSites.openingPrivateSite = launch
        Task {
            defer { if publicSites.openingPrivateSite == launch { publicSites.openingPrivateSite = nil } }
            do {
                let (verified, package, bytes) = try await review(installed, cached: true)
                if installed.objectID == nil {
                    // Migrate the original pinned installation only after a new File read.
                    var previous = installed
                    previous.objectID = verified.objectID
                    guard previous == verified, publicSites.openingPrivateSite == launch,
                          installedPrivateSites.contains(installed) else { throw NSiteFailure.invalid }
                    try save(verified, zip: bytes)
                } else if verified != installed { throw NSiteFailure.stale }
                try await launchPrivateSite(verified, package, nil, launch)
            } catch {
                privateSiteLaunchFailed(installed, generation: generation, launch: launch)
            }
        }
    }

    fileprivate func privateSiteLaunchFailed(_ site: PrivateSite, generation: Int, launch: UUID) {
        guard publicSites.openingPrivateSite == launch, generation == publicSites.generation, site.scope == siteScope else { return }
        closePrivateSite(site)
        publicSites.privateRequest = site
    }

    func closePrivateSite(_ site: PrivateSite) {
        for tab in browser.tabs where tab.installationID == site.id { browser.close(tab) }
    }

    fileprivate func launchPrivateSite(_ site: PrivateSite, _ package: PrivatePackage, _ zip: Data?, _ launch: UUID) async throws {
        let generation = publicSites.generation
        func active() -> Bool {
            publicSites.openingPrivateSite == launch && !Task.isCancelled && site.accessible(self) &&
                generation == publicSites.generation && (zip != nil || installedPrivateSites.contains(site))
        }
        guard active() else { throw NSiteFailure.invalid }
        if zip == nil, let existing = browser.tabs.first(where: { $0.installationID == site.id }) {
            browser.select(existing)
            browser.presented = true
            return
        }
        let host = try await PrivateSiteViewer(package: package, profile: site.profile) { controller in
            self.browser.installSigner(in: controller)
        }
        guard active() else { throw NSiteFailure.invalid }
        var site = site
        if let zip {
            site.installationNonce = UUID()
            try save(site, zip: zip)
            closePrivateSite(site)
        }
        let tab = browser.register(host.web)
        tab.privateViewer = host
        tab.installationID = site.id
        tab.localPermissionOrigin = site.permissionOrigin
        tab.installationLabel = "\(selectedWorkspace?.label ?? "") · \(selectedWorkspaceBoundary?.origin ?? "") · File \(site.fileID) · Revision \(site.revision ?? 0)"
        tab.installationValid = { [weak self] in
            self?.publicSites.generation == generation && self?.installedPrivateSites.contains(site) == true
        }
        host.valid = { [weak tab] in tab?.closed == false && tab?.installationValid?() == true }
        host.visible = { [weak browser, weak tab] in
            guard let tab, let browser else { return false }
            return browser.presented && browser.selected === tab && tab.webView.window?.isVisible == true
        }
        host.committed = { [weak browser, weak tab] in
            if let tab { browser?.documentCommitted(tab) }
        }
        browser.select(tab)
        host.start()
        browser.presented = true
    }
}

struct PrivateSiteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let site: PrivateSite
    @State private var reviewed: PrivateSite?
    @State private var changed = false
    @State private var latest = false
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(reviewed?.manifest?.name ?? "Private NSite").font(.title)
                Spacer()
                Button("Close") { dismiss() }.accessibilityIdentifier("apps.private.close").keyboardShortcut(.cancelAction)
            }
            if changed {
                Text("This File differs from the app added on your other device. Review the current version before installing.")
                Button("Review latest version") { changed = false; latest = true; reviewed = nil; attempt += 1 }
                    .accessibilityIdentifier("apps.private.latest")
            } else if failed {
                Text("Couldn’t verify this package. Check File access, package format, alias conflicts and your connection.")
                Button("Retry") { reviewed = nil; failed = false; attempt += 1 }
            } else if let verified = reviewed, let manifest = verified.manifest {
                Text(site.manifest == nil ? "Trust and install \(manifest.alias) in Apps?" : "Trust and update \(manifest.alias) in Apps?").font(.headline)
                Text("This app runs JavaScript and can read its saved data and files you choose. It can request signatures, your public key and self-encryption or decryption. Only install software you trust.")
                if manifest.origins.isEmpty { Text("Network access blocked") }
                else {
                    Text("Allow sending data to these HTTPS origins").bold()
                    ScrollView {
                        Text(manifest.origins.joined(separator: "\n"))
                            .font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 110)
                }
                Text("Server \(model.selectedWorkspaceBoundary?.origin ?? "")\nWorkspace \(model.selectedWorkspace?.label ?? "")\nAccount \(model.currentSigner ?? "")\nFile \(site.fileID) · Revision \(verified.revision ?? 0)\nSHA-256 \(verified.digest ?? "")")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Button(site.manifest == nil ? "Trust and install" : "Trust and update") { attempt += 1 }.disabled(model.publicSites.openingPrivateSite != nil)
                    .accessibilityIdentifier("apps.private.install")
            } else { ProgressView("Verifying File…") }
        }
        .padding(20).frame(width: 560)
        .onChange(of: site.accessible(model)) { _, allowed in if !allowed { dismiss() } }
        .task(id: attempt) {
            let launch = UUID()
            model.publicSites.openingPrivateSite = launch
            defer { if model.publicSites.openingPrivateSite == launch { model.publicSites.openingPrivateSite = nil } }
            do {
                let (verified, package, zip) = try await model.review(site, cached: false, latest: latest)
                guard model.publicSites.openingPrivateSite == launch else { return }
                guard let reviewed else { self.reviewed = verified; return }
                guard verified == reviewed else { throw NSiteFailure.stale }
                try await model.launchPrivateSite(verified, package, zip, launch)
                dismiss()
            } catch NSiteFailure.stale where site.link != nil && !latest {
                if !Task.isCancelled { changed = true }
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

#if DEBUG && AMBULANDO_TEST
import os
/// No network fallback. Verify the real WebKit request before returning synthetic rows.
@MainActor final class DisposableDeployment {
    private var registered = false
    private var policy = false
    private(set) var count = 0
    private(set) var queried = false

    func reply(_ url: String, _ method: String, _ headers: [String:String], _ data: Data) -> (Any?, String?)? {
        guard let path = URL(string: url)?.pathComponents,
              let workspace = path.firstIndex(of: "workspaces"), workspace + 1 < path.count,
              let auth = headers["authorization"], auth.hasPrefix("Nostr "),
              let bytes = Data(base64Encoded: String(auth.dropFirst(6))),
              let event = try? JSONDecoder().decode(NostrEvent.self, from: bytes),
              event.kind == 27235, SignatureVerifier.verify(event),
              event.tags.contains(["u", url]), event.tags.contains(["method", method]),
              data.isEmpty || event.tags.contains(["payload", SHA256Hex.of(data)]),
              let actor = NostrKeys.npub(publicKeyHex: event.pubkey) else { return nil }
        let identity = ["workspace_id":path[workspace+1], "app_npub": headers["x-flightdeck-pg-app-npub"] ?? ""]
        var status = 200
        let body: [String:Any]
        switch path.last {
        case "me":
            body = ["identity":identity, "actor":["npub":actor], "permissions":["workspace.manage"]]
        case "registration":
            guard let apps = path.firstIndex(of: "apps"), apps + 1 < path.count else { return nil }
            if !data.isEmpty { registered = true }
            let registration: [String:Any] = ["installed":registered, "app_npub":path[apps+1],
                "enabled":true, "app_name":"Tracker", "capabilities":["app_rows.private_only"]]
            body = ["identity":identity, "registration":registration]
        case "status" where !policy:
            status = 404
            body = ["code":"policy_not_found"]
        case "status": body = ["version":1, "available":true, "append_only":false]
        case "policy" where registered:
            policy = true
            body = ["version":1]
        case "query" where policy && method == "POST":
            queried = true
            body = ["version":1, "has_more":false, "rows":[]]
        default: return nil
        }
        count += 1
        guard let result = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return (["status":status, "headers":["content-type":"application/json"], "data":result.base64EncodedString()], nil)
    }
}
#endif

#if DEBUG
enum PrivateSiteFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-AmbulandoMacPrivateSiteCheck") }
    static func data(_ key: String) throws -> Data {
        guard let path = ProcessInfo.processInfo.environment[key] else { throw NSiteFailure.invalid }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }
    static func record() throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: data("AMBULANDO_SITE_ROW")) as? [String: Any],
              let row = result["file"] as? [String: Any] else { throw NSiteFailure.invalid }
        if updated.withLock({ $0 }), let revision = row["row_version"] as? Int {
            var next = row
            next["row_version"] = revision + 1
            return next
        }
        return row
    }
    static let missingRegistration = OSAllocatedUnfairLock(initialState: localInstall)
    static let updated = OSAllocatedUnfairLock(initialState: false)
    static let staleLink = ProcessInfo.processInfo.arguments.contains("-CheckStalePrivateLink")
    static let links = staleLink || ProcessInfo.processInfo.arguments.contains("-CheckPrivateLinks")
    static let localInstall = ProcessInfo.processInfo.arguments.contains("-CheckPrivateCreate")
    static let denyFile = OSAllocatedUnfairLock(initialState: false)
    static let downloads = OSAllocatedUnfairLock(initialState: 0)
    static let created = OSAllocatedUnfairLock(initialState: Set<String>())

    static func handle(_ request: URLRequest) throws -> (Int, Any)? {
        guard enabled, let url = request.url else { return nil }
        let path = url.path
        let collection = "ambulando_nsite_installs_v1"
        if links || localInstall, path == "/api/v4/flightdeck-pg/workspaces/\(FixtureTower.studio)/apps/\(FixtureTower.appNpub)/db/\(collection)/rows" {
            guard request.value(forHTTPHeaderField: "Authorization") != nil,
                  request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub") == FixtureTower.appNpub else { throw NSiteFailure.invalid }
            if missingRegistration.withLock({ $0 }) { return (404, ["code": "app_not_found"]) }
            if request.httpMethod == "POST" {
                guard let body = request.httpBody,
                      let row = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let owner = row["owner_npub"] as? String, row["visibility"] as? String == "private",
                      let data = row["data"] as? [String: Any], let file = data["file_id"] as? String,
                      row["row_id"] as? String == SHA256Hex.of(owner + "-" + FixtureTower.studio + "-" + file),
                      Set(row.keys) == ["row_id", "owner_npub", "visibility", "data"],
                      Set(data.keys).subtracting(["version_id"]) == ["schema", "workspace_id", "file_id", "channel_id", "title", "alias", "revision", "sha256"],
                      data["schema"] as? Int == 1, data["workspace_id"] as? String == FixtureTower.studio else { throw NSiteFailure.invalid }
                if localInstall {
                    let source = try FileRecord(raw: JSONSerialization.data(withJSONObject: record()))
                    guard file == source.id, data["channel_id"] as? String == source.channelId,
                          data["version_id"] as? String == PrivateSite.version(source),
                          data["sha256"] as? String == source.sha256, data["revision"] as? Int == source.rowVersion,
                          data["title"] as? String == "Tracker", data["alias"] as? String == "tracker.ambulando" else {
                        throw NSiteFailure.invalid
                    }
                    created.withLock { _ = $0.insert(file) }
                    return (201, ["row": row])
                }
                created.withLock { _ = $0.insert(file) }
                return (409, ["code": "row_conflict"])
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard request.httpMethod == "GET", query.contains(URLQueryItem(name: "visibility", value: "private")),
                  let owner = query.first(where: { $0.name == "owner_npub" })?.value else { throw NSiteFailure.invalid }
            let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: record()))
            guard let digest = file.sha256, let version = PrivateSite.version(file) else { throw NSiteFailure.invalid }
            let data: [String: Any] = ["schema": 1, "workspace_id": FixtureTower.studio, "channel_id": file.channelId,
                "file_id": file.id, "title": "Tracker", "alias": "tracker.ambulando", "revision": staleLink ? file.rowVersion - 1 : file.rowVersion,
                "sha256": staleLink ? String(repeating: "1", count: 64) : digest,
                "version_id": staleLink ? FixtureTower.generalChannel : version]
            let row: [String: Any] = ["app_npub": FixtureTower.appNpub, "collection": collection, "visibility": "private",
                "owner_npub": owner, "row_id": SHA256Hex.of(owner + "-" + FixtureTower.studio + "-" + file.id), "data": data]
            var invalid = row
            invalid["owner_npub"] = FixtureTower.rick
            var wrong = data
            wrong["sha256"] = "bad"
            invalid["data"] = wrong
            return (200, ["workspace_id": FixtureTower.studio, "app_npub": FixtureTower.appNpub,
                          "collection": collection, "rows": localInstall ? [] : [invalid, row, row]])
        }
        guard path.contains("/files/") else { return nil }
        var row = try record()
        guard let id = row["id"] as? String, path.hasSuffix("/files/" + id) || path.hasSuffix("/files/" + id + "/object") else { return nil }
        if denyFile.withLock({ $0 }) { return (403, ["code": "access_denied"]) }
        row["workspace_id"] = FixtureTower.studio
        if path.hasSuffix("/object") {
            downloads.withLock { $0 += 1 }
            return (200, ["file": row, "object": ["object_id": row["storage_object_id"] as? String ?? "", "encoding": "base64", "base64_data": try data("AMBULANDO_SITE_ZIP").base64EncodedString()]])
        }
        return (200, ["file": row])
    }
}

extension MacThreadRegression {
    static func privateSiteCheck(_ window: NSWindow, model: AppModel) async throws {
        let row = try PrivateSiteFixture.record()
        guard let id = row["id"] as? String, model.fixture != nil, let connection = model.connection,
              let site = PrivateSite(model, fileID: id) else { throw Failure(description: "isolated private site context") }
        if let fixture = model.fixture { print("PRIVATE_FIXTURE_DIRECTORY \(fixture.directory.path)") }
        let package = try PrivatePackage(PrivateSiteFixture.data("AMBULANDO_SITE_ZIP"))
        var installation = site
        installation.digest = package.digest
        if MusterRelease.matches(id) {
            var changed = installation
            changed.digest = "changed"
            try require(changed.profile != installation.profile, "legacy profile isolated")
        }
        let stale = UUID()
        model.publicSites.openingPrivateSite = stale
        model.removePrivateSite(site)
        try require(model.publicSites.openingPrivateSite == nil, "remove invalidates launch")
        defer {
            model.removePrivateSite(site)
            UserDefaults.standard.removeObject(forKey: site.hiddenKey)
        }
        if PrivateSiteFixture.links {
            UserDefaults.standard.removeObject(forKey: site.hiddenKey)
            model.publicSites.revision += 1
            for _ in 0..<100 where model.linkedPrivateSites.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            guard model.linkedPrivateSites.count == 1, let link = model.linkedPrivateSites.first, link.id == site.id else {
                throw Failure(description: "startup link discovery")
            }
            try require(PrivateSiteFixture.downloads.withLock { $0 } == 0 && model.installedPrivateSites.isEmpty, "no startup download or consent")
            PrivateSiteFixture.denyFile.withLock { $0 = true }
            do {
                _ = try await model.review(link, cached: false)
                throw Failure(description: "denied File opened")
            } catch TowerError.http(403, _, _) {}
            PrivateSiteFixture.denyFile.withLock { $0 = false }
            try require(PrivateSiteFixture.downloads.withLock { $0 } == 0, "no bytes on revoked File")
            var changed = row
            changed["workspace_id"] = FixtureTower.studio
            changed["current_version"] = ["sha256_hex": String(repeating: "0", count: 64)]
            let source = try FileRecord(raw: JSONSerialization.data(withJSONObject: changed))
            do { try link.checkSource(source, latest: false); throw Failure(description: "changed digest accepted") }
            catch NSiteFailure.stale {}
            try link.checkSource(source, latest: true)
            changed["channel_id"] = UUID().uuidString.lowercased()
            let moved = try FileRecord(raw: JSONSerialization.data(withJSONObject: changed))
            do { try link.checkSource(moved, latest: true); throw Failure(description: "moved source accepted") }
            catch NSiteFailure.invalid {}
            model.removePrivateSite(link)
            try require(model.linkedPrivateSites.isEmpty, "hide remote link")
            UserDefaults.standard.removeObject(forKey: site.hiddenKey)
            model.publicSites.revision += 1
        }
        try await exercisePrivateSite(window, model: model, connection: connection, site: site, staleLaunch: stale)
        for retry in 0...10 {
            do { try await WKWebsiteDataStore.remove(forIdentifier: installation.profile); break }
            catch { if retry == 10 { throw error }; await settle() }
        }
        print("PRIVATE_SITE_PASS rendered thread dispatch, normal Files, consent, revision, installation, resize, signing denial and approval, Apps, alias, link, lock and removal")
    }

    private static func exercisePrivateSite(_ window: NSWindow, model: AppModel, connection: ConnectionRecord, site: PrivateSite, staleLaunch: UUID) async throws {
        let row = try PrivateSiteFixture.record()
        let id = site.fileID
        let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: row))
        try require(site.accepts(file), "approved metadata")
        let package = try PrivatePackage(PrivateSiteFixture.data("AMBULANDO_SITE_ZIP"))
        let manifest = package.manifest
        let original = try site.verified(file, package: package)
        var stale = row
        stale["row_version"] = file.rowVersion + 1
        let changed = try FileRecord(raw: JSONSerialization.data(withJSONObject: stale))
        let replacement = try site.verified(changed, package: package)
        try require(replacement != original, "revision rejection")
        func rendered(_ label: String, _ file: String) throws -> (kind: String, id: String) {
            let token = "@[\(label)](mention:file:\(file))"
            guard let link = InlineText.attributed(MarkdownBlocks.inline(token)).runs.compactMap({ $0.link })
                .compactMap(RichLinks.mentionTarget).first else { throw Failure(description: "rendered File link") }
            return link
        }
        let ordinary = try rendered("Tracker — revision 3", id)
        let unrelated = try rendered("Install " + manifest.name, FixtureTower.generalChannel)
        try require(ordinary.kind == "file" && unrelated.kind == "private-site-install", "ordinary File routing")
        let link = try rendered("Install " + manifest.name, id)
        let target = ChatTarget(connectionId: connection.id, workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel)
        let state = MacThreadArtefacts()
        if PrivateSiteFixture.links {
            model.sidebarOpen = true
            await settle()
            try press(window, "sidebar.apps")
            await settle()
            try await waitFor(window, "apps.private.download." + id, "download card")
            try press(window, "apps.private.download." + id)
        } else if PrivateSiteFixture.localInstall {
            guard let store = model.store else { throw NSiteFailure.invalid }
            var local = row
            local["workspace_id"] = FixtureTower.studio
            let source = try FileRecord(raw: JSONSerialization.data(withJSONObject: local))
            _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [source])
            model.focusThread(ThreadFocus(workspaceId: FixtureTower.studio, channelId: FixtureTower.generalChannel,
                                          threadId: FixtureTower.threadReview))
            for _ in 0..<50 where MacThreadArtefacts.testingState == nil { await settle() }
            guard let mounted = MacThreadArtefacts.testingState else { throw Failure(description: "mounted thread") }
            mounted.followMacMention(ordinary.kind, id: id, target: target, model: model,
                                     open: OpenMentionAction { model.openRecord(kind: $0, id: $1) })
            try await waitFor(window, "file.reviewNSite", "chat File preview")
            try require(mounted.tabs.first?.isPreview == true && find(window, "file.download") != nil &&
                        PrivateSiteFixture.downloads.withLock { $0 } == 0, "ordinary ZIP preview before consent")
            try press(window, "file.reviewNSite")
        } else {
            state.followMacMention(link.kind, id: link.id, target: target, model: model, open: OpenMentionAction { model.openRecord(kind: $0, id: $1) })
        }
        await settle()
        guard let sheet = window.attachedSheet, state.tabs.isEmpty else { throw Failure(description: "native trust sheet") }
        try require(model.installedPrivateSites.isEmpty, "no automatic trust")
        if PrivateSiteFixture.staleLink {
            try await waitFor(sheet, "apps.private.latest", "stale phone version")
            try require(PrivateSiteFixture.downloads.withLock { $0 } == 0, "stale row fetched no package")
            try press(sheet, "apps.private.latest")
        }
        try await waitFor(sheet, "apps.private.install", "package verification")
        try press(sheet, "apps.private.install")
        for _ in 0..<100 where model.installedPrivateSites.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        try require(model.installedPrivateSites.first?.id == site.id && model.installedPrivateSites.first?.revision == file.rowVersion, "installed verified package")
        let browser = model.browser
        await settle()
        if PrivateSiteFixture.localInstall {
            let previous = model.installedPrivateSites.first
            browser.presented = false
            await settle()
            PrivateSiteFixture.updated.withLock { $0 = true }
            try press(window, "file.reviewNSite")
            await settle()
            guard let update = window.attachedSheet else { throw Failure(description: "update sheet") }
            try await waitFor(update, "apps.private.install", "review latest File revision")
            try require(model.installedPrivateSites.first == previous, "review leaves current installation intact")
            try press(update, "apps.private.install")
            for _ in 0..<100 where model.installedPrivateSites.first == previous { try await Task.sleep(for: .milliseconds(100)) }
            guard let next = model.installedPrivateSites.first, next.revision == file.rowVersion + 1,
                  next.permissionOrigin != previous?.permissionOrigin else { throw Failure(description: "trusted update") }
            await settle()
            print("PRIVATE_PREVIEW_PASS ordinary File preview, explicit install and update with fresh permissions")
        }
        guard let tab = browser.selected, tab.installationID == site.id else { throw Failure(description: "install tab") }
        guard let trusted = model.installedPrivateSites.first, trusted.installationNonce != nil,
              trusted.permissionOrigin == tab.localPermissionOrigin else { throw Failure(description: "installation binding") }
        var variant = trusted
        variant.installationNonce = UUID()
        try require(variant.permissionOrigin != trusted.permissionOrigin, "reinstall isolation")
        variant = trusted
        variant.revision = (trusted.revision ?? 0) + 1
        try require(variant.permissionOrigin != trusted.permissionOrigin, "revision isolation")
        variant = trusted
        variant.digest = "variant"
        try require(variant.permissionOrigin != trusted.permissionOrigin, "package isolation")
        model.requestPrivateSite(site)
        let pending = model.publicSites.openingPrivateSite
        model.requestPrivateSite(site)
        try require(pending != nil && pending == model.publicSites.openingPrivateSite, "coalesced reopen")
        model.privateSiteLaunchFailed(site, generation: model.publicSites.generation, launch: staleLaunch)
        try require(!tab.closed && browser.selected === tab, "stale failure leaves new installation open")
        let web = tab.webView
        for _ in 0..<80 where web.title == nil || web.window == nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let popup = web.window, popup !== window, popup.isVisible, window.attachedSheet == nil,
              web.title?.isEmpty == false else { throw Failure(description: "private browser window") }
        popup.setContentSize(NSSize(width: 740, height: 530))
        await settle()
        let width = web.bounds.width
        popup.setContentSize(NSSize(width: 1080, height: 720))
        await settle()
        try require(width > 650 && web.bounds.width > width + 200 && web.bounds.height > 550, "responsive browser")
        for answer in [false, true] {
            _ = try await web.evaluateJavaScript("window.confirmed = null; setTimeout(()=>window.confirmed=confirm('Test action?'),0); true")
            for _ in 0..<80 where popup.attachedSheet == nil { try await Task.sleep(for: .milliseconds(50)) }
            guard let dialog = popup.attachedSheet, containsText(dialog, manifest.alias) else {
                throw Failure(description: "alias-labelled confirmation")
            }
            popup.endSheet(dialog, returnCode: answer ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            await settle()
            let value = try await web.evaluateJavaScript("window.confirmed") as? Bool
            try require(value == answer, "confirmation response")
        }
        for allow in [false, true, false] {
            _ = try await web.evaluateJavaScript("""
            window.result = null;
            window.nostr.signEvent({kind:1, tags:Array.from({length:21}, (_, i) => [String(i), 't'.repeat(121)+'tag-end-'+i]), content:'x'.repeat(4001)+'content-end'})
                .then(e => window.result = JSON.stringify(e)).catch(() => window.result = 'denied'); true
            """)
            for _ in 0..<60 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
            guard let prompt = browser.prompt, prompt.context.origin == tab.localPermissionOrigin else {
                throw Failure(description: "local consent prompt")
            }
            await settle()
            guard let approval = popup.attachedSheet, find(approval, "nostr.alwaysAllow") == nil else {
                throw Failure(description: "one-time approval sheet")
            }
            try require(containsText(approval, "content-end") && containsText(approval, "tag-end-20"),
                        "approval includes full content and final tag")
            try press(approval, allow ? "nostr.allow" : "nostr.deny")
            await settle()
            var result = ""
            for _ in 0..<80 {
                if let response = try await web.evaluateJavaScript("window.result") as? String {
                    result = response
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try require(!result.isEmpty, "private site approval response")
            if allow {
                let event = try JSONDecoder().decode(NostrEvent.self, from: Data(result.utf8))
                try require(SignatureVerifier.verify(event) && event.content.count == 4012 &&
                            event.tags.count == 21 && event.tags.last?.last?.count == 131, "approved full event")
            } else { try require(result == "denied", "denied signature") }
        }
        if let api = manifest.origins.first {
            // Exercise the browser provider without submitting a signed request.
            let denied = try await web.callAsyncJavaScript("""
                try { await nostr.signEvent({kind:27235,content:'',tags:[['u','https://invalid.invalid/'],['method','GET']]}); return false }
                catch { return true }
                """, arguments: [:], contentWorld: .page)
            try require(denied as? Bool == true, "undeclared NIP-98 target")
            _ = try await web.callAsyncJavaScript("""
                window.probe = null;
                (async () => {
                  const pub = await nostr.getPublicKey();
                  const events = [];
                  for (const method of Array.from({length:50}, (_,i) => i%2 ? 'POST' : 'GET')) {
                    const tags = [['u',api+'/probe'],['method',method]];
                    if (method === 'POST') tags.push(['payload','0'.repeat(64)]);
                    events.push(await nostr.signEvent({kind:27235,content:'',tags}));
                  }
                  const sealed = await nostr.nip44.encrypt(pub,'private test');
                  if (await nostr.nip44.decrypt(pub,sealed) !== 'private test') throw Error();
                  try { await nostr.nip44.encrypt('1'.repeat(64),'test') } catch {
                    window.probe = JSON.stringify(events); return;
                  }
                  throw Error();
                })().catch(() => window.probe = 'failed');
                """, arguments: ["api":api], contentWorld: .page)
            for index in 0..<3 {
                for _ in 0..<100 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
                guard let prompt = browser.prompt, prompt.context.origin == tab.localPermissionOrigin else {
                    throw Failure(description: "missing local signing prompt")
                }
                await settle()
                guard let approval = popup.attachedSheet else { throw Failure(description: "missing sheet") }
                try press(approval, ["nostr.allow", "nostr.allowType", "nostr.allowHour"][index])
                await settle()
            }
            for _ in 0..<100 {
                if try await web.evaluateJavaScript("typeof window.probe === 'string'") as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let result = try await web.evaluateJavaScript("window.probe") as? String ?? ""
            let events = try JSONDecoder().decode([NostrEvent].self, from: Data(result.utf8))
            try require(events.count == 50 && events.allSatisfy { $0.kind == 27235 && SignatureVerifier.verify($0) }, "NIP-98 signatures")
            try require(browser.permissions(origin: tab.localPermissionOrigin).count == 1 && !browser.keyWindows.isEmpty, "type and hour")
            let blocked = try await web.callAsyncJavaScript("""
                try { await nostr.signEvent({kind:27235,tags:[['u','https://invalid.invalid/']]}); return false }
                catch { return true }
                """, arguments: [:], contentWorld: .page)
            try require(blocked as? Bool == true, "hour cannot bypass destination")
            try press(popup, "nostr.revokeAll")
            await settle()
            try require(browser.permissions(origin: tab.localPermissionOrigin).isEmpty && browser.keyWindows.isEmpty, "revoke both")
            for choice in ["nostr.allowDay", "nostr.allowWeek"] {
                _ = try await web.evaluateJavaScript("window.nostr.getPublicKey().catch(() => {}); true")
                for _ in 0..<100 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
                await settle()
                guard let sheet = popup.attachedSheet else { throw Failure(description: "missing duration sheet") }
                try press(sheet, choice)
                await settle()
                try require(find(popup, "nostr.remaining") != nil, "visible remaining time")
                try press(popup, "nostr.revokeAll")
                await settle()
                try require(browser.keyWindows.isEmpty, "timed approval revoked")
            }
            print("PRIVATE_CRYPTO_PASS 50 GET/POST signatures with one kind prompt, self-only NIP-44, destination and revoke")
            #if AMBULANDO_TEST
            if ProcessInfo.processInfo.arguments.contains("-CheckSchemaDeployment"),
               let deployment = tab.privateViewer?.network.deployment {
                var prompts = 0
                for _ in 0..<200 where !deployment.queried {
                    _ = try await web.evaluateJavaScript("""
                        if (!window.started && document.querySelector('#open')?.onclick) {
                          window.started=true; document.querySelector('#open').click()
                        }
                        if (!window.deployed && document.querySelector('#setup button')) {
                          window.deployed=true; document.querySelector('#setup button').click()
                        }
                        true
                        """)
                    if let prompt = browser.prompt {
                        prompts += 1
                        browser.answer(prompt, .allowAll(.hour))
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try require(deployment.queried && prompts == 1, "schema fixture \(deployment.count) requests, \(prompts) prompts")
                print("PRIVATE_DEPLOY_PASS \(deployment.count) signed requests through query, \(prompts) prompt")
                await settle()
                try press(popup, "nostr.revokeAll")
                await settle()
            }
            #endif
        }
        // The browser can already contain an unrelated tab. All three
        // reopen paths must preserve the complete set and select this installation.
        let initialTabs = Set(browser.tabs.map(\.id))
        try require(browser.tabs.filter { $0.installationID == site.id }.count == 1, "single installation tab")
        browser.presented = false
        await settle()
        if PrivateSiteFixture.localInstall {
            try press(window, "thread.focus.close")
            await settle()
        }
        model.sidebarOpen = true; await settle()
        try press(window, "sidebar.apps"); await settle()
        try await waitFor(window, "apps.private." + manifest.label, "private app card")
        if PrivateSiteFixture.localInstall {
            try await waitFor(window, "apps.private.retry", "registration failure visible")
            PrivateSiteFixture.missingRegistration.withLock { $0 = false }
            try press(window, "apps.private.retry")
            for _ in 0..<100 where PrivateSiteFixture.created.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
            try require(PrivateSiteFixture.created.withLock { $0 } == [id], "retry after registration recovery")
        }
        try press(window, "apps.private." + manifest.label)
        for _ in 0..<80 where !browser.presented { try await Task.sleep(for: .milliseconds(100)) }
        try require(browser.presented && browser.selected === tab, "Apps reused tab")
        let request = browser.presentationRequest
        try require(browser.go(manifest.alias, in: tab), "typed alias")
        for _ in 0..<80 where browser.presentationRequest == request { try await Task.sleep(for: .milliseconds(100)) }
        try require(browser.presentationRequest > request && browser.selected === tab, "alias reused tab")
        let previous = browser.presentationRequest
        _ = model.handleAppLink(URL(string: "https://\(manifest.alias)/")!)
        for _ in 0..<80 where browser.presentationRequest == previous { try await Task.sleep(for: .milliseconds(100)) }
        try require(browser.presentationRequest > previous, "link presented browser")
        try require(browser.selected === tab, "link reused tab")
        try require(Set(browser.tabs.map(\.id)) == initialTabs, "reopen changed browser tabs")
        try require(!browser.go("https://\(manifest.alias)/path", in: tab) && tab.url?.host == manifest.label + ".invalid", "invalid alias stays local")
        _ = try await web.evaluateJavaScript("window.nostr.getPublicKey().catch(() => {}); true")
        for _ in 0..<60 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
        try require(browser.prompt?.context.origin == tab.localPermissionOrigin, "pending connect")
        browser.setLocked(true)
        try require(tab.closed && browser.prompt == nil, "lock revocation")
        browser.setLocked(false)
        await settle()
        try press(window, "apps.manage"); await settle()
        guard let manage = window.attachedSheet else { throw Failure(description: "manage") }
        try press(manage, "listing.archive." + site.id); await settle()
        try require(model.siteRows.contains { $0.id == site.id && $0.status == "archived" } &&
                    model.installedPrivateSites.contains { $0.id == site.id }, "archive preserves installation")
        func archivedSegment(_ node: Any) -> NSObject? {
            if (value(node, "AXDescription") as? String)?.hasPrefix("Archived (") == true {
                return node as? NSObject
            }
            for child in children(node) {
                if let segment = archivedSegment(child) { return segment }
            }
            return nil
        }
        guard let segment = archivedSegment(manage) else { throw Failure(description: "Archived selector") }
        let bounds = frame(of: segment)
        try sendClick(manage, point: manage.convertPoint(fromScreen: NSPoint(x: bounds.midX, y: bounds.midY)))
        await settle()
        try press(manage, "listing.restore." + site.id); await settle()
        try require(model.siteRows.contains { $0.id == site.id && $0.status == "active" }, "restored private listing")
        if PrivateSiteFixture.localInstall {
            try require(PrivateSiteFixture.created.withLock { $0 } == [site.fileID], "create after explicit install")
            print("PRIVATE_CREATE_PASS signed metadata after install")
        }
        if PrivateSiteFixture.links {
            try require(PrivateSiteFixture.downloads.withLock { $0 } == 1, "one download including cached launches")
            try require(PrivateSiteFixture.created.withLock { $0.isEmpty }, "existing row preserved")
            // Simulate the old catalogue, before version IDs and sync were recorded.
            let oldID = UUID().uuidString.lowercased()
            guard var old = PrivateSite(model, fileID: oldID) else { throw NSiteFailure.invalid }
            old.manifest = manifest
            old.digest = package.digest
            old.revision = 1
            old.channel = file.channelId
            let key = "PrivateApps." + site.scope
            let previous = UserDefaults.standard.data(forKey: key)
            defer { UserDefaults.standard.set(previous, forKey: key) }
            let bytes = try JSONEncoder().encode([old])
            UserDefaults.standard.set(bytes, forKey: key)
            guard let entry = model.enabledWorkspaceEntries.first(where: { $0.id == site.scope }) else { throw NSiteFailure.invalid }
            model.refreshPrivateSites(entry)
            for _ in 0..<100 where PrivateSiteFixture.created.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
            try require(PrivateSiteFixture.created.withLock { $0 } == [oldID] && UserDefaults.standard.data(forKey: key) == bytes, "legacy backfill preserves catalogue on conflict")
            print("PRIVATE_LINKS_PASS startup, first open, cache, changed source, suppression, legacy backfill and collision")
        }
    }
}
#endif
