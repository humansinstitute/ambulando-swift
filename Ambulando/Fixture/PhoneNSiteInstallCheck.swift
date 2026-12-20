#if DEBUG && os(iOS) && !GRANDPARENT_CHAT
import AmbulandoCore
import Foundation
import SwiftUI
import WebKit

/// `-AmbulandoPhoneNSiteInstallCheck` (with `-AmbulandoUITestFixture -AmbulandoFixtureReset` and
/// `AMBULANDO_NSITE_DIR`): drives the shared NSite installer on iPhone against synthetic Files.
/// Results print as `NSITE_PHONE_*` lines and, when `AMBULANDO_NSITE_RESULT` is set, append to that file.
@MainActor
enum PhoneNSiteInstallCheck {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-AmbulandoPhoneNSiteInstallCheck") }
    private static var started = false

    static func start(_ model: AppModel) {
        guard enabled, !started, model.fixture != nil else { return }
        started = true
        Task { @MainActor in
            do {
                let profiles = try await flow(model)
                model.browser.closeAll()
                model.browser.presented = false
                try await Task.sleep(for: .seconds(1))
                for profile in profiles {
                    for retry in 0...30 {
                        do { try await WKWebsiteDataStore.remove(forIdentifier: profile); break }
                        catch { if retry == 30 { throw error }; try await Task.sleep(for: .milliseconds(500)) }
                    }
                }
                report("NSITE_PHONE_CHECK_PASS")
            } catch {
                report("NSITE_PHONE_CHECK_FAIL \(error)")
            }
        }
    }

