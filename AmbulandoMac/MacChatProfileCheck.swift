#if DEBUG
import AppKit
import AmbulandoCore
import SwiftUI

extension MacThreadRegression {
    /// Real MessageCell/MessageRow controls, including independent channel thread navigation.
    /// Uses synthetic identities and local cached profile records; never dispatches an agent.
    static func chatProfileCheck(_ mainWindow: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
              let store = model.store, let connection = model.connection, let workspace = model.selectedWorkspace else {
            throw Failure(description: "Chat profile check requires isolated Mac Test")
        }
        let humanHex = String(repeating: "a1", count: 32)
        let humanProfile = ProfileRecord(pubkey: humanHex, npub: FixtureTower.ana, displayName: "Profile check human", name: "human",
            nip05: "synthetic@example.invalid", eventId: String(repeating: "1", count: 64), eventCreatedAt: 1_900_000_000, status: .found, checkedAt: Date())
        try await store.writer.recordProfileCheck(connectionId: connection.id, found: [humanProfile], checked: [humanHex: FixtureTower.ana], at: Date())
        let originalSample = model.browser.samplePage
        defer { model.browser.samplePage = originalSample }
        let directory = try await store.reader.people(connectionId: connection.id, workspaceId: workspace.id)
        let fallback = NostrKeys.npub(publicKeyHex: String(repeating: "d8", count: 32))!
        let identities = [FixtureTower.ana, FixtureTower.rick, fallback]
        let clipboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        var ownedClipboard: Int?
        defer {
            if let ownedClipboard, NSPasteboard.general.changeCount == ownedClipboard {
                NSPasteboard.general.clearContents()
                let items = clipboard.map { representations in
                    let item = NSPasteboardItem()
                    for (type, data) in representations { item.setData(data, forType: type) }
                    return item
                }
                NSPasteboard.general.writeObjects(items)
            }
        }
        // Both channel roots (wrapped in a thread button) and focused AD/DM/thread messages.
        for channelRoot in [true, false] {
            let messages = try identities.enumerated().map { index, npub in
                try MessageRecord(raw: JSONSerialization.data(withJSONObject: [
                    "id": "f1c7aaaa-0000-4000-8000-00000000000\(index)", "workspace_id": workspace.id,
                    "channel_id": FixtureTower.generalChannel, "thread_id": "f1c7bbbb-0000-4000-8000-000000000001",
                    "sender_npub": npub, "body": "Profile interaction fixture \(index)",
                    "created_at": "2026-11-29T00:00:00Z", "row_version": 1
                ]))
            }
            let testWindow = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 900, height: 700),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
            testWindow.isReleasedWhenClosed = false
            testWindow.contentView = NSHostingView(rootView: VStack {
                ForEach(messages, id: \.id) { message in
                    MessageCell(message: message, people: directory, workspace: workspace, extras: MessageExtras(),
                        route: channelRoot ? ChatRoute.thread(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, threadId: "f1c7bbbb-0000-4000-8000-000000000001") : nil,
                        replyCount: channelRoot ? 2 : 0, threadTitle: channelRoot ? "A distinct conversation title" : nil)
                }
            }.environment(model).frame(width: 900, height: 700))
            testWindow.makeKeyAndOrderFront(nil)
            defer { testWindow.close() }
            await settle()
            dump(testWindow)
            func actionCount(_ node: Any) -> Int {
                var count = value(node, "AXIdentifier") as? String == "message.actions" ? 1 : 0
                for child in children(node) { count += actionCount(child) }
                return count
            }
            try require(actionCount(testWindow) == messages.count, "one existing actions control per message, including title and replies")
            let originalFocus = model.focusedThread
            for npub in identities {
                try await waitFor(testWindow, "chat.avatar." + npub, "avatar control")
                try click(testWindow, "chat.avatar." + npub)
                await settle()
                guard let sheet = testWindow.attachedSheet else { throw Failure(description: "Avatar mouse click did not open card") }
                try await waitFor(sheet, "chat.profile.copy", "profile actions")
                try require(containsText(sheet, npub), "card displays exact clicked npub")
                try require(model.focusedThread == originalFocus, "avatar must not activate parent thread button")
                try press(sheet, "chat.profile.copy"); await settle()
                ownedClipboard = NSPasteboard.general.changeCount
                try require(NSPasteboard.general.string(forType: .string) == npub, "copy exact complete sender npub")
                if npub == FixtureTower.ana {
                    try await waitForText(sheet, "synthetic@example.invalid", "cached Nostr details", seconds: 10)
                }
                model.browser.samplePage = (URL(string: "https://njump.me/" + npub)!, "<html><body>Synthetic profile</body></html>")
                try press(sheet, "chat.profile.open"); await settle()
                try require(model.browser.selected?.url?.absoluteString == "https://njump.me/" + npub, "open exact sender Nostr profile")
                model.browser.presented = false
                if let tab = model.browser.selected { model.browser.close(tab) }
                await settle()
                try require(testWindow.attachedSheet == nil, "open profile closes current card")
            }
            if channelRoot {
                try press(testWindow, "thread.2"); await settle()
                try require(model.focusedThread?.threadId == "f1c7bbbb-0000-4000-8000-000000000001", "message body still opens thread")
                model.focusedThread = originalFocus; await settle()
            }
            // A new click must not retain the preceding fallback identity or its Copied state.
            try click(testWindow, "chat.avatar." + FixtureTower.ana); await settle()
            guard let sheet = testWindow.attachedSheet else { throw Failure(description: "reopen card") }
            try require(containsText(sheet, FixtureTower.ana) && !containsText(sheet, fallback), "fresh card replaces previous identity")
            if channelRoot {
                try press(sheet, "chat.profile.done"); await settle()
            } else {
                guard let other = model.workspaceEntries.first(where: { $0.workspace.id != workspace.id && $0.connection.id == connection.id }) else {
                    throw Failure(description: "Missing second fixture workspace")
                }
                model.selectWorkspace(other.workspace.id); await settle()
                try require(testWindow.attachedSheet == nil, "workspace switch dismisses identity card")
                model.selectWorkspace(workspace.id); await settle()
                try click(testWindow, "chat.avatar." + fallback); await settle()
                try require(testWindow.attachedSheet != nil, "fallback card reopens after workspace return")
                await model.lock(); await settle()
                try require(testWindow.attachedSheet == nil, "lock dismisses identity card")
                print("CHAT_PROFILE_CONTEXT_PASS workspace switch and lock dismiss cards")
            }
            print("CHAT_PROFILE_PASS mode=\(channelRoot ? "channel-root" : "focused-AD-DM-thread") human+agent+missing-name/profile/photo mouse avatar -> exact card -> clipboard -> Nostr URL; parent thread unchanged")
        }
        // Missing identity never borrows the signed-in person's key.
        let unknown = directory.person(nil)
        try require(unknown.npub.isEmpty, "absent sender remains unavailable, never viewer identity")
        mainWindow.makeKeyAndOrderFront(nil)
    }
}
#endif
