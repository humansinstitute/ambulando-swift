#if DEBUG
import AppKit
import AmbulandoCore

extension MacThreadRegression {
    static func briefingCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let sample = fixture.tower.briefing else { throw Failure(description: "Briefing check requires isolated Test fixture") }
        func text(_ id: String) -> String {
            guard let node = find(window, id) else { return "" }
            return (value(node, "AXValue") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (value(node, "AXDescription") as? String) ?? ""
        }
        func wait(_ name: String, _ predicate: () -> Bool) async throws {
            let until = Date().addingTimeInterval(20)
            while !predicate() {
                guard Date() < until else { throw Failure(description: "Timed out waiting for briefing \(name); error=\(text("home.briefing.error"))") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func above(_ window: NSWindow, _ first: String, _ second: String) throws -> Bool {
            guard let a = find(window, first), let b = find(window, second) else {
                throw Failure(description: "Missing Home layout section")
            }
            return frame(of: a).minY >= frame(of: b).maxY
        }
        func enabled(_ id: String) -> Bool {
            guard let node = find(window, id) else { return false }
            let selector = NSSelectorFromString("isAccessibilityEnabled")
            typealias Read = @convention(c) (AnyObject, Selector) -> Bool
            return node.responds(to: selector) && unsafeBitCast(node.method(for: selector), to: Read.self)(node, selector)
        }
        func refresh() async throws {
            try await wait("refresh ready") { enabled("home.briefing.refresh") }
            let previousReads = sample.paths.count
            try press(window, "home.briefing.refresh")
            try await wait("refresh completed") { (fixture.tower.offline ? find(window, "home.briefing.error") != nil : sample.paths.count > previousReads) && enabled("home.briefing.refresh") }
        }
        // Captures contain synthetic fixture prose and use the runner's task-owned ignored directory.
        func capture(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["AMBULANDO_BRIEFING_CAPTURE"],
                  let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: URL(fileURLWithPath: path + "-" + name + ".png"))
            }
        }
        print("BRIEFING_FIXTURE_DIRECTORY \(fixture.directory.path)"); fflush(stdout)
        // Initial fixture hydration invalidates private-content epochs. Move off Deck briefly while setup settles.
        model.show(.tasks)
        guard let store = model.store else { throw Failure(description: "Missing fixture store") }
        var epoch = try await store.reader.state("local-content.epoch")
        var stableSince = Date()
        let setupDeadline = Date().addingTimeInterval(20)
        while Date().timeIntervalSince(stableSince) < 1 {
            guard Date() < setupDeadline else { throw Failure(description: "Fixture access hydration did not settle") }
            try await Task.sleep(for: .milliseconds(200))
            let next = try await store.reader.state("local-content.epoch")
            if next != epoch { epoch = next; stableSince = Date() }
        }
        window.setContentSize(NSSize(width: 1320, height: 1000)); model.showWorkspaceHome()
        try await wait("published paragraphs") { find(window, "home.briefing.paragraph") != nil }
        try await wait("saved goals preserved") { find(window, "home.goal") != nil && find(window, "deck.activity") != nil }
        for id in ["source", "coverage", "link", "fact"] {
            try require(find(window, "home.briefing.\(id)") == nil, "normal briefing excludes \(id)")
        }
        try require(find(window, "home.briefing.privacy") != nil, "briefing displays discreet Only you indicator")
        func paragraphs(_ object: Any, depth: Int = 0) -> Int {
            guard depth < 60 else { return 0 }
            return (value(object, "AXIdentifier") as? String == "home.briefing.paragraph" ? 1 : 0)
                + children(object).reduce(0) { $0 + paragraphs($1, depth: depth + 1) }
        }
        try require(paragraphs(window) == 2, "saved two-paragraph briefing is complete")
        try require(try above(window, "home.briefing", "home.goals"), "wide briefing sits above goals")
        try require(try above(window, "home.briefing", "deck.activity"), "wide briefing sits above latest updates")
        let activityFrame = frame(of: find(window, "deck.activity")!)
        let goalsFrame = frame(of: find(window, "home.goals")!)
        try require(goalsFrame.minX > activityFrame.minX, "wide goals sit beside latest updates in supporting column")
        try capture("wide")
        let next = find(window, "home.briefing.next")!
        let enabledSelector = NSSelectorFromString("isAccessibilityEnabled")
        typealias Enabled = @convention(c) (AnyObject, Selector) -> Bool
        guard next.responds(to: enabledSelector) else { throw Failure(description: "Next-day control has no enabled state") }
        try require(!unsafeBitCast(next.method(for: enabledSelector), to: Enabled.self)(next, enabledSelector), "history stops at today")
        try press(window, "home.briefing.previous")
        try await wait("history") { !text("home.briefing.day").contains("Today") && find(window, "home.briefing.paragraph") != nil }
        let historicalDay = text("home.briefing.day"), historicalParagraph = text("home.briefing.paragraph")
        sample.missingToday = true; try await refresh()
        try await wait("selected history after refresh") { enabled("home.briefing.refresh") && find(window, "home.briefing.paragraph") != nil }
        try require(text("home.briefing.day") == historicalDay && text("home.briefing.paragraph") == historicalParagraph, "refresh retains historical date and writing when today is absent")
        try require(find(window, "home.briefing.fact") == nil, "historical writing excludes present-day goal facts")
        try press(window, "home.briefing.next")
        try await wait("today") { text("home.briefing.day").contains("Today") }
        try await refresh()
        try await wait("missing today") { find(window, "home.briefing.stale") != nil && find(window, "home.briefing.paragraph") == nil }
        try press(window, "home.briefing.stale")
        try await wait("latest saved history") { text("home.briefing.day") == historicalDay && find(window, "home.briefing.paragraph") != nil }
        sample.missingToday = false; try await refresh()
        try await wait("history retained after new today") { enabled("home.briefing.refresh") && text("home.briefing.day") == historicalDay }
        try press(window, "home.briefing.next")
        try await wait("restored") { find(window, "home.briefing.paragraph") != nil }
        fixture.tower.offline = true; try await refresh()
        try await wait("cached offline") { find(window, "home.briefing.error") != nil && find(window, "home.briefing.cached") != nil }
        try require(find(window, "home.briefing.paragraph") != nil, "offline keeps explicitly cached verified writing")
        fixture.tower.offline = false; sample.unsafe = true; try await refresh()
        try await wait("access withdrawn") { find(window, "home.briefing.paragraph") == nil && text("home.briefing.error").contains("private access") }
        sample.unsafe = false; try await refresh()
        try await wait("access restored") { find(window, "home.briefing.paragraph") != nil }
        window.setContentSize(NSSize(width: 820, height: 1000))
        try await Task.sleep(for: .milliseconds(500))
        try require(find(window, "home.briefing.paragraph") != nil && find(window, "home.briefing.refresh") != nil, "narrow Home keeps writing and refresh accessible")
        try await wait("narrow refresh settled") { enabled("home.briefing.refresh") && find(window, "home.briefing.cached") == nil }
        try require(try above(window, "home.briefing", "deck.activity"), "narrow order places briefing above activity")
        try capture("narrow")
        model.selectWorkspace(FixtureTower.lab); model.showWorkspaceHome()
        try await wait("other workspace isolation") { model.selectedWorkspace?.id == FixtureTower.lab && find(window, "home.briefing.paragraph") == nil }
        print("PASS briefing: real SwiftUI private reader, paragraph-only presentation, wide alignment and narrow order, bounded dated history retained across refresh and new-today arrival, missing-today stale link, offline verified cache, unsafe access clears writing, recovery, goal cards preserved, narrow Home, workspace isolation")
    }
}
#endif