    private static func report(_ line: String) {
        print(line)
        guard let path = ProcessInfo.processInfo.environment["AMBULANDO_NSITE_RESULT"],
              let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private static func unwrap<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw Failure(description: "missing " + what) }
        return value
    }

    private static func until(_ what: String, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if condition() { return }; try await Task.sleep(for: .milliseconds(100)) }
        throw Failure(description: "Timed out: " + what)
    }

    private static func flow(_ model: AppModel) async throws -> [UUID] {
        typealias F = NSiteInstallFixture
        try await until("unlocked fixture workspace", seconds: 60) {
            model.siteScope != nil && model.sync != nil && model.store != nil &&
                model.navigation.value.channel(FixtureTower.generalChannel) != nil
        }
        let fixture = try unwrap(model.fixture, "fixture")
        let connection = try unwrap(model.connection, "connection")
        let sync = try unwrap(model.sync, "sync")
        let store = try unwrap(model.store, "store")
        let scope = try unwrap(model.siteScope, "scope")
        let channel = try unwrap(model.navigation.value.channel(FixtureTower.generalChannel), "channel")
        F.state.withLock { $0.scope = channel.scopeId }
        let browser = model.browser

        func page(_ tab: BrowserTab) async throws -> String {
            for _ in 0..<100 {
                if let text = try? await tab.webView.evaluateJavaScript("document.getElementById('rev').textContent + '|' + document.getElementById('data').textContent") as? String {
                    return text
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure(description: "private page did not render")
        }
        func open() -> [BrowserTab] { browser.tabs.filter { $0.installationID != nil && !$0.closed } }
        func tab() throws -> BrowserTab {
            let tabs = open()
            guard tabs.count == 1, let tab = tabs.first else { throw Failure(description: "expected one private tab, found \(tabs.count)") }
            return tab
        }
        func install(_ id: String) -> NSiteInstallation? { model.nsiteInstallation(fileID: id) }
        func source(_ id: String) throws -> PrivateSite {
            var site = try unwrap(PrivateSite(model, fileID: id), "candidate")
            site.channel = FixtureTower.generalChannel
            site.sourceScope = channel.scopeId
            return site
        }
        func rejects(_ id: String, _ expected: NSiteUpdateRejection, _ what: String) async throws {
            do { _ = try await model.reviewNSite(source(id)); throw Failure(description: what + " accepted") }
            catch let rejection as NSiteUpdateRejection { try require(rejection == expected, what + " \(rejection)") }
        }
        func pause(_ name: String) async throws {
            report("NSITE_PHONE_SHOT " + name)
            try await Task.sleep(for: .seconds(4))
        }

        // Downloads fail closed until NStack confirms the workspace's encryption policy; wait for that once.
        let ready = Date().addingTimeInterval(60)
        while true {
            do { _ = try await model.reviewNSite(source(F.tracker)); break }
            catch let error as SyncEncryptionError where error == .checking && Date() < ready { try await Task.sleep(for: .seconds(1)) }
        }
        report("NSITE_PHONE_POLICY_READY encryption policy confirmed before review")

        // 1. Offer: `.nsite` octet-stream installs; an ordinary ZIP is not a package offer.
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try F.file(F.tracker), try F.file(F.plain)])
        try require(NSitePackageOffer.of(displayName: "tracker.nsite", contentType: "application/octet-stream") == .install &&
                    NSitePackageOffer.of(displayName: "photos.zip", contentType: "application/zip") == .legacy, "offer rules")
        do { _ = try await model.reviewNSite(source(F.plain)); throw Failure(description: "ordinary ZIP accepted") } catch is Failure { throw Failure(description: "ordinary ZIP accepted") } catch {}
        try require(install(F.plain) == nil, "ordinary ZIP not installed")
        report("NSITE_PHONE_OFFER_PASS .nsite octet-stream offers install; ordinary ZIP refused as a package")

        // 2. Consent sheet, then trust revision 6 and create the File card once.
        model.nsiteRequest = try source(F.tracker)
        try await pause("install-review")
        let first = try await model.reviewNSite(source(F.tracker))
        try require(first.decision == .install && install(F.tracker) == nil, "no installation before consent")
        model.nsiteRequest = nil
        try await Task.sleep(for: .milliseconds(800))
        try await model.trustNSite(first, addCard: true)
        try require(install(F.tracker)?.revision == 6, "rev 6 installed")
        let six = try tab()
        try require(try await page(six) == "Tracker fixture revision 6|1", "rev 6 renders")
        try await until("card saved") { model.nsites.libraryRevision > 0 }
        let library = try PersonalAppStore(connection: connection, sync: sync, root: fixture.directory)
        let card = try NSiteAppCard.entry(workspaceID: FixtureTower.studio, fileID: F.tracker, name: "Tracker")
        try require(try await library.cached().entries.filter { $0.id == card.id }.count == 1, "one File card")
        try await pause("rev6-viewer")
        report("NSITE_PHONE_INSTALL_PASS consent → rev 6 viewer, File card \(card.id)")

        // 3. Offline card launch: local verified bytes, no prompt, no metadata request.
        browser.close(six)
        browser.presented = false
        fixture.offline = true
        let metadataBefore = F.state.withLock { $0.metadata }
        // Cold start: the card opens while another load of the same boundary is in flight (M3).
        model.nsites.installs[scope] = nil
        let concurrent = Task { await model.loadNSites(scope) }
        let started = Date()
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        await concurrent.value
        try await until("offline launch") { !open().isEmpty }
        let offlineTab = try tab()
        let elapsed = Date().timeIntervalSince(started)
        try require(model.nsiteRequest == nil, "no repeated prompt")
        try require(try await page(offlineTab) == "Tracker fixture revision 6|1", "offline rev 6 with saved data")
        try require(F.state.withLock { $0.metadata } == metadataBefore, "no metadata request while offline")
        report(String(format: "NSITE_PHONE_OFFLINE_PASS card → verified local rev 6 in %.2fs, no prompt", elapsed))
        model.resolveInstalledAlias(URL(string: "https://tracker.ambulando/")!)
        try await Task.sleep(for: .milliseconds(700))
        try require(try tab() === offlineTab, "alias reuses the installed tab")
        report("NSITE_PHONE_ALIAS_PASS tracker.ambulando resolves to the installed tab")

        // 3b. Check for update with nothing newer only checks: no review, no re-approval (L1).
        fixture.offline = false
        let nonce = install(F.tracker)?.installationNonce
        model.notice = nil
        model.checkNSiteUpdate(try unwrap(install(F.tracker), "install"), force: true, report: true)
        try await until("up to date") { model.notice?.contains("up to date") == true }
        try require(model.nsiteRequest == nil && !offlineTab.closed && install(F.tracker)?.installationNonce == nonce,
                    "no-update check opens nothing and keeps approvals")
        report("NSITE_PHONE_NOUPDATE_PASS check without update: notice only")

        // 3c. A malformed newer source is never offered and keeps the verified install (M6).
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7; $0.malformed = true }
        model.notice = nil
        model.checkNSiteUpdate(try unwrap(install(F.tracker), "install"), force: true, report: true)
        try await until("malformed checked") { model.notice?.contains("no installable update") == true }
        try require(install(F.tracker)?.revision == 6 && install(F.tracker)?.updateAvailable == nil && !offlineTab.closed,
                    "malformed source keeps rev 6")
        F.serve(F.tracker) { $0.malformed = false }
        report("NSITE_PHONE_MALFORMED_PASS malformed newer File ignored, rev 6 kept")

        // 4. Reconnect: targeted check notes 7 without replacing 6.
        fixture.offline = false
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7 }
        model.checkNSiteUpdate(try unwrap(install(F.tracker), "install"), force: true)
        try await until("update detected") { install(F.tracker)?.updateAvailable == 7 }
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed, "rev 6 stays open and trusted")
        report("NSITE_PHONE_UPDATECHECK_PASS reconnect → Update available v7, Open current kept")

        // 5. Rollback, substitution and alias takeover refused.
        F.serve(F.tracker) { $0.archive = "tracker-6.nsite"; $0.revision = 5 }
        try await rejects(F.tracker, .rollback, "rollback")
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 6 }
        try await rejects(F.tracker, .substitution, "same-revision substitution")
        try await rejects(F.intruder, .aliasTaken, "alias takeover")
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed, "rejections leave rev 6 running")
        report("NSITE_PHONE_REJECT_PASS rollback, substitution and alias collision refused")

        // 6. Changed source between review and trust, and offline trust, keep 6.
        F.serve(F.tracker) { $0.archive = "tracker-7.nsite"; $0.revision = 7 }
        let reviewed = try await model.reviewNSite(PrivateSite(installation: try unwrap(install(F.tracker), "install")))
        try require(reviewed.decision == .update && reviewed.previous?.revision == 6, "update review")
        F.serve(F.tracker) { $0.revision = 8 }
        do { try await model.trustNSite(reviewed, addCard: false); throw Failure(description: "changed source trusted") }
        catch NSiteFailure.stale {}
        fixture.offline = true
        do { try await model.trustNSite(reviewed, addCard: false); throw Failure(description: "offline trust") } catch is Failure { throw Failure(description: "offline trust") } catch {}
        fixture.offline = false
        try require(install(F.tracker)?.revision == 6 && !offlineTab.closed, "failed updates keep rev 6")
        report("NSITE_PHONE_FAILSAFE_PASS changed source and offline trust keep rev 6")

        // 7. Warm tab 6 → 7: review sheet, staged commit, old tab replaced, storage kept, approvals renewed.
        F.serve(F.tracker) { $0.revision = 7 }
        let oldOrigin = offlineTab.localPermissionOrigin
        browser.presented = false
        model.nsiteRequest = PrivateSite(installation: try unwrap(install(F.tracker), "install"))
        try await pause("update-review")
        let update = try await model.reviewNSite(PrivateSite(installation: try unwrap(install(F.tracker), "install")))
        model.nsiteRequest = nil
        try await Task.sleep(for: .milliseconds(800))
        try await model.trustNSite(update, addCard: false)
        try await until("old tab replaced") { offlineTab.closed }
        let seven = try tab()
        try require(install(F.tracker)?.revision == 7, "rev 7 installed")
        try require(try await page(seven) == "Tracker fixture revision 7|11", "rev 7 HTML with retained storage")
        try require(seven.localPermissionOrigin != oldOrigin && seven.installationRevision == 7, "approvals renewed")
        let archives = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.appendingPathComponent("PrivateNSites/" + scope).path)
        try require(archives.filter { $0.hasPrefix(F.tracker) }.count == 1, "previous archive removed after commit")
        try require(try await library.cached().entries.filter { $0.id == card.id }.count == 1, "update keeps one card")
        try await pause("rev7-viewer")
        report("NSITE_PHONE_UPDATE_PASS warm tab 6 → 7, storage kept, approvals renewed")

        // 8. Corrupt local copy never renders and opens a repair review.
        let sevenOrigin = seven.localPermissionOrigin
        browser.close(seven)
        browser.presented = false
        let current = try unwrap(install(F.tracker), "install")
        let archive = fixture.directory.appendingPathComponent("PrivateNSites/\(scope)/\(F.tracker)-\(current.sha256).nsite")
        var damaged = try Data(contentsOf: archive)
        damaged[damaged.count / 2] ^= 0x01
        try damaged.write(to: archive)
        model.requestPrivateSite(PrivateSite(installation: current))
        try await until("repair request") { model.nsiteRequest != nil }
        try require(open().isEmpty, "corrupt copy not rendered")
        model.nsiteRequest = nil
        let repair = try await model.reviewNSite(PrivateSite(installation: current))
        try require(repair.decision == .repair, "repair decision")
        try await model.trustNSite(repair, addCard: false)
        try require(try await page(try tab()) == "Tracker fixture revision 7|11", "repaired rev 7")
        try require(try tab().localPermissionOrigin == sevenOrigin, "repair keeps approvals for identical bytes")
        report("NSITE_PHONE_REPAIR_PASS bit flip refused, repair restores rev 7 with the same approvals")

        // 8b. A local archive closes the running page at once and keeps the verified bytes (M2).
        let live = try tab()
        var archivedRow = try F.row(F.tracker)
        archivedRow["record_state"] = "archived"
        archivedRow["updated_at"] = "2026-12-20T02:00:00Z"
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try FileRecord(raw: JSONSerialization.data(withJSONObject: archivedRow))])
        try await until("local archive closes running tab") { live.closed }
        try require(install(F.tracker) != nil && live.installationValid?() != true, "tab invalid, bytes kept")
        var restored = try F.row(F.tracker)
        restored["row_version"] = 8
        restored["updated_at"] = "2026-12-20T03:00:00Z"
        _ = try await store.writer.upsertFiles(workspaceId: FixtureTower.studio, [try FileRecord(raw: JSONSerialization.data(withJSONObject: restored))])
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        try await until("relaunch after restore") { !open().isEmpty }
        report("NSITE_PHONE_LOCALARCHIVE_PASS local archive closes running tab, restore relaunches")

        // 9. Revocation: 403 closes the running tab, removes bytes, refuses offline launch, keeps the card.
        let running = try tab()
        F.serve(F.tracker) { $0.denied = true }
        model.checkNSiteUpdate(try unwrap(install(F.tracker), "install"), force: true)
        try await until("revoked") { install(F.tracker) == nil && running.closed }
        fixture.offline = true
        model.openFileApp(workspaceID: FixtureTower.studio, fileID: F.tracker)
        try await Task.sleep(for: .seconds(2))
        try require(open().isEmpty, "offline launch refused after revocation")
        fixture.offline = false
        try require(try await library.cached().entries.contains { $0.id == card.id }, "card kept after revocation")
        report("NSITE_PHONE_REVOKE_PASS 403 closes tab and removes bytes, card kept")

        // 10. A foreign workspace card never launches this boundary's installation.
        model.openFileApp(workspaceID: FixtureTower.lab, fileID: F.tracker)
        try await Task.sleep(for: .seconds(1))
        try require(open().isEmpty, "foreign workspace card rejected")
        report("NSITE_PHONE_SCOPE_PASS foreign workspace card ignored")

        // 11. "Show in Apps" off installs without writing or projecting a card (M1).
        let ledgerCard = try NSiteAppCard.entry(workspaceID: FixtureTower.studio, fileID: F.ledger, name: "Ledger")
        let ledger = try await model.reviewNSite(source(F.ledger))
        try await model.trustNSite(ledger, addCard: false)
        let ledgerInstall = try unwrap(install(F.ledger), "ledger install")
        try require(try await !library.cached().entries.contains { $0.id == ledgerCard.id } && model.nsites.pendingCards.isEmpty,
                    "opt-out leaves no card and no projection")
        report("NSITE_PHONE_NOCARD_PASS Show in Apps off: no card written or projected")

        // 12. Card-menu uninstall waits for confirmation (L2).
        model.nsites.uninstalling = ledgerInstall
        try await Task.sleep(for: .seconds(1))
        try require(install(F.ledger) != nil, "uninstall needs confirmation")
        model.nsites.uninstalling = nil
        browser.closeAll()
        model.uninstallNSite(PrivateSite(installation: ledgerInstall))
        try await until("ledger removed") { install(F.ledger) == nil }
        report("NSITE_PHONE_CONFIRM_PASS card uninstall asks first")
        return [PrivateSite(installation: current).profile]
    }
}
#endif
