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

    /// Your own rows: the avatar, status dot and actions menu form one aligned strip clear of the bubble, with real hit targets.
    static func assertOwnCluster(_ window: NSWindow, model: AppModel, bubbleMaxX: CGFloat, label: String, standalone: Bool = false) throws {
        guard let me = model.identity.npub else { throw Failure(description: "No identity for cluster check") }
        let geometry = standalone ? (panel: window.frame, region: window.frame, right: window.frame.maxX) : try popoutMessageRegion(window)
        let visible: (NSRect) -> Bool = { !$0.isEmpty && $0.midY > geometry.region.minY && $0.midY < geometry.region.maxY }
        let avatars = findAll(window, "chat.avatar." + me).map(frame(of:)).filter(visible)
            // The channel participants strip under the title also uses these avatar ids; message rows start below it.
            .filter { standalone || $0.maxY < geometry.region.maxY - 60 }
        let actions = findAll(window, "message.actions").map(frame(of:)).filter(visible)
        let dots = (findAll(window, "message.sync.synced") + findAll(window, "message.sync.pending")).map(frame(of:)).filter(visible)
        try require(!avatars.isEmpty && !actions.isEmpty && !dots.isEmpty, "\(label): own avatar, menu and status dot are exposed (\(avatars.count)/\(actions.count)/\(dots.count))")
        print("CLUSTER_ALL \(label) avatars \(avatars) menus \(actions) dots \(dots) region \(geometry.region)")
        for avatar in avatars {
            guard let menu = actions.min(by: { abs($0.midY - avatar.midY) < abs($1.midY - avatar.midY) }),
                  let dot = dots.min(by: { abs($0.midY - avatar.midY) < abs($1.midY - avatar.midY) }) else { continue }
            print("CLUSTER \(label) avatar \(avatar) dot \(dot) menu \(menu) bubbleMaxX \(bubbleMaxX)")
            try require(abs(menu.midY - avatar.midY) <= 2, "\(label): menu is centred on the avatar (\(menu.midY) vs \(avatar.midY))")
            try require(abs(dot.midY - avatar.midY) <= 3, "\(label): status dot is centred on the avatar (\(dot.midY) vs \(avatar.midY))")
            try require(!avatar.intersects(menu) && !avatar.intersects(dot) && !dot.intersects(menu), "\(label): avatar, dot and menu do not overlap")
            try require(dot.minX >= avatar.maxX + 4 && menu.minX >= dot.maxX, "\(label): order avatar, dot, menu with clear gaps")
            try require(menu.width >= 24 && menu.height >= 24 && avatar.width >= 30, "\(label): hit targets keep their size (menu \(menu.size), avatar \(avatar.size))")
            try require(bubbleMaxX < avatar.minX - 4 && avatar.minX - bubbleMaxX < 40, "\(label): bubble sits close beside the avatar (gap \(avatar.minX - bubbleMaxX))")
            try require(menu.maxX <= geometry.right + 8, "\(label): menu stays inside the card")
        }
    }

    /// Real clicks on the own row's menu and avatar: the menu opens with the own-message actions, the avatar opens the profile card.
    static func pressOwnCluster(_ window: NSWindow, model: AppModel) async throws {
        guard let me = model.identity.npub else { throw Failure(description: "No identity") }
        let geometry = try popoutMessageRegion(window)
        func ownNodes(_ id: String) -> [NSObject] { findAll(window, id).filter { let f = frame(of: $0); return !f.isEmpty && f.midY > geometry.region.minY && f.midY < geometry.region.maxY } }
        guard let avatar = ownNodes("chat.avatar." + me).last else { throw Failure(description: "No own avatar") }
        let avatarFrame = frame(of: avatar)
        guard let menu = ownNodes("message.actions").min(by: { abs(frame(of: $0).midY - avatarFrame.midY) < abs(frame(of: $1).midY - avatarFrame.midY) }) else { throw Failure(description: "No own menu") }
        let titles = MacRegressionMemory<[String]>()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            let tracked = MacRegressionMemory<NSMenu>(); tracked.save(note.object as? NSMenu)
            MainActor.assumeIsolated {
                let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
                    MainActor.assumeIsolated { titles.save(tracked.load()?.items.map(\.title)); tracked.load()?.cancelTracking() }
                }
                RunLoop.main.add(timer, forMode: .eventTracking); RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let menuFrame = frame(of: menu)
        try sendClick(window, point: window.convertPoint(fromScreen: NSPoint(x: menuFrame.midX, y: menuFrame.midY)))
        await settle()
        let opened = titles.load() ?? []
        try require(opened.contains("Edit") && opened.contains("Delete message") && opened.contains("Copy message"), "own menu opens with own-message actions (\(opened))")
        try sendClick(window, point: window.convertPoint(fromScreen: NSPoint(x: avatarFrame.midX, y: avatarFrame.midY)))
        await settle()
        guard let sheet = window.attachedSheet else { throw Failure(description: "Own avatar click did not open the profile card") }
        try await waitFor(sheet, "chat.profile.done", "profile card")
        try require(containsText(sheet, me), "profile card shows own npub")
        try press(sheet, "chat.profile.done"); await settle()
        try require(window.attachedSheet == nil, "profile card closes")
        print("PASS own cluster presses: menu opened \(opened.count) actions, avatar opened own profile")
    }

    /// Real MessageCell rows for your own messages, with and without a distinct thread title above the row (the title label and
    /// reply bar sit around the row): the avatar, dot and menu must stay one aligned strip beside the bubble in every variant.
    static func ownRowAlignmentCheck(model: AppModel) async throws {
        guard let store = model.store, let connection = model.connection, let workspace = model.selectedWorkspace, let me = model.identity.npub else {
            throw Failure(description: "Alignment check requires the isolated fixture identity")
        }
        let directory = try await store.reader.people(connectionId: connection.id, workspaceId: workspace.id)
        let bodies = ["Short own root", "Own root line one\nown root line two\nown root line three"]
        let thread = "f1c7bbbb-0000-4000-8000-000000000001"
        var checked = 0
        // The standalone host does not apply the app's appearance preference, so these run in the system appearance;
        // light/dark are covered on the popout above.
        for appearance in ["system"] {
            for titled in [true, false] {
                for (index, body) in bodies.enumerated() {
                    for scale in [0, 5] {
                        TextScale.shared.reset(); for _ in 0..<scale { TextScale.shared.increase() }
                        let message = try MessageRecord(raw: JSONSerialization.data(withJSONObject: [
                            "id": "f1c7aaaa-0000-4000-8000-0000000001\(index)\(titled ? 1 : 0)", "workspace_id": workspace.id,
                            "channel_id": FixtureTower.generalChannel, "thread_id": thread, "sender_npub": me, "body": body,
                            "created_at": "2026-11-29T00:00:00Z", "row_version": 1
                        ]))
                        let label = "\(appearance) \(titled ? "distinct-title" : "no-title") \(index == 0 ? "short" : "multiline") \(scale == 0 ? "100%" : "175%") text"
                        let testWindow = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 900, height: 700), styleMask: [.titled, .closable], backing: .buffered, defer: false)
                        testWindow.isReleasedWhenClosed = false
                        testWindow.contentView = NSHostingView(rootView: VStack(spacing: 0) {
                            MessageCell(message: message, people: directory, workspace: workspace, extras: MessageExtras(),
                                        route: .thread(workspaceId: workspace.id, channelId: FixtureTower.generalChannel, threadId: thread),
                                        replyCount: 2, threadTitle: titled ? "A different thread title" : body)
                            Spacer()
                        }.environment(model).frame(width: 900, height: 700).background(Amb.background))
                        testWindow.makeKeyAndOrderFront(nil)
                        defer { testWindow.close() }
                        await settle(); await settle()
                        let titleShown = containsText(testWindow, "A different thread title")
                        try require(titleShown == titled, "\(label): thread title label \(titled ? "shown" : "hidden") (\(titleShown))")
                        let bubble = try bubblePixels(testWindow, region: testWindow.frame)
                        try require(bubble.count > 100, "\(label): own bubble drawn")
                        if scale == 0 { try snapshot(testWindow, model: model, name: "alignment-\(label.replacingOccurrences(of: " ", with: "-"))") }
                        try assertOwnCluster(testWindow, model: model, bubbleMaxX: bubble.box.maxX, label: label, standalone: true)
                        checked += 1
                    }
                }
            }
        }
        TextScale.shared.reset(); UserDefaults.standard.removeObject(forKey: "appearance")
        print("PASS own row alignment: \(checked) real MessageCell variants (distinct title and none, short and multiline, 100%/175% text) keep avatar, dot and menu aligned")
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
        try require(wide.box.maxX > geometry.right - 170 && wide.box.minX > geometry.panel.minX + 40, "own bubble sits at the right edge, clear of the left column (bubble \(wide.box.minX)-\(wide.box.maxX), card right \(geometry.right))")
        try assertOwnCluster(window, model: model, bubbleMaxX: wide.box.maxX, label: "short wide")
        // A multiline own message: the cluster stays aligned to the avatar at the top of a taller bubble.
        let multiline = try textView(window)
        multiline.insertText("Line one of my multiline message\nLine two stays inside the same bubble\nLine three ends it", replacementRange: multiline.selectedRange())
        await settle()
        try press(window, "composer.send")
        try await waitForText(window, "Line three ends it", "multiline own message rendered", seconds: 20)
        await settle(); await settle()
        geometry = try popoutMessageRegion(window)
        scrollPopoutToNewest(window, region: geometry.region); await settle()
        let tall = try bubblePixels(window, region: geometry.region)
        try assertOwnCluster(window, model: model, bubbleMaxX: tall.box.maxX, label: "multiline wide")
        try await pressOwnCluster(window, model: model)
        try require(containsText(window, "Ana reply that stays flat on the left"), "other messages still render")
        try require(find(window, "message.actions") != nil, "message actions remain")

        // MARK: Appearance, narrow and enlarged text
        for appearance in ["dark", "light"] {
            UserDefaults.standard.set(appearance, forKey: "appearance"); await settle(); await settle()
            geometry = try popoutMessageRegion(window)
            scrollPopoutToNewest(window, region: geometry.region); await settle()
            let wideLoop = try bubblePixels(window, region: geometry.region)
            try require(wideLoop.count > 200, "\(appearance): own bubble drawn")
            try assertOwnCluster(window, model: model, bubbleMaxX: wideLoop.box.maxX, label: "\(appearance) wide")
            try snapshot(window, model: model, name: "popout-\(appearance)-wide")
            window.setContentSize(NSSize(width: 900, height: 650)); await settle(); await settle()
            geometry = try popoutMessageRegion(window)
            scrollPopoutToNewest(window, region: geometry.region); await settle()
            let narrow = try bubblePixels(window, region: geometry.region)
            try require(narrow.count > 100 && narrow.box.minX > geometry.panel.minX + 40, "\(appearance) narrow: own bubble drawn inside the popout")
            try assertOwnCluster(window, model: model, bubbleMaxX: narrow.box.maxX, label: "\(appearance) narrow")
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
            let big = try bubblePixels(window, region: geometry.region)
            try require(big.count > 100, "\(appearance) enlarged text: own bubble drawn")
            try assertOwnCluster(window, model: model, bubbleMaxX: big.box.maxX, label: "\(appearance) 175% text")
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
        try require(deckBubble.count > 200 && deckBubble.box.maxX > geometry.right - 170, "Deck: identical right-aligned own bubble")
        try snapshot(window, model: model, name: "popout-deck-wide")
        try Self.press(window, "thread.focus.close"); await settle()
        try require(model.focusedThread == nil, "Deck popout closes")
        try await ownRowAlignmentCheck(model: model)
        print("PASS chat popout: Chat list and Deck rows open the same single focused popout, history, draft across reopen, own right-aligned bubble light/dark/narrow/175% text, expand/close kept")
    }
}
#endif
