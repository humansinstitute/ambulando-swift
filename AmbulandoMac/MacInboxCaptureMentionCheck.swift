#if DEBUG
import AppKit
import AmbulandoCore

extension MacThreadRegression {
    /// Quick Capture `@` tagging in the real Mac window: the sheet opens the same mention picker as chat, a picked person and a
    /// picked workspace record persist as canonical tokens in the saved capture and its durable outbox payload, the card shows
    /// readable names, routing stays the Chief of Staff alone, and Cancel saves nothing.
    static func inboxCaptureMentionCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", model.fixture != nil,
              let workspace = model.selectedWorkspace else { throw Failure(description: "Capture mention check requires the isolated Mac Test fixture") }
        guard let appWindow = NSApp.windows.first(where: { find($0, "fixture.banner") != nil }) else { throw Failure(description: "Production shell window required") }
        appWindow.setContentSize(NSSize(width: 1400, height: 900))
        model.sidebarOpen = true; await settle()
        try press(appWindow, "sidebar.inbox")
        let opened = Date()
        while find(appWindow, "inbox.screen") == nil {
            guard Date().timeIntervalSince(opened) < 5 else { throw Failure(description: "Inbox screen did not open") }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let target = model.personalInboxTarget(workspaceId: workspace.id) else { throw Failure(description: "Inbox target") }
        func sheet() -> NSWindow? { appWindow.attachedSheet ?? NSApp.windows.first { $0.isVisible && find($0, "inbox.capture.modal") != nil } }
        func field(_ w: NSWindow) throws -> NSTextView {
            guard let view = find(w, "inbox.capture.field") as? NSTextView else { throw Failure(description: "Missing capture text view") }
            return view
        }
        func typeInto(_ w: NSWindow, _ text: String) throws {
            let view = try field(w)
            w.makeFirstResponder(view)
            view.insertText(text, replacementRange: view.selectedRange())
        }
        func waitSheet(_ present: Bool) async throws -> NSWindow? {
            let end = Date().addingTimeInterval(10)
            while Date() < end {
                if present, let w = sheet() { return w }
                if !present, sheet() == nil { return nil }
                try await Task.sleep(for: .milliseconds(50))
            }
            if let w = sheet() { dump(w) }
            throw Failure(description: "Capture sheet did not \(present ? "open" : "close")")
        }
        func waitFor(_ id: String, in w: NSWindow, seconds: Double = 10) async throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if find(w, id) != nil { return }; try await Task.sleep(for: .milliseconds(50)) }
            throw Failure(description: "Timed out: \(id)")
        }
        func outbox() async throws -> [PersonalInboxOutboxItem] {
            try await target.store.reader.retryablePersonalInboxOutbox(workspaceId: workspace.id, includeFailed: true, captureItemId: nil)
        }
        let before = try await outbox().count

        // The real capture button opens the sheet; "@" opens the same picker as chat, from this workspace's local store.
        try press(appWindow, "inbox.fab.capture")
        guard let modal = try await waitSheet(true) else { return }
        try typeInto(modal, "@")
        try await waitFor("mention.list", in: modal)
        try require(find(modal, "mention.Ana Lima") != nil, "the picker lists workspace people as chat does")
        try typeInto(modal, "An")
        try press(modal, "mention.Ana Lima"); await settle()
        try require(try field(modal).string.contains("@Ana Lima "), "the pick is inserted as chat inserts it: \(try field(modal).string)")
        try require(find(modal, "composer.mention.pill") != nil, "the picked tag shows as a pill")
        try require(find(modal, "mention.list") == nil, "the list closes once a name is picked")

        // A workspace record (doc, task, channel, …): whichever the local store offers first, picked from the same list.
        let records = try await target.store.reader.mentionSuggestions(workspaceId: workspace.id, query: MentionQuery(""), limit: 40).filter { !$0.mention.type.isActor }
        let record = try XCTSkipLike(records.first, "the fixture workspace offers a taggable record")
        try typeInto(modal, "about @" + String(record.mention.label.prefix(4)))
        try await waitFor("mention.\(record.mention.label)", in: modal)
        try press(modal, "mention.\(record.mention.label)"); await settle()
        try require(try field(modal).string.contains("@\(record.mention.label) "), "the record pick is inserted")
        try typeInto(modal, "thanks")

        // Save: the capture is committed locally with canonical tokens, routing only to the CoS, card shows readable names.
        try press(modal, "inbox.capture.submit")
        _ = try await waitSheet(false)
        let after = try await outbox()
        try require(after.count == before + 1, "exactly one new capture is queued (\(before) → \(after.count))")
        let item = try XCTSkipLike(after.last, "queued capture")
        let payload = try CoreJSON.parse(Data(item.payloadJson.utf8))
        let raw = payload["raw_text"]?.text ?? ""
        try require(raw.contains("@[Ana Lima](mention:person:"), "person saved as a canonical token: \(raw)")
        try require(raw.contains("(mention:\(record.mention.type.rawValue):\(record.mention.npub))"), "record saved as a canonical token: \(raw)")
        let refs = payload["references"]?.values ?? []
        try require(refs.count == 2, "the outbox carries both references (\(refs.count))")
        try await waitForText(appWindow, "Ana Lima", "the card shows readable tagged names", seconds: 10)
        try require(!containsText(appWindow, "(mention:"), "no raw token text is shown on the card")

        // Cancel saves nothing and keeps the screen.
        try press(appWindow, "inbox.fab.capture")
        guard let again = try await waitSheet(true) else { return }
        try typeInto(again, "@An")
        try await waitFor("mention.list", in: again)
        try press(again, "inbox.capture.cancel")
        _ = try await waitSheet(false)
        try require(try await outbox().count == after.count, "Cancel saves nothing")
        print("PASS inbox capture @ tagging: picker, person + record tokens, references, readable card, cancel"); fflush(stdout)
    }

    private static func XCTSkipLike<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: "Missing: \(message)") }
        return value
    }
}
#endif
