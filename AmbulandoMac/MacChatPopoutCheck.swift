#if DEBUG
import AmbulandoCore
import AppKit
import SwiftUI

/// Chat-list and Deck entries open the same focused popout, and your own messages sit right-aligned in a bubble there.
/// Drives real accessibility presses on the Chat list row and the Deck row, then reads the rendered pixels for the bubble.
extension MacThreadRegression {
    static func findAll(_ object: Any, _ id: String, depth: Int = 0) -> [NSObject] {
        guard depth < 60 else { return [] }
        var found: [NSObject] = []
        if value(object, "AXIdentifier") as? String == id, let node = object as? NSObject { found.append(node) }
        for child in children(object) { found += findAll(child, id, depth: depth + 1) }
        return found
    }

    /// Bounding box (screen coordinates) of pixels matching the bubble fill inside `region` (screen coordinates).
    static func bubblePixels(_ window: NSWindow, region: NSRect) throws -> (count: Int, box: NSRect) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(description: "Cannot capture app view") }
        view.cacheDisplay(in: view.bounds, to: rep)
        // The theme forces its own scheme, so accept the fill in either appearance's resolved colour.
        var wants: [NSColor] = []
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance { if let c = NSColor(Amb.accent).usingColorSpace(.sRGB) { wants.append(c) } }
        }
        guard !wants.isEmpty else { throw Failure(description: "No bubble colour") }
        let local = view.convert(window.convertFromScreen(region), from: nil)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        var count = 0
        var matched = Set<Int>()
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity, minY = CGFloat.infinity, maxY = -CGFloat.infinity
        // Coarse grid: this runs on the main actor, which the harness heartbeat must see answering.
        let step = 4
        for py in stride(from: Int(local.minY * scale), to: Int(local.maxY * scale), by: step) {
            for px in stride(from: Int(local.minX * scale), to: Int(local.maxX * scale), by: step) {
                let row = view.isFlipped ? py : rep.pixelsHigh - 1 - py
                guard px >= 0, px < rep.pixelsWide, row >= 0, row < rep.pixelsHigh, let raw = rep.colorAt(x: px, y: row), raw.blueComponent - raw.greenComponent >= 0.03,
                      let color = raw.usingColorSpace(.sRGB) else { continue }
                // The fill is a faint violet tint over the panel (rendered a little off the theme value), so match near the
                // resolved colour and require the tint: greys and the white/black panel never qualify.
                guard color.blueComponent - color.greenComponent >= 0.04,
                      wants.contains(where: { abs(color.redComponent - $0.redComponent) < 0.045 && abs(color.greenComponent - $0.greenComponent) < 0.045
                    && abs(color.blueComponent - $0.blueComponent) < 0.045 }) else { continue }
                matched.insert(py << 16 | px)
            }
        }
        // Only solid areas count: tinted text and icons are thin strokes, a bubble is a filled block.
        let reach = 8
        var solid = Set<Int>()
        for key in matched {
            let py = key >> 16, px = key & 0xFFFF
            if [(-reach, 0), (reach, 0), (0, -reach), (0, reach)].allSatisfy({ matched.contains((py + $0.1) << 16 | (px + $0.0)) }) { solid.insert(key) }
        }
        for key in solid {
            let py = key >> 16, px = key & 0xFFFF
            count += 1
            minX = min(minX, CGFloat(px) / scale); maxX = max(maxX, CGFloat(px) / scale)
            minY = min(minY, CGFloat(py) / scale); maxY = max(maxY, CGFloat(py) / scale)
        }
        guard count > 0 else { return (0, .zero) }
        // Back to screen x for comparison with the panel frame.
        let origin = window.convertToScreen(view.convert(NSRect(x: minX, y: 0, width: maxX - minX, height: 1), to: nil))
        return (count, NSRect(x: origin.minX, y: 0, width: origin.width, height: 1))
    }

    /// The popout's message area: between its header and composer, inside its frame.
    static func popoutMessageRegion(_ window: NSWindow) throws -> (panel: NSRect, region: NSRect, right: CGFloat) {
        guard let closeNode = find(window, "thread.focus.close"), let panelNode = find(window, "thread.focus"), let title = find(window, "thread.focus.title"), let composer = find(window, "composer.field") else {
            throw Failure(description: "Popout panel, title or composer missing")
        }
        let panel = frame(of: panelNode), head = frame(of: title), field = frame(of: composer)
        try require(!panel.isEmpty && !head.isEmpty && !field.isEmpty, "Popout frames empty")
        let region = NSRect(x: panel.minX, y: field.maxY, width: panel.width, height: max(0, head.minY - field.maxY))
        // The panel's own AX frame is wider than the card, so the close button's trailing edge marks the card's right edge.
        return (panel, region, frame(of: closeNode).maxX)
    }

    /// Scrolls the popout's message list (the topmost large scroll view over the message region) to its newest end.
    static func scrollPopoutToNewest(_ window: NSWindow, region: NSRect) {
        guard let root = window.contentView else { return }
        let local = root.convert(window.convertFromScreen(region), from: nil)
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView, document.frame.height > 200,
               root.convert(scroll.bounds, from: scroll).intersection(local).height > local.height * 0.6 { best = scroll }
            view.subviews.forEach(visit)
        }
        visit(root)
        guard let scroll = best, let document = scroll.documentView else { return }
        let y = document.isFlipped ? max(0, document.bounds.height - scroll.contentView.bounds.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
    }

    static func assertPopout(_ window: NSWindow, model: AppModel, thread: String, via: String) async throws {
        try await waitFor(window, "thread.focus", "focused popout from \(via)")
        await settle()
        try require(model.focusedThread?.threadId == thread && model.focusedThread?.workspaceId == model.selectedWorkspace?.id, "\(via): the focused thread is the chosen conversation in this workspace")
        try require(model.chatInboxRoute == nil && find(window, "chat.thread.back") == nil, "\(via): no inline thread renderer")
        try require(findAll(window, "thread.focus").count == 1, "\(via): exactly one popout")
        for id in ["thread.focus.title", "thread.focus.expand", "thread.focus.close", "thread.focus.actions", "pin.toggle", "composer.field"] {
            try require(find(window, id) != nil, "\(via): popout control \(id)")
        }
    }

    static func chatPopoutCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let store = model.store, let workspace = model.selectedWorkspace else {
            throw Failure(description: "Popout check requires isolated fixture app")
        }
        UserDefaults.standard.set(true, forKey: AppMode.chatPreference)
        UserDefaults.standard.removeObject(forKey: "appearance")
        let title = "Popout entry path conversation"
        fixture.tower.postAsMember(channel: FixtureTower.generalChannel, body: title)
        model.openChannel(FixtureTower.generalChannel, in: workspace, force: true)
        var root: MessageRecord?
        for _ in 0..<100 {
            root = try await store.reader.latestMessages(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, limit: 200).first { $0.body == title }
            if root != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let root, let thread = root.threadId else { throw Failure(description: "Seeded conversation missing") }
        fixture.tower.postAsMember(channel: root.channelId, body: "Ana reply that stays flat on the left", threadId: thread)
        model.openChannel(root.channelId, in: workspace, force: true)
        await settle(); await settle()

        // MARK: Chat list entry
        model.focusedThread = nil
        model.mode = .chat
        model.selectContext(.home)
        await settle()
        try await waitFor(window, "chat.conversation.\(thread)", "Chat list row")
        try press(window, "chat.conversation.\(thread)")
        try await assertPopout(window, model: model, thread: thread, via: "Chat list")
        try require(containsText(window, "Ana reply that stays flat on the left"), "Chat list: history renders")

        // No bubble before you have written anything: Ana's messages are a flat column.
        var geometry = try popoutMessageRegion(window)
        try require(try bubblePixels(window, region: geometry.region).count == 0, "Chat list: other people's messages carry no bubble")
        let target = ChatTarget(connectionId: model.connection!.id, workspaceId: workspace.id, channelId: root.channelId, threadId: thread)
        try type(window, "Draft kept across close and reopen")
        await settle()
        try press(window, "thread.focus.close"); await settle()
        try require(model.focusedThread == nil && find(window, "thread.focus") == nil, "close dismisses the popout")
        try require(find(window, "chat.inbox.search") != nil && find(window, "chat.conversation.\(thread)") != nil, "close returns to the Chat list")
        try press(window, "chat.conversation.\(thread)")
        try await assertPopout(window, model: model, thread: thread, via: "Chat list reopen")
        let composer = try textView(window)
        try require(composer.string.contains("Draft kept across close and reopen"), "draft survives close and reopen")
        let saved = try await store.reader.draft(target)
        try require(saved?.text.contains("Draft kept across close and reopen") == true, "draft persisted")

        // Own message through the real signed composer.
        let own = "My own message in a right bubble"
        composer.selectAll(nil)
        composer.insertText(own, replacementRange: composer.selectedRange())
        await settle()
        try press(window, "composer.send")
        try await waitForText(window, own, "own message rendered", seconds: 20)
        await settle(); await settle()
        geometry = try popoutMessageRegion(window)
        let wide = try bubblePixels(window, region: geometry.region)
        try snapshot(window, model: model, name: "popout-chat-list-light-wide")
        try require(wide.count > 200, "own message is drawn in a bubble (\(wide.count) fill pixels)")
        try require(wide.box.maxX > geometry.right - 120 && wide.box.minX > geometry.panel.minX + 40, "own bubble sits at the right edge, clear of the left column (bubble \(wide.box.minX)-\(wide.box.maxX), card right \(geometry.right))")
        try require(containsText(window, "Ana reply that stays flat on the left"), "other messages still render")
        try require(find(window, "message.actions") != nil, "message actions remain")

        // MARK: Appearance, narrow and enlarged text
        for appearance in ["dark", "light"] {
            UserDefaults.standard.set(appearance, forKey: "appearance"); await settle(); await settle()
            geometry = try popoutMessageRegion(window)
            scrollPopoutToNewest(window, region: geometry.region); await settle()
            try require(try bubblePixels(window, region: geometry.region).count > 200, "\(appearance): own bubble drawn")
            try snapshot(window, model: model, name: "popout-\(appearance)-wide")
            window.setContentSize(NSSize(width: 900, height: 650)); await settle(); await settle()
            geometry = try popoutMessageRegion(window)
            scrollPopoutToNewest(window, region: geometry.region); await settle()
            let narrow = try bubblePixels(window, region: geometry.region)
            try require(narrow.count > 100 && narrow.box.minX > geometry.panel.minX + 40, "\(appearance) narrow: own bubble drawn inside the popout")
            try snapshot(window, model: model, name: "popout-\(appearance)-narrow")
            TextScale.shared.reset(); for _ in 0..<5 { TextScale.shared.increase() }
            await settle()
            // Re-enter at the enlarged size; the open list stays at the top of a taller layout, so read the newest end.
            try press(window, "thread.focus.close"); await settle()
            try press(window, "chat.conversation.\(thread)")
            try await assertPopout(window, model: model, thread: thread, via: "Chat list at 175% text")
            await settle(); await settle()
            geometry = try popoutMessageRegion(window)
            scrollPopoutToNewest(window, region: geometry.region); await settle()
            try snapshot(window, model: model, name: "popout-\(appearance)-narrow-text175")
            try require(try bubblePixels(window, region: geometry.region).count > 100, "\(appearance) enlarged text: own bubble drawn")
            TextScale.shared.reset()
            window.setContentSize(NSSize(width: 1360, height: 860)); await settle()
        }
        UserDefaults.standard.removeObject(forKey: "appearance"); await settle()
        try press(window, "thread.focus.expand"); await settle()
        try require(find(window, "thread.focus.close") != nil, "expansion keeps the close control")
        try press(window, "thread.focus.expand"); await settle()
        try press(window, "thread.focus.close"); await settle()
        try require(model.focusedThread == nil, "closed after expand")

        // MARK: Deck entry reaches the same container
        model.mode = .deck
        model.selectContext(.home)
        await settle(); await settle()
        var row: NSObject?
        for _ in 0..<50 {
            row = findAll(window, "home.latest.chat").first { (value($0, "AXDescription") as? String)?.contains(title) == true }
            if row != nil { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard let row else { throw Failure(description: "Deck has no row for the seeded conversation") }
        let press = NSSelectorFromString("accessibilityPerformPress")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        try require(row.responds(to: press) && unsafeBitCast(row.method(for: press), to: Action.self)(row, press), "Deck row press")
        try await assertPopout(window, model: model, thread: thread, via: "Deck")
        try require(containsText(window, own), "Deck: same history including your bubble")
        geometry = try popoutMessageRegion(window)
        let deckBubble = try bubblePixels(window, region: geometry.region)
        try require(deckBubble.count > 200 && deckBubble.box.maxX > geometry.right - 120, "Deck: identical right-aligned own bubble")
        try snapshot(window, model: model, name: "popout-deck-wide")
        try Self.press(window, "thread.focus.close"); await settle()
        try require(model.focusedThread == nil, "Deck popout closes")
        print("PASS chat popout: Chat list and Deck rows open the same single focused popout, history, draft across reopen, own right-aligned bubble light/dark/narrow/175% text, expand/close kept")
    }
}
#endif
