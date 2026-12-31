import CryptoKit
import AmbulandoCore
import SwiftUI
import WebKit
import os

extension AppModel {
    func refreshPrivateSites(_ entry: EnabledWorkspaceEntry, replacePending: Bool = false) {
        guard isUnlocked, entry.enabled, let runtime = entry.runtime, runtime.writeActivity.isEnabled,
              currentSigner == entry.boundary.signerNpub else { return }
        let scope = entry.boundary.id
        let workspace = entry.boundary.workspaceId
        let sync = runtime.sync
        Task {
            await loadNSites(scope)
            await sync.refreshPrivateSiteLinks(replacePending: replacePending) { [weak self, weak entry] in
                guard let self, let entry, entry.enabled, self.isUnlocked,
                      entry.boundary.signerNpub == self.currentSigner else { return [] }
                return (self.nsites.installs[scope] ?? []).map { install in
                    PrivateSiteLink(workspace: workspace, file: install.fileID, channel: install.channelID,
                                    title: install.name, alias: install.alias, sha256: install.sha256,
                                    revision: install.revision, version: install.versionID)
                }
            } receive: { [weak self, weak entry] links in
                guard let self, let entry, entry.enabled, self.isUnlocked,
                      entry.boundary.signerNpub == self.currentSigner else { return }
                if self.publicSites.linksByScope[scope] != links { self.publicSites.linksByScope[scope] = links }
            }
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
        guard let id = row["id"] as? String, let fixture = model.fixture, let connection = model.connection,
              let sync = model.sync, let site = PrivateSite(model, fileID: id) else { throw Failure(description: "isolated private site context") }
        print("PRIVATE_FIXTURE_DIRECTORY \(fixture.directory.path)")
        let library = try PersonalAppStore(connection: connection, sync: sync, root: fixture.directory)
        let saved = try await library.cached()
        let card = try PersonalApp.make(kind: "file", ref: FixtureTower.studio + "/" + id, name: "Saved File app")
        _ = try await library.edit([card], replacing: saved)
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
        try await exercisePrivateSite(window, model: model, connection: connection, site: site)
        for retry in 0...10 {
            do { try await WKWebsiteDataStore.remove(forIdentifier: installation.profile); break }
            catch { if retry == 10 { throw error }; await settle() }
        }
        print("PRIVATE_SITE_PASS rendered thread dispatch, normal Files, consent, revision, installation, resize, signing denial and approval, Apps, alias, link, lock and removal")
    }

    private static func exercisePrivateSite(_ window: NSWindow, model: AppModel, connection: ConnectionRecord, site: PrivateSite) async throws {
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
            // Without a known update the File only offers a check; review appears once one is found.
            try require(find(window, "file.reviewNSite") == nil, "no review or re-approval before an update is known")
            try press(window, "file.checkNSite")
            for _ in 0..<100 where model.nsiteInstallation(fileID: id)?.updateAvailable == nil { try await Task.sleep(for: .milliseconds(100)) }
            try await waitFor(window, "file.reviewNSite", "update available on File")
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
        let path = model.toolboxPath
        let ordinaryID = UUID().uuidString.lowercased()
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: ordinaryID)
        for _ in 0..<50 where model.toolboxPath == path { try await Task.sleep(for: .milliseconds(100)) }
        try require(model.toolboxPath == path + [.file(workspaceId: FixtureTower.studio, fileId: ordinaryID)],
                    "unrelated File card keeps native route")
        model.toolboxPath = path
        model.openFileApp(workspaceID: UUID().uuidString, fileID: id)
        try require(model.publicSites.openingPrivateSite == nil && model.toolboxPath == path, "foreign File card rejected")
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: id)
        for _ in 0..<20 { await settle() }
        try require(model.toolboxPath == path && model.publicSites.privateRequest == nil, "installed File card skips ZIP details and consent")
        try require(!tab.closed && browser.selected === tab && browser.tabs.filter { $0.installationID == site.id }.count == 1,
                    "current release reuses its tab")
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
        let initialMenu = try await menuTitles(popup, button: "browser.menu")
        try require(!initialMenu.contains("Revoke permissions"), "no approvals to revoke")
        for choice in ["nostr.allowType", "nostr.deny"] {
            _ = try await web.evaluateJavaScript("window.nostr.getPublicKey().catch(() => {}); true")
            for _ in 0..<100 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
            await settle()
            guard let sheet = popup.attachedSheet, browser.prompt?.context.origin == tab.localPermissionOrigin else {
                throw Failure(description: "expected scoped key prompt for " + choice)
            }
            try press(sheet, choice)
            await settle()
            if choice == "nostr.allowType" {
                try require(find(popup, "nostr.revokeAll") == nil, "no inline permission banner")
                let titles = try await menuTitles(popup, button: "browser.menu")
                try require(titles.contains { $0.hasPrefix("Revoke Public key") }, "individual revocation")
                try await menuAction(popup, title: "Revoke permissions", button: "browser.menu")
                await settle()
                let cleared = try await menuTitles(popup, button: "browser.menu")
                try require(!cleared.contains("Revoke permissions"), "revoke action disappears")
            }
        }
        print("PRIVATE_MENU_PASS remembered approval, overflow revoke and fresh prompt")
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
            for index in 0..<4 {
                for _ in 0..<100 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
                guard let prompt = browser.prompt, prompt.context.origin == tab.localPermissionOrigin else {
                    throw Failure(description: "missing local signing prompt")
                }
                await settle()
                guard let approval = popup.attachedSheet else { throw Failure(description: "missing sheet") }
                try press(approval, ["nostr.allow", "nostr.allowType", "nostr.allowHour", "nostr.deny"][index])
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
            try await menuAction(popup, title: "Revoke permissions", button: "browser.menu")
            await settle()
            try require(browser.permissions(origin: tab.localPermissionOrigin).isEmpty && browser.keyWindows.isEmpty, "revoke both")
            for choice in ["nostr.allowDay", "nostr.allowWeek"] {
                _ = try await web.evaluateJavaScript("window.nostr.getPublicKey().catch(() => {}); true")
                for _ in 0..<100 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(50)) }
                await settle()
                guard let sheet = popup.attachedSheet else { throw Failure(description: "missing duration sheet") }
                try press(sheet, choice)
                await settle()
                let titles = try await menuTitles(popup, button: "browser.menu")
                try require(titles.contains { $0.contains("All key requests") }, "visible remaining time")
                try await menuAction(popup, title: "Revoke permissions", button: "browser.menu")
                await settle()
                try require(browser.keyWindows.isEmpty, "timed approval revoked")
            }
            print("PRIVATE_CRYPTO_PASS 50 GET/POST signatures with one kind prompt, self NIP-44, peer denial, destination and revoke")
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
                try await menuAction(popup, title: "Revoke permissions", button: "browser.menu")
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
        try await waitFor(window, "generic.app." + id, "private app File card")
        try require(find(window, "apps.private." + manifest.label) == nil, "older local listing card not shown twice")
        if PrivateSiteFixture.localInstall {
            try await waitFor(window, "apps.private.retry", "registration failure visible")
            PrivateSiteFixture.missingRegistration.withLock { $0 = false }
            try press(window, "apps.private.retry")
            for _ in 0..<100 where PrivateSiteFixture.created.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
            try require(PrivateSiteFixture.created.withLock { $0 } == [id], "retry after registration recovery")
        }
        try await waitFor(window, "generic.app." + id, "saved File app card")
        try press(window, "generic.app." + id)
        for _ in 0..<80 where !browser.presented { try await Task.sleep(for: .milliseconds(100)) }
        try require(model.toolboxPath.isEmpty && browser.presented && browser.selected === tab,
                    "saved File app opens verified installation directly")
        browser.presented = false
        await settle()
        try press(window, "generic.app." + id)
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
            // Without its verified bytes an old entry is neither trusted nor published, and its record is kept.
            for _ in 0..<20 { await settle() }
            try require(PrivateSiteFixture.created.withLock { $0.isEmpty } && UserDefaults.standard.data(forKey: key) == bytes,
                        "legacy entry without bytes preserved and unpublished")
            print("PRIVATE_LINKS_PASS startup, first open, cache, changed source, suppression and unverified legacy entry preserved")
        }
    }
}
#endif
