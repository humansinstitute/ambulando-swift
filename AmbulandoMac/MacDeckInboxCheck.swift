#if DEBUG
import AmbulandoCore
import AppKit

/// Deck's Inbox and Home's Latest updates: the five-day cards with source labels, and the viewer's personal Done, Undo, Dismissed
/// and Mark unread against the sample Tower's `inbox_version` contract (`-AmbulandoFixtureInbox`). Done and Mark unread are driven
/// through the cards' own VoiceOver actions (the same actions the menu runs); Tower's stored rows are read back after each change.
extension MacThreadRegression {
    private static func rows(_ window: NSWindow) -> [NSObject] { findAll(window, "deck.inbox.item") }

    private static func label(_ node: NSObject) -> String { value(node, "AXDescription") as? String ?? "" }

    private static func rowCount(_ window: NSWindow, containing text: String) -> Int { rows(window).filter { label($0).contains(text) }.count }

    /// Runs the named custom accessibility action on a card, as VoiceOver's actions rotor does (SwiftUI exposes them as custom actions).
    private static func perform(_ node: NSObject, action name: String) throws {
        let actions = node.perform(NSSelectorFromString("accessibilityCustomActions"))?.takeUnretainedValue() as? [NSAccessibilityCustomAction] ?? []
        guard let match = actions.first(where: { $0.name == name }) else {
            throw Failure(description: "Card has no \"\(name)\" action; offers \(actions.map(\.name))")
        }
        guard let run = match.handler else { throw Failure(description: "\"\(name)\" has no handler") }
        try require(run(), "\(name) performed")
        print("ACTION \(name)"); fflush(stdout)
    }

    private static func waitUntil(_ what: String, seconds: Double = 12, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        throw Failure(description: "Timed out: \(what)")
    }

    /// The Inbox is a lazy list: only the cards near the viewport exist. Scrolls its list to the first or last card.
    private static func scrollInbox(_ window: NSWindow, toEnd: Bool) async {
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView, document.frame.height > scroll.contentView.bounds.height + 40,
               document.frame.height > (best?.documentView?.frame.height ?? 0) { best = scroll }
            view.subviews.forEach(visit)
        }
        if let root = window.contentView { visit(root) }
        guard let scroll = best, let document = scroll.documentView else { return }
        let y = toEnd == document.isFlipped ? max(0, document.bounds.height - scroll.contentView.bounds.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
        try? await Task.sleep(for: .milliseconds(500))
    }

