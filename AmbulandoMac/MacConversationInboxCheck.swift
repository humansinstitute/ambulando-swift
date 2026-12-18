#if DEBUG
import AmbulandoCore
import AppKit
import SwiftUI

extension MacThreadRegression {
    static func channelToolbarCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", model.fixture != nil else {
            throw Failure(description: "Toolbar check requires isolated fixture app")
        }
        func rect(_ id: String) throws -> NSRect {
            guard let node = find(window, id) else { throw Failure(description: "Missing " + id) }
            let bounds = frame(of: node)
            print("TOOLBAR", id, bounds)
            return bounds
        }
        model.chooseInSidebar(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        await settle()
        func split(_ view: NSView) -> NSSplitView? {
            if let divider = view as? NSSplitView, divider.isVertical { return divider }
            return view.subviews.lazy.compactMap { split($0) }.first
        }
        let sidebar = window.contentView.flatMap { split($0) }
        let cases = [
            ("deck", "deck.inbox", "deck.filter.trigger", "deck.inbox.new"),
            ("chat", "chat.inbox", "chat.inbox.filter.all", "chat.inbox.new"),
            ("tasks", "tasks", "tasks.sort", "tasks.new"),
            ("docs", "docs", "artefacts.type", "docs.new"),
            ("files", "files", "files.sort", "files.upload")
        ]
        for (section, prefix, secondary, action) in cases {
            window.setContentSize(NSSize(width: 1500, height: 820))
            await settle()
            if section != "deck" { try press(window, "section." + section) }
            try await waitFor(window, action, section + " action")
            if section == "tasks" { try press(window, "tasks.layout.list") }
            for width in [1500, 900] {
                window.setContentSize(NSSize(width: width, height: 820))
                await settle()
                sidebar?.setPosition(width == 900 ? MacSidebarSizing.maximum : MacSidebarSizing.initial, ofDividerAt: 0)
                await settle()
                let search = try rect(prefix + ".search")
                let button = try rect(action)
                let filter = try rect(secondary)
                try require(button.width >= 44 && button.height >= 28 && filter.height >= 26, "Mac control sizes " + section)
                try require(search.maxX < button.minX && abs(search.midY - button.midY) < 6, "Search and action alignment " + section)
                try require(!filter.intersects(button) && !filter.intersects(search), "Filter overlap " + section)
                if section == "docs" && width == 900 {
                    try require(filter.maxY < button.minY, "Artefact filters wrap below the first row")
                }
                try snapshot(window, model: model, name: "toolbar-\(section)-\(width)")
            }
            if section == "chat" {
                try click(window, "chat.inbox.filter.unread")
                try click(window, "chat.inbox.filter.all")
            }
            if section == "tasks" {
                try click(window, "tasks.layout.board")
                try await waitFor(window, "tasks.select", "Board selection controls")
                try click(window, "tasks.layout.list")
                try await waitFor(window, "tasks.sort", "List controls")
            }
            let field: String
            switch section {
            case "tasks": field = "newtask.title"
            case "docs": field = "newdoc.title"
            case "files": field = "upload.file"
            default: continue
            }
            if section == "docs" {
                let choices = try await menuTitles(window, button: action)
                try require(["Document", "Whiteboard", "HTML"].allSatisfy(choices.contains), "All creation choices")
                try await menuAction(window, title: "Document", button: action)
            } else {
                try click(window, action)
            }
            await settle()
            guard let sheet = window.attachedSheet else { throw Failure(description: "Missing sheet for " + field) }
            try await waitFor(sheet, field, "Opened " + field)
            try postKey(sheet, key: "\u{1b}", code: 53, modifiers: [])
            await settle()
        }
        print("PASS channel toolbar geometry, layout switches, task composer, artefact choices and upload sheet")
    }

    static func conversationInboxCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let store = model.store, let workspace = model.selectedWorkspace, let connection = model.connection else {
            throw Failure(description: "Inbox check requires isolated fixture app")
        }
        UserDefaults.standard.removeObject(forKey: AppMode.chatPreference)
        model.focusedThread = nil
        model.mode = .chat
        model.selectContext(.home)
        await settle()
        try require(find(window, "section.chat") != nil, "Chat visible when no saved preference exists")
        try await waitFor(window, "chat.inbox.search", "conversation search")
        try require(find(window, "chat.inbox.download") == nil, "Download history banner removed")
        try require(!containsText(window, "Search covers") && !containsText(window, "Download history"), "cached-messages banner removed")
        try require(find(window, "chat.inbox.new") != nil, "toolbar New thread button present")
        fixture.tower.postAsMember(channel: FixtureTower.generalChannel, body: "Deployment checklist inbox regression")
        model.openChannel(FixtureTower.generalChannel, in: workspace, force: true)
        var root: MessageRecord?
        for _ in 0..<100 {
            root = try await store.reader.latestMessages(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, limit: 200).first { $0.body == "Deployment checklist inbox regression" }
            if root != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let root, let thread = root.threadId else { throw Failure(description: "Seeded conversation missing") }
        fixture.tower.postAsMember(channel: root.channelId, body: "Exact older search needle", threadId: thread)
        model.openChannel(root.channelId, in: workspace, force: true)
        await settle(); await settle()
        let hit = try await store.reader.threadMessages(workspaceId: workspace.id, threadId: thread, limit: 20).first { $0.body == "Exact older search needle" }
        guard hit != nil else { throw Failure(description: "Older hit missing") }
        let richStress = ProcessInfo.processInfo.arguments.contains("-AmbulandoMacConversationRichStress")
        if richStress {
        fixture.tower.postAsMember(channel: root.channelId, body: "Later message with Markdown\n\n| Chat | Markdown |\n| --- | --- |\n| Docs | Images |\n\n> Notes from the app\n\n```swift\nlet ready = true\n```", threadId: thread, count: 80)
        } else {
            fixture.tower.postAsMember(channel: root.channelId, body: "Later plain reply", threadId: thread, count: 80)
            fixture.tower.postAsMember(channel: root.channelId, body: "Markdown presentation\n\n| Chat | Markdown |\n| --- | --- |\n| Docs | Images |\n\n> Notes from the app\n\n```swift\nlet ready = true\n```", threadId: thread)
        }
        model.openChannel(root.channelId, in: workspace, force: true)
        for _ in 0..<100 {
            if try await store.reader.threadMessageIds(workspaceId: workspace.id, threadId: thread).count >= 82 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        await settle()
        try await waitFor(window, "chat.conversation.\(thread)", "compact conversation row")
        try snapshot(window, model: model, name: "conversation-inbox-wide")
        // Use native field editing, so the query must travel through SwiftUI's actual binding.
        try click(window, "chat.inbox.search")
        guard let editor = window.firstResponder as? NSTextView else { throw Failure(description: "Search field has no native editor") }
        editor.selectAll(nil)
        editor.insertText("title:”deployment checklist” body:needle", replacementRange: editor.selectedRange())
        await settle(); await settle()
        try await waitFor(window, "chat.conversation.\(thread)", "combined title/body search result")
        try snapshot(window, model: model, name: "conversation-search")
        try press(window, "chat.conversation.\(thread)")
        try await waitFor(window, "thread.focus.close", "selected thread in the focused popout")
        await settle(); await settle()
        try require(model.focusedThread?.threadId == thread && find(window, "chat.thread.back") == nil, "Chat list opens the focused popout, not an inline thread")
        print("INBOX_STEP thread ready, checking old hit"); fflush(stdout)
        try require(containsText(window, "Exact older search needle"), "body hit opens older page outside newest 50")
        try type(window, "Unsent inbox search reply @Ana")
        await settle()
        try snapshot(window, model: model, name: "conversation-old-hit")
        let target = ChatTarget(connectionId: connection.id, workspaceId: workspace.id, channelId: root.channelId, threadId: thread)
        let draft = try await store.reader.draft(target)
        try require(draft?.text.contains("Unsent inbox search reply") == true, "reply draft persisted through anchored navigation")
        try press(window, "thread.focus.close"); await settle()
        try require(find(window, "chat.inbox.search") != nil, "close returns to inbox")
        try require(containsText(window, "Deployment checklist inbox regression"), "search result remains on return")
        window.setContentSize(NSSize(width: 900, height: 650)); await settle()
        try snapshot(window, model: model, name: "conversation-inbox-narrow")
        try press(window, "chat.conversation.\(thread)"); await settle(); await settle()
        try require(try textView(window).string.contains("Unsent inbox search reply"), "draft survives close and reopen")
        try snapshot(window, model: model, name: "conversation-thread-narrow")
        let marker = richStress ? "Later message with Markdown" : "Markdown presentation"
        // The last seeded reply may be more than one page beyond the anchored search hit.
        for _ in 0..<4 {
            if containsText(window, marker) { break }
            try press(window, "thread.newer")
            await settle(); await settle()
        }
        try require(containsText(window, marker), "newer page renders mixed Markdown content")
        try snapshot(window, model: model, name: "conversation-markdown-latest")
        try press(window, "thread.focus.close"); await settle()
        try press(window, "chat.inbox.new"); await settle()
        try await waitFor(window, "deck.compose.option.\(root.channelId)", "destination chooser in Home")
        try press(window, "deck.compose.option.\(root.channelId)"); await settle()
        try type(window, "Created from Chat inbox with signed send")
        await settle()
        try press(window, "composer.send")
        try await waitFor(window, "thread.focus.close", "new conversation opened in the focused popout", seconds: 20)
        await settle()
        try require(model.focusedThread != nil && model.chatInboxRoute == nil, "Chat-origin send opens the same focused popout as Deck")
        try require(containsText(window, "Created from Chat inbox with signed send"), "accepted signed message rendered in the popout")
        try snapshot(window, model: model, name: "conversation-created-popout")
        print("PASS conversation inbox: default visibility, actual query binding, title/body phrase search, older hit page, reply draft, close, narrow/wide UI, destination chooser and signed creation opened in the focused popout")
    }
}
#endif
