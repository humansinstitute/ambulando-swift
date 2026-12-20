#if DEBUG
import AmbulandoCore
import AppKit
import Foundation
import os
import WebKit

extension MacThreadRegression {
    /// Tracker-like 6 → 7 (unchanged manifest, changed HTML) through the production installer.
    static func nsiteInstallCheck(_ window: NSWindow, model: AppModel) async throws {
        let profiles = try await nsiteInstallFlow(window, model: model)
        // Disposable state for this run only. Tabs from the flow are released before their stores are removed.
        model.browser.closeAll()
        model.browser.presented = false
        for _ in 0..<4 { await settle() }
        for profile in profiles {
            for retry in 0...30 {
                do { try await WKWebsiteDataStore.remove(forIdentifier: profile); break }
                catch { if retry == 30 { throw error }; await settle() }
            }
        }
        print("NSITE_INSTALL_CHECK_PASS")
    }

    private static func nsiteInstallFlow(_ window: NSWindow, model: AppModel) async throws -> [UUID] {
        typealias F = NSiteInstallFixture
        guard let fixture = model.fixture, let connection = model.connection, let sync = model.sync,
              let store = model.store, let scope = model.siteScope,
              let channel = model.navigation.value.channel(FixtureTower.generalChannel) else {
            throw Failure(description: "isolated NSite context")
        }
        F.state.withLock { $0.scope = channel.scopeId }
        let browser = model.browser
        func page(_ tab: BrowserTab) async throws -> String {
            for _ in 0..<80 {
                if let text = try? await tab.webView.evaluateJavaScript("document.getElementById('rev').textContent + '|' + document.getElementById('data').textContent") as? String {
                    return text
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(description: "private page did not render")
        }
        func tab() throws -> BrowserTab {
            let tabs = browser.tabs.filter { $0.installationID != nil && !$0.closed }
            guard tabs.count == 1, let tab = tabs.first else { throw Failure(description: "expected one private tab, found \(tabs.count)") }
            return tab
        }
        func install(_ id: String) -> NSiteInstallation? { model.nsiteInstallation(fileID: id) }
        func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return }; try await Task.sleep(for: .milliseconds(100)) }
            throw Failure(description: "Timed out: " + what)
        }
        func sheet() async throws -> NSWindow {
            for _ in 0..<50 { if let sheet = window.attachedSheet { return sheet }; try await Task.sleep(for: .milliseconds(100)) }
            throw Failure(description: "review sheet")
        }
        func source(_ id: String) throws -> PrivateSite {
            guard var site = PrivateSite(model, fileID: id) else { throw Failure(description: "candidate") }
            site.channel = FixtureTower.generalChannel
            site.sourceScope = channel.scopeId
            return site
        }
        func rejects(_ id: String, _ expected: NSiteUpdateRejection, _ what: String) async throws {
            do { _ = try await model.reviewNSite(source(id)); throw Failure(description: what + " accepted") }
            catch let rejection as NSiteUpdateRejection { try require(rejection == expected, what + " \(rejection)") }
        }

        // 1. Legacy Mac installation saved in defaults moves to the file store with the same identity and profile.
        let ledgerBytes = try F.bytes("ledger.zip")
        guard var legacy = PrivateSite(model, fileID: F.ledger) else { throw Failure(description: "legacy site") }
        let ledgerPackage = try PrivatePackage(ledgerBytes)
        legacy.manifest = ledgerPackage.manifest
        legacy.digest = ledgerPackage.digest
        legacy.revision = 2
        legacy.channel = FixtureTower.generalChannel
        legacy.sourceScope = channel.scopeId
        legacy.objectID = UUID().uuidString.lowercased()
        legacy.installationNonce = UUID()
        UserDefaults.standard.set(try JSONEncoder().encode([legacy]), forKey: "PrivateApps." + scope)
        UserDefaults.standard.set(ledgerBytes, forKey: legacy.key)
        await model.loadNSites(scope)
        guard let migrated = install(F.ledger) else { throw Failure(description: "legacy migration") }
        let migratedSite = PrivateSite(installation: migrated)
        try require(migratedSite.id == legacy.id && migratedSite.profile == legacy.profile &&
                    migratedSite.permissionOrigin == legacy.permissionOrigin, "migration keeps identity, profile and approvals")
        try require(UserDefaults.standard.data(forKey: legacy.key) == nil &&
                    UserDefaults.standard.data(forKey: "PrivateApps." + scope) == nil, "legacy defaults removed after verified copy")
        print("NSITE_MIGRATION_PASS legacy defaults → file store, same id/profile/permission origin")