    static func deckInboxCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let tower = model.fixture?.tower.work,
              ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureInbox") else {
            throw Failure(description: "Deck inbox check requires the isolated Test app with -AmbulandoFixtureInbox")
        }
        let thread = FixtureTower.uuid(39, "f1c7bbbb")
        // With `-AmbulandoFixtureAppData` the workspace has activated release 2: the inbox must travel as generic row CAS writes and the
        // typed inbox and read routes must stay unused. Without it this is the typed sample route.
        let generic = model.fixture?.tower.appData
        func row() -> [String: Any]? { generic?.row(type: "thread", resource: thread) }
        func through(_ key: String) -> Int? { (row()?[key] as? String).flatMap(Int.init) }
        guard let workspace = model.selectedWorkspace else { throw Failure(description: "No selected workspace") }
        // The sample conversations are older than the sample tasks and documents, so the newest cards (the ones a Mac window realizes,
        // and Home's ten) would show none. A fresh reply makes the seeded conversation the newest update; its channel is read as in a session.
        // The fixture clock stands at `sampleServerTime`; a stamp after Tower's now is (rightly) not shown, so the reply is an hour before it.
        let fixtureNow = ISO8601DateFormatter().date(from: FixtureTower.sampleServerTime) ?? Date()
        model.fixture?.tower.postAsMember(channel: FixtureTower.generalChannel, body: "Inbox check reply", threadId: thread, at: fixtureNow.addingTimeInterval(-3600))
        model.openChannel(FixtureTower.generalChannel, in: workspace, force: true)
        window.setFrame(NSRect(x: 20, y: 20, width: 1400, height: 1000), display: true)
        model.selectContext(.home); model.mode = .deck; model.deckSurface = .dashboard
        try await waitFor(window, "deck.inbox.item", "Inbox cards", seconds: 30)
        try await waitUntil("the seeded thread card with its source label", seconds: 40) { rowCount(window, containing: "Thread · #general: Inbox counts mentions and tasks (#39)") >= 1 }
        try await waitUntil("a task card with state and channel") { rowCount(window, containing: "Task · ") >= 1 }
        try require(containsText(window, "Latest 5 days"), "the Inbox says it shows the latest five days")
        print("INBOX labels=\(rows(window).map(label))")
        try snapshot(window, model: model, name: "deck-inbox-five-days")

        // Done: the card leaves the Inbox at once, Undo appears, Tower keeps the dismissal, and the cursor is untouched.
        let seeded = "Thread · #general: Inbox counts mentions and tasks (#39)"
        guard let card = rows(window).first(where: { label($0).contains(seeded) }) else { throw Failure(description: "No seeded thread card") }
        let title = label(card)
        try perform(card, action: "Done with this update")
        try await waitUntil("the card leaves the Inbox") { !rows(window).contains { label($0).contains(seeded) } }
        try await waitFor(window, "deck.inbox.undoBar", "Undo notice")
        if generic != nil {
            try await waitUntil("the generic row holds the dismissal") { through("inbox_dismissed_activity_version") == 4 }
            try require(row()?["viewed_activity_version"] as? String == "0", "Done writes no read position (the first row starts at 0)")
            try require(row()?["inbox_version"] as? Int == 1 && row()?["row_version"] as? String == "1", "the first row is an insert at token 1")
        } else {
            try await waitUntil("Tower holds the dismissal") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == true }
            let dismissed = tower.viewState(type: "thread", resource: thread)!
            try require(dismissed["viewed_activity_version"] as? Int == 2, "Done sends no viewed change")
            try require(dismissed["inbox_dismissed_activity_version"] as? Int == 4, "dismissed through the activity version the card showed")
        }
        try snapshot(window, model: model, name: "deck-inbox-dismissed")

        // Undo restores it.
        try press(window, "deck.inbox.undo")
        try await waitUntil("Undo brings the card back") { rows(window).contains { label($0).contains(seeded) } }
        if generic != nil { try await waitUntil("the generic row holds the restore") { row()?["inbox_dismissed_activity_version"] is NSNull && row()?["inbox_version"] as? Int == 2 } }
        else { try await waitUntil("Tower holds the restore") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == false } }

        // Done again, then the Dismissed section lists it and Mark unread brings it back.
        guard let again = rows(window).first(where: { label($0) == title }) else { throw Failure(description: "Card missing after Undo") }
        try perform(again, action: "Done with this update")
        if generic != nil { try await waitUntil("the generic row holds the second dismissal") { through("inbox_dismissed_activity_version") == 4 && row()?["inbox_version"] as? Int == 3 } }
        else { try await waitUntil("Tower holds the second dismissal") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == true } }
        try await waitFor(window, "deck.inbox.undoBar", "Undo notice after the second Done")
        let undoOffered = Date()
        await scrollInbox(window, toEnd: true)
        try await waitFor(window, "deck.inbox.dismissedToggle", "Dismissed section")
        try press(window, "deck.inbox.dismissedToggle")
        await scrollInbox(window, toEnd: true)
        try await waitUntil("the dismissed card is listed, marked dismissed") { rows(window).contains { label($0).contains(seeded) && label($0).hasSuffix(", dismissed") } }
        try snapshot(window, model: model, name: "deck-inbox-dismissed-section")
        guard let listed = rows(window).first(where: { label($0).contains(seeded) && label($0).hasSuffix(", dismissed") }) else { throw Failure(description: "No dismissed card") }
        try perform(listed, action: "Mark unread")
        if generic != nil {
            try await waitUntil("the generic row holds the override and no dismissal") {
                through("inbox_unread_activity_version") == 4 && row()?["inbox_dismissed_activity_version"] is NSNull && row()?["inbox_version"] as? Int == 4
            }
        } else {
            try await waitUntil("Tower holds the override and no dismissal") {
                let row = tower.viewState(type: "thread", resource: thread)
                return row?["inbox_unread"] as? Bool == true && row?["inbox_dismissed"] as? Bool == false
            }
        }
        // The Undo offer undoes a dismissal that no longer exists, so it must be gone while its short timer is still running.
        try require(Date().timeIntervalSince(undoOffered) < 5, "Mark unread ran inside the Undo window, so this proves the notice retired rather than timed out")
        try await waitUntil("the stale Undo notice retires after Mark unread", seconds: 2) { findAll(window, "deck.inbox.undoBar").isEmpty }
        await scrollInbox(window, toEnd: false)
        try snapshot(window, model: model, name: "deck-inbox-after-mark-unread")
        try await waitUntil("Mark unread restores the card to the Inbox") { rows(window).contains { label($0).contains(seeded) && !label($0).hasSuffix(", dismissed") && label($0).contains(", unread") } }
        if generic != nil {
            try require(row()?["viewed_activity_version"] as? String == "0", "the generic cursor is never lowered")
            // An actual read of the thread (what opening it records) at the activity the override names ends the override in the same write.
            model.markViewed(.thread, thread, in: workspace)
            try await waitUntil("the actual read ends the override and moves the token") {
                row()?["inbox_unread_activity_version"] is NSNull && through("viewed_activity_version") == 4 && row()?["inbox_version"] as? Int == 5
            }
            try require(through("inbox_dismissed_activity_version") == nil, "a read never brings a dismissal back")
            try await waitUntil("the card no longer shows the unread marker") { rows(window).contains { label($0).contains(seeded) && !label($0).contains(", unread") } }
        } else {
            try require(tower.viewState(type: "thread", resource: thread)?["viewed_activity_version"] as? Int == 2, "the viewed cursor is never lowered")
        }

        // The cards stay present, labelled and readable in both appearances and at enlarged text.
        defer { UserDefaults.standard.removeObject(forKey: "appearance"); window.appearance = nil; TextScale.shared.reset() }
        for (name, appearance) in [("light", AppearancePreference.light), ("dark", .dark)] {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            for (size, steps) in [("normal", 0), ("text130", 3)] {
                TextScale.shared.reset()
                for _ in 0..<steps { TextScale.shared.increase() }
                await scrollInbox(window, toEnd: false)
                try await waitUntil("\(name) \(size) Inbox cards are present") { rowCount(window, containing: "Thread · #") >= 1 && rowCount(window, containing: "Task · ") >= 1 }
                try snapshot(window, model: model, name: "deck-inbox-\(name)-\(size)")
            }
        }
        TextScale.shared.reset(); UserDefaults.standard.removeObject(forKey: "appearance")

        // Home's Latest updates shows the same cards, labels and state.
        model.selectContext(.home); model.mode = .deck; model.deckSurface = .home
        try await waitFor(window, "home.latest", "Home Latest updates", seconds: 20)
        try await waitUntil("Home shows labelled cards") { containsText(window, "Thread · #") }
        try require(containsText(window, "Latest updates"), "Home heading")
        try snapshot(window, model: model, name: "home-latest-updates")
        // Route evidence: this fixture is a TYPED workspace (the sample Tower has no App Data registration), so the inbox writes went through
        // the typed inbox route and no v5 request exists. The generic App Data path (CAS rows, no typed inbox PUT) is validated by the core
        // tests against the stateful v5 fake, not by this UI check.
        let log = tower.requestLog
        if let generic {
            let v5 = generic.requestLog, writes = generic.writes
            try require(writes.count == 5 && writes.allSatisfy { $0.table == "resource_view_states" }, "five generic CAS writes (Done, Undo, Done, Mark unread, read) on the legacy table; saw \(writes.map { "\($0.kind)" })")
            try require(writes.first?.kind == "insert" && writes.dropFirst().allSatisfy { $0.kind == "update" }, "one insert then updates")
            try require(v5.contains { $0.hasPrefix("GET ") && $0.hasSuffix("/capabilities") && !$0.contains("[profile") } && v5.contains { $0.hasSuffix("/capabilities [profile 2]") }, "legacy-first discovery, then the explicit release 2 opt-in")
            try require(v5.filter { $0.contains("/tables/") }.allSatisfy { $0.hasSuffix("[profile 2]") }, "every row request of the activated workspace selects release 2")
            try require(!log.contains { $0.hasPrefix("PUT ") && $0.contains("/resource-view-states/") }, "no typed inbox or read PUT was used: \(log.filter { $0.hasPrefix("PUT ") })")
            print("PASS DECK_INBOX_GENERIC release 2 route: \(writes.count) generic CAS writes (insert + updates), profile-2 header on every row request, zero typed inbox/read PUT; Done/Undo/Dismissed/Mark unread/actual read, stale Undo retirement, Home parity")
        } else {
            try require(log.contains { $0.hasPrefix("PUT ") && $0.hasSuffix("/inbox") }, "the typed fixture used its typed inbox route")
            try require(!log.contains { $0.contains("/api/v5/") }, "the typed fixture made no App Data v5 request")
            print("PASS DECK_INBOX (typed sample route only; generic App Data path not exercised here) five-day cards, source labels, Done/Undo/Dismissed/Mark unread, stale Undo retirement, Home parity")
        }
    }

    /// The file inbox on the generic route with a DRAFT, fixture-only provider selection (`-AmbulandoFixtureAppData -AmbulandoFixtureFileProvider`). Drives one file
    /// card through Done, Undo, Mark unread and an actual read at the same cursor, a comment revision that resurfaces it, a withheld capture that holds only its
    /// controls, and a task that is delivered while the file is held. The exact token is `file.row_version` plus every retained child revision, tombstones and a child
    /// that reuses the parent's UUID included, in signed 64-bit decimals.
    static func fileInboxCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let tower = model.fixture?.tower, let appData = tower.appData,
              ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureFileProvider"), let workspace = model.selectedWorkspace, let store = model.store else {
            throw Failure(description: "File inbox check requires the isolated Test app with -AmbulandoFixtureAppData -AmbulandoFixtureFileProvider")
        }
        window.setFrame(NSRect(x: 20, y: 20, width: 1400, height: 1000), display: true)
        model.selectContext(.home); model.mode = .deck; model.deckSurface = .dashboard
        // The check's file: the sample palette image. Its parent revision is the sample row version; children are the comments the check adds.
        guard let file = try await store.reader.files(workspaceId: workspace.id).first(where: { $0.displayName == "palette.png" }) else { throw Failure(description: "No palette.png") }
        let parentRevision = Int64(tower.work.file(file.id)?["row_version"] as? Int ?? 1)
        appData.addChild(parent: file.id, id: file.id, revision: 5)                    // a child that reuses the parent's UUID
        appData.addChild(parent: file.id, id: "00000000-0000-4000-8000-0000000000e1", revision: 9_007_199_254_740_993)
        appData.addChild(parent: file.id, id: "00000000-0000-4000-8000-0000000000e2", revision: 2, deleted: true)   // a deleted comment still counts
        let token = parentRevision + 5 + 9_007_199_254_740_993 + 2
        func filed() -> [String: Any]? { appData.row(type: "file", resource: file.id) }
        func through(_ key: String) -> Int64? { (filed()?[key] as? String).flatMap(Int64.init) }
        func card() -> NSObject? { rows(window).first { label($0).contains("File · #design: palette.png") } }
        func has(_ name: String) -> Bool {
            let actions = card()?.perform(NSSelectorFromString("accessibilityCustomActions"))?.takeUnretainedValue() as? [NSAccessibilityCustomAction] ?? []
            return actions.contains { $0.name == name }
        }
        func diagnostics() async -> String {
            let items = (try? await store.reader.writes(connectionId: model.connection?.id ?? "", workspaceId: workspace.id)) ?? []
            let queued = items.map { String(describing: $0).prefix(420) }
            let state = (try? await store.reader.viewState(workspaceId: workspace.id, type: .file, id: file.id)).flatMap { $0 }
            let selection = AppDataSourceSelections.files.map { $0.identity } ?? "nil"
            return "queue=\(queued) localActivity=\(state.map { String($0.activityVersion) } ?? "nil") expectedToken=\(token) fileId=\(file.id) fileRow=\(String(describing: filed())) seededSnapshot=[\(appData.snapshotState(parent: file.id))] selection=\(selection) tokenFresh=\(await AppDataSourceTokens.shared.fresh(file.id) as Any) typed=\(tower.work.requestLog.suffix(6).map { String($0.suffix(60)) }) fileBytes=\(FixtureTower.fileBytesLog.suffix(8)) contentFails=\(FixtureTower.contentFails) cachedNow=\(model.fileCache.map { $0.cached(file) != nil } as Any) v5=\(appData.requestLog.suffix(8).map { String($0.suffix(70)) })"
        }
        /// Every wait of this check reports, on failure, the pending write queue (state/code/attempts), the file row, the card's local activity vs the expected token, the seeded
        /// snapshot, the selection, token freshness and the last v5 requests: a failed step explains itself.
        /// The card the person acts on carries the LOCAL inbox token; an action is decided against it. After a write that moved the stored token (a read that ended an override)
        /// wait until the local state shows that same token, so the next action is not decided against a stale render.
        func waitLocalToken(_ expected: Int, _ what: String) async throws {
            var seen: Int?
            for _ in 0..<60 {
                seen = (try? await store.reader.viewState(workspaceId: workspace.id, type: .file, id: file.id))?.inboxVersion
                if seen == expected { return }
                try? await Task.sleep(for: .milliseconds(500))
            }
            throw Failure(description: "Timed out: \(what): local inbox token \(String(describing: seen)) never reached the stored token \(expected) :: \(await diagnostics())")
        }
        func waitD(_ what: String, seconds: Double = 25, _ condition: () -> Bool) async throws {
            do { try await waitUntil(what, seconds: seconds, condition) }
            catch let failure as Failure { throw Failure(description: "\(failure.description) :: \(await diagnostics())") }
        }
        model.openInbox(workspace)
        try await waitFor(window, "deck.inbox.item", "Inbox cards", seconds: 40)
        // The app captured the file once at launch, before the check added its comments (token = the parent revision alone). A file hint makes it recapture:
        // wait until the card's local activity IS the exact big-integer token before acting on it (the diagnostic of the first run showed the early token 1).
        tower.touchFile(file.id, channel: file.channelId)
        var rendered = false
        for _ in 0..<80 where !rendered {
            let state = try? await store.reader.viewState(workspaceId: workspace.id, type: .file, id: file.id)
            let fresh = await AppDataSourceTokens.shared.fresh(file.id)
            // Both must hold: the card RENDERS the exact token and the capture behind it is fresh (the production rule is untouched; this only orders the fixture).
            if let state, Int64(state.activityVersion) == token, fresh == token { rendered = true } else { try? await Task.sleep(for: .milliseconds(500)) }
        }
        try require(rendered, "the file card rendered the exact token \(token) with a fresh capture after the hint: \(appData.snapshotState(parent: file.id))")
        try await waitD("the file card offers its controls after a complete capture", seconds: 40) { has("Done with this update") }
        try require(appData.requestLog.contains { $0.contains("/sources/file_revisions/snapshot [profile 3]") }, "the exact token was captured through the selected provider")
        try require(appData.rowsOf("file_resource_view_states").isEmpty, "a card alone writes nothing")

        // Done: the file partition row holds the exact big-integer token; the legacy table is untouched.
        try perform(card()!, action: "Done with this update")
        do {
            try await waitD("the file row holds the dismissal at the exact token", seconds: 25) { through("inbox_dismissed_activity_version") == token && filed()?["inbox_version"] as? Int == 1 }
        } catch let failure as Failure {
            throw Failure(description: "\(failure.description) :: \(await diagnostics())")
        }
        try await waitD("the card leaves the Inbox") { card() == nil || label(card()!).hasSuffix(", dismissed") }
        try require(appData.rowsOf("resource_view_states").allSatisfy { $0["resource_type"] as? String != "file" }, "no file row ever enters the legacy table")

        // Undo, Done again, Mark unread from the dismissed list, then an actual read at the same cursor.
        try await waitFor(window, "deck.inbox.undoBar", "Undo notice")
        try press(window, "deck.inbox.undo")
        try await waitD("Undo clears the dismissal") { filed()?["inbox_dismissed_activity_version"] is NSNull && filed()?["inbox_version"] as? Int == 2 }
        try await waitD("the card is back with controls") { has("Done with this update") }
        try perform(card()!, action: "Done with this update")
        try await waitD("second dismissal stored") { through("inbox_dismissed_activity_version") == token && filed()?["inbox_version"] as? Int == 3 }
        await scrollInbox(window, toEnd: true)
        try await waitFor(window, "deck.inbox.dismissedToggle", "Dismissed section")
        try press(window, "deck.inbox.dismissedToggle")
        await scrollInbox(window, toEnd: true)
        try await waitD("the dismissed file card is listed with Mark unread") { has("Mark unread") }
        try perform(card()!, action: "Mark unread")
        try await waitD("the override is bound to the rendered token") { through("inbox_unread_activity_version") == token && filed()?["inbox_dismissed_activity_version"] is NSNull && filed()?["inbox_version"] as? Int == 4 }
        // DIRECT command check (not the preview path): AppModel.markViewed proves the queued read reaches the file partition and ends the override at the same cursor.
        model.markViewed(.file, file.id, in: workspace)
        try await waitD("DIRECT read command: the override ends at the same cursor and the token moves") {
            filed()?["inbox_unread_activity_version"] is NSNull && through("viewed_activity_version") == token && filed()?["inbox_version"] as? Int == 5
        }

        try await waitLocalToken(5, "after the direct read")
        // REAL file open: Mark unread again, then a FAILED preview must not read it, and a successful decode of the current copy must.
        await scrollInbox(window, toEnd: false)
        try await waitD("the read card offers Mark unread") { has("Mark unread") }
        try perform(card()!, action: "Mark unread")
        try await waitD("override set again") { through("inbox_unread_activity_version") == token && filed()?["inbox_version"] as? Int == 6 }
        // A failure can only be shown when there is NO verified cached copy (a valid cached copy is shown even while the network fails, which is the product's offline behaviour):
        // remove the cached copy first and prove the miss.
        if let cache = model.fileCache { try? FileManager.default.removeItem(at: cache.url(for: file).deletingLastPathComponent()) }
        try require(model.fileCache.map { $0.cached(file) == nil } ?? false, "the cached copy is gone, so the next open must download")
        FixtureTower.contentFails = true      // every download fails (not a counted 500 that a background thumbnail could consume)
        model.mode = .files; model.push(.file(workspaceId: workspace.id, fileId: file.id), in: .files)
        try await waitD("the preview failed to load", seconds: 30) { containsText(window, "Couldn't load the preview") }
        try require(FixtureTower.fileBytesLog.contains { $0.hasPrefix("FAILED") && $0.hasSuffix("/object") }, "the preview's OWN download reached the failing /object route: \(FixtureTower.fileBytesLog.suffix(6))")
        FixtureTower.contentFails = false
        try await Task.sleep(for: .seconds(2))
        try require(through("inbox_unread_activity_version") == token && filed()?["inbox_version"] as? Int == 6, "a failed preview did not read the file")
        model.mode = .deck; model.deckSurface = .dashboard
        // A slow load that finishes AFTER the person left the screen must not read the file: open, leave at once, let the delayed download finish.
        FixtureTower.contentDelayMs = 3000
        model.mode = .files; model.push(.file(workspaceId: workspace.id, fileId: file.id), in: .files)
        try await Task.sleep(for: .milliseconds(400))
        model.mode = .deck; model.deckSurface = .dashboard
        try await Task.sleep(for: .seconds(6))
        FixtureTower.contentDelayMs = 0
        try require(FixtureTower.fileBytesLog.contains { $0.hasPrefix("DELAYED") && $0.hasSuffix("/object") }, "the delayed load really was the preview's /object download: \(FixtureTower.fileBytesLog.suffix(6))")
        try require(through("inbox_unread_activity_version") == token && filed()?["inbox_version"] as? Int == 6, "a decode that finished after navigating away did not read the file")
        model.mode = .files; model.push(.file(workspaceId: workspace.id, fileId: file.id), in: .files)
        try await waitD("the current copy decoded: the preview read ends the override", seconds: 40) {
            filed()?["inbox_unread_activity_version"] is NSNull && through("viewed_activity_version") == token && filed()?["inbox_version"] as? Int == 7
        }
        model.mode = .deck; model.deckSurface = .dashboard
        try await waitLocalToken(7, "after the preview read")

        // The OTHER half of the contract: a verified cached copy decodes even while the network fails, and that decode is a read like any other.
        try await waitD("the read card offers Mark unread again", seconds: 25) { has("Mark unread") }
        try perform(card()!, action: "Mark unread")
        try await waitD("override set for the cached-copy read") { through("inbox_unread_activity_version") == token && filed()?["inbox_version"] as? Int == 8 }
        try await waitLocalToken(8, "after the second Mark unread")
        try require(model.fileCache.map { $0.cached(file) != nil } ?? false, "the verified copy is cached from the successful open")
        FixtureTower.contentFails = true      // the network is dead; only the verified cached copy can be shown
        model.mode = .files; model.push(.file(workspaceId: workspace.id, fileId: file.id), in: .files)
        try await waitD("the verified cached copy decoded despite the failing network and read the file", seconds: 40) {
            filed()?["inbox_unread_activity_version"] is NSNull && filed()?["inbox_version"] as? Int == 9
        }
        FixtureTower.contentFails = false
        model.mode = .deck; model.deckSurface = .dashboard
        try await waitLocalToken(9, "after the cached-copy read")

        // A new comment revision resurfaces a dismissed card: dismiss, then add a child and send the file hint.
        await scrollInbox(window, toEnd: false)
        try await waitD("the read card is present with controls") { has("Done with this update") }
        try perform(card()!, action: "Done with this update")
        try await waitD("dismissed again at the read token") { through("inbox_dismissed_activity_version") == token && filed()?["inbox_version"] as? Int == 10 }
        appData.addChild(parent: file.id, id: "00000000-0000-4000-8000-0000000000e3", revision: 4)
        tower.touchFile(file.id, channel: file.channelId)
        try await waitD("new comment activity resurfaces the card, unread, with controls", seconds: 25) {
            card().map { !label($0).hasSuffix(", dismissed") && label($0).contains(", unread") } == true && has("Done with this update")
        }
        try require(through("inbox_dismissed_activity_version") == token, "the stored dismissal is kept: newer activity simply outruns it")

        // A withheld capture (hint, reconnect, retention gap): the neutral source card stays, its private flags are preserved, and only its controls are held.
        let before = filed()
        appData.refuse(parent: file.id, status: 409, code: "retention_incomplete")
        tower.touchFile(file.id, channel: file.channelId)
        try await waitD("the controls are held while the card stays visible", seconds: 25) { card() != nil && !has("Done with this update") && !has("Mark unread") }
        try require(NSDictionary(dictionary: filed() ?? [:]).isEqual(to: before ?? [:]), "the stored private state was not touched while held")

        // A task is delivered while the file is held.
        await scrollInbox(window, toEnd: false)
        // The sample task that has a personal view state is "Review the native inbox" (seeded with activity 3, viewed 1); other sample tasks have none, so their cards carry no controls.
        guard let task = rows(window).first(where: { label($0).contains("Task · ") && label($0).contains("Review the native inbox") }), has("Done with this update") == false else { throw Failure(description: "No task card to act on while the file is held") }
        try perform(task, action: "Done with this update")
        try await waitD("the task command lands on the legacy table although the file is held", seconds: 20) {
            appData.rowsOf("resource_view_states").contains { $0["resource_type"] as? String == "task" && $0["inbox_dismissed_activity_version"] is String }
        }
        try require(NSDictionary(dictionary: filed() ?? [:]).isEqual(to: before ?? [:]), "a held file is unaffected by the task command")

        // The capture completes again: the controls come back with the larger token.
        appData.clearRefusal(parent: file.id)
        tower.touchFile(file.id, channel: file.channelId)
        try await waitD("a complete capture returns the controls", seconds: 25) { has("Done with this update") || has("Mark unread") }
        let log = tower.work.requestLog
        try require(!log.contains { $0.hasPrefix("PUT ") && $0.contains("/resource-view-states/") }, "no typed inbox or read PUT: \(log.filter { $0.hasPrefix("PUT ") })")
        // Profile proof, stated exactly: with -AmbulandoFixtureProfile3 the workspace answers the DRAFT read profile 3 on storage 3 (exact reviewed digest injected by the fixture only);
        // every row request, the opt-in capabilities and the snapshots then carry header 3. Without it the same check runs on read profile 2 with only the snapshot header 3.
        let profile3 = ProcessInfo.processInfo.arguments.contains("-AmbulandoFixtureProfile3")
        let wanted = profile3 ? "[profile 3]" : "[profile 2]"
        try require(appData.requestLog.filter { $0.contains("/tables/") }.allSatisfy { $0.hasSuffix(wanted) }, "every row request selects \(wanted): \(appData.requestLog.filter { $0.contains("/tables/") }.map { String($0.suffix(40)) })")
        try require(appData.requestLog.contains { $0.hasSuffix("/capabilities \(wanted)") }, "the opt-in capabilities selected \(wanted)")
        try snapshot(window, model: model, name: "file-inbox-provider")
        let profileText = profile3 ? "TRUE 3/3: the DRAFT read profile 3 on storage 3 negotiated through the explicit matrix (digest 835d0fa7… injected by the fixture only; header 3 on rows, capabilities, reads, writes and snapshots; production pins nil)" : "profile 2 rows with draft provider header 3 for snapshots only (hybrid; NOT a 3/3 proof)"
        print("PASS FILE_INBOX_PROVIDER_FIXTURE \(profileText). Exact token \(token) (same-UUID child, tombstone, >2^53); Done/Undo/Mark unread, DIRECT read command and REAL preview (failed preview did not read, navigated-away decode did not read, decoded current copy read) at the same cursor on the file partition; comment resurfacing; held controls with neutral card and preserved private flags; task delivered while held; zero typed inbox/read PUT; no historical-version viewer on Mac, true reconnect not simulated")
    }
}
#endif
