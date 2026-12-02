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
        try await waitUntil("Tower holds the dismissal") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == true }
        let dismissed = tower.viewState(type: "thread", resource: thread)!
        try require(dismissed["viewed_activity_version"] as? Int == 2, "Done sends no viewed change")
        try require(dismissed["inbox_dismissed_activity_version"] as? Int == 4, "dismissed through the activity version the card showed")
        try snapshot(window, model: model, name: "deck-inbox-dismissed")

        // Undo restores it.
        try press(window, "deck.inbox.undo")
        try await waitUntil("Undo brings the card back") { rows(window).contains { label($0).contains(seeded) } }
        try await waitUntil("Tower holds the restore") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == false }

        // Done again, then the Dismissed section lists it and Mark unread brings it back.
        guard let again = rows(window).first(where: { label($0) == title }) else { throw Failure(description: "Card missing after Undo") }
        try perform(again, action: "Done with this update")
        try await waitUntil("Tower holds the second dismissal") { tower.viewState(type: "thread", resource: thread)?["inbox_dismissed"] as? Bool == true }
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
        try await waitUntil("Tower holds the override and no dismissal") {
            let row = tower.viewState(type: "thread", resource: thread)
            return row?["inbox_unread"] as? Bool == true && row?["inbox_dismissed"] as? Bool == false
        }
        // The Undo offer undoes a dismissal that no longer exists, so it must be gone while its short timer is still running.
        try require(Date().timeIntervalSince(undoOffered) < 5, "Mark unread ran inside the Undo window, so this proves the notice retired rather than timed out")
        try await waitUntil("the stale Undo notice retires after Mark unread", seconds: 2) { findAll(window, "deck.inbox.undoBar").isEmpty }
        await scrollInbox(window, toEnd: false)
        try snapshot(window, model: model, name: "deck-inbox-after-mark-unread")
        try await waitUntil("Mark unread restores the card to the Inbox") { rows(window).contains { label($0).contains(seeded) && !label($0).hasSuffix(", dismissed") && label($0).contains(", unread") } }
        try require(tower.viewState(type: "thread", resource: thread)?["viewed_activity_version"] as? Int == 2, "the viewed cursor is never lowered")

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
        try require(log.contains { $0.hasPrefix("PUT ") && $0.hasSuffix("/inbox") }, "the typed fixture used its typed inbox route")
        try require(!log.contains { $0.contains("/api/v5/") }, "the typed fixture made no App Data v5 request")
        print("PASS DECK_INBOX (typed sample route only; generic App Data path not exercised here) five-day cards, source labels, Done/Undo/Dismissed/Mark unread, stale Undo retirement, Home parity")
    }
}
#endif