        // 2. `.nsite` (octet-stream) offers installation; an ordinary ZIP keeps its actions and installs nothing.
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try F.file(F.tracker), try F.file(F.plain)])
        model.sidebarOpen = true
        // Startup catch-up can replace a navigation; retry the File route a few times.
        func openTracker() async throws {
            for attempt in 0..<4 {
                model.openRecord(kind: "file", id: F.tracker)
                do { try await waitFor(window, "file.reviewNSite", "Install NSite action"); return }
                catch { if attempt == 3 { throw error } }
            }
        }
        try await openTracker()
        try require(containsText(window, "Install NSite") && find(window, "file.download") != nil &&
                    F.state.withLock { $0.downloads } == 0, ".nsite preview offers install without downloading")
        model.nsiteRequest = try source(F.plain)
        let plainSheet = try await sheet()
        try await waitFor(plainSheet, "apps.private.failure", "ordinary ZIP rejected")
        try require(model.installedPrivateSites.allSatisfy { $0.fileID != F.plain }, "ordinary ZIP not installed")
        try press(plainSheet, "apps.private.close")
        try await until("plain sheet closed") { window.attachedSheet == nil }
        print("NSITE_OFFER_PASS .nsite octet-stream offers install; ordinary ZIP unaffected")

        // 3. First consent installs revision 6 and creates the File card once.
        try await openTracker()
        try press(window, "file.reviewNSite")
        let first = try await sheet()
        try await waitFor(first, "apps.private.install", "rev 6 verification")
        try require(containsText(first, "Trust and install tracker.ambulando") && find(first, "apps.private.addCard") != nil, "install consent")
        try require(install(F.tracker) == nil, "no installation before consent")
        try press(first, "apps.private.install")
        try await until("rev 6 installed") { install(F.tracker)?.revision == 6 }
        let six = try tab()
        try require(try await page(six) == "Tracker fixture revision 6|1", "rev 6 renders")
        let library = try PersonalAppStore(connection: connection, sync: sync, root: fixture.directory)
        let card = try NSiteAppCard.entry(workspaceID: FixtureTower.studio, fileID: F.tracker, name: "Tracker")
        try await until("card saved") { model.nsites.libraryRevision > 0 }
        let saved = try await library.cached()
        try require(saved.entries.filter { $0.id == card.id }.count == 1, "one File card")
        print("NSITE_INSTALL_PASS consent → rev 6 viewer, File card \(card.id)")

        // 4. Offline: the card launches verified local bytes with no prompt or network wait.
        browser.close(six)
        fixture.offline = true
        let metadataBefore = F.state.withLock { $0.metadata }
        // Cold start: the card opens while another load of the same boundary is in flight (M3).
        model.nsites.installs[scope] = nil
        let concurrent = Task { await model.loadNSites(scope) }
        let started = Date()
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        await concurrent.value
        try await until("offline launch") { browser.tabs.contains { $0.installationID != nil && !$0.closed } }
        let offlineTab = try tab()
        let elapsed = Date().timeIntervalSince(started)
        try require(model.nsiteRequest == nil && window.attachedSheet == nil, "no repeated prompt")
        try require(try await page(offlineTab) == "Tracker fixture revision 6|1", "offline rev 6 with saved data")
        try require(F.state.withLock { $0.metadata } == metadataBefore, "no metadata request while offline")
        print(String(format: "NSITE_OFFLINE_PASS card → verified local rev 6 in %.2fs, no prompt", elapsed))
        _ = model.handleAppLink(URL(string: "https://tracker.ambulando/")!)
        await settle()
        try require(try tab() === offlineTab, "alias reuses the installed tab")

        // 4b. Check for update with nothing newer only checks: no review, no repair, approvals kept (L1).
        fixture.offline = false
        let nonce = install(F.tracker)?.installationNonce
        model.notice = nil
        model.checkNSiteUpdate(try XCTUnwrapLike(install(F.tracker)), force: true, report: true)
        try await until("up to date") { model.notice?.contains("up to date") == true }
        try require(model.nsiteRequest == nil && window.attachedSheet == nil && !offlineTab.closed &&
                    install(F.tracker)?.installationNonce == nonce, "no-update check opens nothing and keeps approvals")
        print("NSITE_NOUPDATE_PASS check without update: notice only, no review or re-approval")

        // 4c. A malformed newer source is never offered and keeps the verified install (M6).
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7; $0.malformed = true }
        model.notice = nil
        model.checkNSiteUpdate(try XCTUnwrapLike(install(F.tracker)), force: true, report: true)
        try await until("malformed checked") { model.notice?.contains("no installable update") == true }
        try require(install(F.tracker)?.revision == 6 && install(F.tracker)?.updateAvailable == nil && !offlineTab.closed &&
                    archivesContain(fixture.directory, scope, F.tracker), "malformed source keeps rev 6 bytes and tab")
        F.serve(F.tracker) { $0.malformed = false }
        print("NSITE_MALFORMED_PASS malformed newer File ignored, verified rev 6 kept")

        // 5. Reconnect: a targeted check finds 7 without replacing 6.
        fixture.offline = false
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7 }
        model.checkNSiteUpdate(try XCTUnwrapLike(install(F.tracker)), force: true)
        try await until("update detected") { install(F.tracker)?.updateAvailable == 7 }
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed, "rev 6 stays open and trusted")
        try require(install(F.tracker)?.cardSubtitle == "tracker.ambulando · v6 · Update available v7", "card status")
        print("NSITE_CHECK_PASS reconnect → Update available v7, Open current kept")

        // 6. Rollback, same-revision substitution and alias takeover are refused before consent.
        F.serve(F.tracker) { $0.archive = "tracker-6.nsite"; $0.revision = 5 }
        try await rejects(F.tracker, .rollback, "rollback")
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 6 }
        try await rejects(F.tracker, .substitution, "same-revision substitution")
        try await rejects(F.intruder, .aliasTaken, "alias takeover")
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed, "rejections leave rev 6 running")
        print("NSITE_REJECT_PASS rollback, substitution and alias collision refused")

        // 7. A source change between review and trust fails safely.
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7 }
        let reviewed = try await model.reviewNSite(PrivateSite(installation: try XCTUnwrapLike(install(F.tracker))))
        try require(reviewed.decision == .update && reviewed.previous?.revision == 6, "update review")
        F.serve(F.tracker) { $0.revision = 8 }
        do { try await model.trustNSite(reviewed, addCard: false); throw Failure(description: "changed source trusted") }
        catch NSiteFailure.stale {}
        fixture.offline = true
        do { try await model.trustNSite(reviewed, addCard: false); throw Failure(description: "offline trust") } catch {}
        fixture.offline = false
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed && browser.selected === offlineTab,
                    "failed updates keep rev 6 installed and open")
        print("NSITE_FAILSAFE_PASS changed source and offline trust keep rev 6")

        // 8. Warm tab 6 → 7: consent, new viewer commits, old tab replaced, data and profile kept, approvals renewed.
        F.serve(F.tracker) { $0.revision = 7 }
        let oldOrigin = offlineTab.localPermissionOrigin
        model.nsiteRequest = PrivateSite(installation: try XCTUnwrapLike(install(F.tracker)))
        let update = try await sheet()
        try await waitFor(update, "apps.private.revisions", "6 → 7 review")
        try require(containsText(update, "Trust and update tracker.ambulando") && find(update, "apps.private.addCard") == nil, "update consent")
        try press(update, "apps.private.install")
        try await until("rev 7 installed") { install(F.tracker)?.revision == 7 }
        try await until("old tab replaced") { offlineTab.closed }
        let seven = try tab()
        try require(try await page(seven) == "Tracker fixture revision 7|11", "rev 7 HTML with retained storage")
        try require(seven.localPermissionOrigin != oldOrigin && seven.installationRevision == 7, "approvals renewed for new code")
        let archives = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.appendingPathComponent("PrivateNSites/" + scope).path)
        try require(archives.filter { $0.hasPrefix(F.tracker) }.count == 1, "previous archive removed after commit")
        let afterUpdate = try await library.cached()
        try require(afterUpdate.entries.filter { $0.id == card.id }.count == 1, "update keeps one card")
        print("NSITE_UPDATE_PASS warm tab 6 → 7, storage kept, approvals renewed, old archive removed")

        // 9. A corrupt local copy never renders; repair restores the same revision with the same approvals.
        let sevenOrigin = seven.localPermissionOrigin
        browser.close(seven)
        let current = try XCTUnwrapLike(install(F.tracker))
        let archive = fixture.directory.appendingPathComponent("PrivateNSites/\(scope)/\(F.tracker)-\(current.sha256).nsite")
        var damaged = try Data(contentsOf: archive)
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: archive)
        model.requestPrivateSite(PrivateSite(installation: current))
        let repair = try await sheet()
        try require(!browser.tabs.contains { $0.installationID != nil && !$0.closed }, "corrupt copy not rendered")
        try await waitFor(repair, "apps.private.install", "repair review")
        try require(containsText(repair, "Repair tracker.ambulando"), "repair consent")
        try press(repair, "apps.private.install")
        try await until("repaired") { browser.tabs.contains { $0.installationID != nil && !$0.closed } }
        try require(try await page(try tab()) == "Tracker fixture revision 7|11", "repaired rev 7")
        try require(try tab().localPermissionOrigin == sevenOrigin, "repair keeps approvals for identical bytes")
        print("NSITE_REPAIR_PASS bit flip refused, explicit repair restores rev 7")

        // 10. A local archive closes the running page at once and blocks launch without the network (M2);
        // confirmed revocation removes bytes.
        let live = try tab()
        var archivedRow = try F.row(F.tracker)
        archivedRow["record_state"] = "archived"
        archivedRow["updated_at"] = "2026-12-20T02:00:00Z"
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try FileRecord(raw: JSONSerialization.data(withJSONObject: archivedRow))])
        try await until("local archive closes running tab") { live.closed }
        try require(live.installationValid?() != true, "closed tab has no valid installation for key requests")
        try require(install(F.tracker) != nil && archivesContain(fixture.directory, scope, F.tracker), "local archive keeps verified bytes")
        fixture.offline = true
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        for _ in 0..<10 { await settle() }
        try require(!browser.tabs.contains { $0.installationID != nil && !$0.closed }, "locally archived source refuses launch")
        fixture.offline = false
        // Local rows only move forward: a newer unarchived revision restores access.
        var restored = try F.row(F.tracker)
        restored["row_version"] = 8
        restored["updated_at"] = "2026-12-20T03:00:00Z"
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try FileRecord(raw: JSONSerialization.data(withJSONObject: restored))])
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        try await until("relaunch") { browser.tabs.contains { $0.installationID != nil && !$0.closed } }
        let running = try tab()
        F.serve(F.tracker) { $0.denied = true }
        model.checkNSiteUpdate(try XCTUnwrapLike(install(F.tracker)), force: true)
        try await until("revoked") { install(F.tracker) == nil && running.closed }
        try require(!archivesContain(fixture.directory, scope, F.tracker), "revoked bytes removed")
        fixture.offline = true
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        for _ in 0..<5 { await settle() }
        try require(!browser.tabs.contains { $0.installationID != nil && !$0.closed }, "offline launch refused after revocation")
        fixture.offline = false
        let afterRevoke = try await library.cached()
        try require(afterRevoke.entries.contains { $0.id == card.id }, "card kept after revocation")
        print("NSITE_REVOKE_PASS local archive blocks launch, 403 closes tab and removes bytes, card kept")

        // 11. Cross-workspace cards never launch this boundary's installation.
        model.openFileApp(workspaceID: FixtureTower.lab, fileID: F.ledger)
        await settle()
        try require(!browser.tabs.contains { $0.installationID != nil && !$0.closed }, "foreign workspace card rejected")
        print("NSITE_SCOPE_PASS foreign workspace card ignored")

        // 12. "Show in Apps" off installs without writing or projecting a card (M1).
        model.uninstallNSite(migratedSite)
        try await until("ledger uninstalled") { install(F.ledger) == nil }
        let ledgerCard = try NSiteAppCard.entry(workspaceID: FixtureTower.studio, fileID: F.ledger, name: "Ledger")
        let ledgerReview = try await model.reviewNSite(source(F.ledger))
        try require(ledgerReview.decision == .install, "ledger reinstall review")
        try await model.trustNSite(ledgerReview, addCard: false)
        try await until("ledger installed") { install(F.ledger) != nil }
        let noCard = try await library.cached()
        try require(!noCard.entries.contains { $0.id == ledgerCard.id } && model.nsites.pendingCards.isEmpty,
                    "opt-out leaves no card and no projection")
        print("NSITE_NOCARD_PASS Show in Apps off: installed, no card written or projected")

        // 13. Card-menu uninstall waits for confirmation (L2).
        let ledgerInstall = try XCTUnwrapLike(install(F.ledger))
        model.nsites.uninstalling = ledgerInstall
        for _ in 0..<5 { await settle() }
        try require(install(F.ledger) != nil, "uninstall needs confirmation")
        model.nsites.uninstalling = nil
        model.browser.closeAll()
        model.uninstallNSite(PrivateSite(installation: ledgerInstall))
        try await until("ledger removed") { install(F.ledger) == nil }
        print("NSITE_CONFIRM_PASS card uninstall asks first")
        return [PrivateSite(installation: current).profile, migratedSite.profile]
    }

    private static func archivesContain(_ root: URL, _ scope: String, _ file: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("PrivateNSites/" + scope).path)) ?? [])
            .contains { $0.hasPrefix(file) }
    }

    private static func XCTUnwrapLike<T>(_ value: T?) throws -> T {
        guard let value else { throw Failure(description: "missing value") }
        return value
    }
}
#endif
