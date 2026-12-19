#if DEBUG
import AppKit
import SwiftUI
import AmbulandoCore

/// The Goals page (Home-style cards, every goal shown, "New goal", agent access in a sheet) against the sample Goals
/// space (`-AmbulandoFixtureGoals`). Real window pixels are rendered at each state and emitted as `SNAPSHOT_BASE64`.
extension MacThreadRegression {
    static func goalsOverviewCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let tower = model.fixture?.tower.goals,
              let workspace = model.selectedWorkspace else {
            throw Failure(description: "Goals overview check requires the isolated Test app with -AmbulandoFixtureGoals")
        }
        let keys = ["goals.view.", "goals.outcome."].map { $0 + (model.selectedWorkspaceBoundary?.id ?? "") }
        let defaults = UserDefaults.standard
        let old = keys.map { defaults.string(forKey: $0) }
        keys.forEach { defaults.removeObject(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { defaults.set(value, forKey: key) } }
        let capturePause = Double(ProcessInfo.processInfo.environment["AMBULANDO_CAPTURE_PAUSE"] ?? "") ?? 2.0
        print("GOALS_FIXTURE_DIRECTORY \(model.fixture!.directory.path)"); fflush(stdout)
        let savedAppearance = UserDefaults.standard.string(forKey: "appearance")
        defer {
            if let savedAppearance { UserDefaults.standard.set(savedAppearance, forKey: "appearance") }
            else { UserDefaults.standard.removeObject(forKey: "appearance") }
        }
        UserDefaults.standard.set("light", forKey: "appearance")
        func capture(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(500))
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(description: "Cannot render window") }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure(description: "Cannot encode \(name)") }
            print("RENDER \(name) \(rep.pixelsWide)x\(rep.pixelsHigh)")
            print("SNAPSHOT_BASE64 \(name) \(png.base64EncodedString())"); fflush(stdout)
            try await Task.sleep(for: .seconds(capturePause))
        }
        func wait(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(seconds)
            while !condition() {
                guard Date() < end else { throw Failure(description: "Timed out waiting for \(what)") }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        func all(_ id: String) -> [NSObject] { findAll(window, id) }
        func label(_ node: NSObject) -> String { (value(node, "AXDescription") as? String) ?? "" }
        func resize(_ width: CGFloat, _ height: CGFloat) async throws {
            window.setContentSize(NSSize(width: width, height: height))
            try await Task.sleep(for: .milliseconds(700))
        }
        /// Distinct card columns and whether every card lies fully inside the window.
        func layout() -> (columns: Int, inside: Bool, minWidth: CGFloat) {
            let frames = all("goals.card").map { frame(of: $0) }
            let bounds = window.frame
            let columns = Set(frames.map { Int(($0.minX / 8).rounded()) }).count
            return (columns, frames.allSatisfy { !$0.isEmpty && $0.minX >= bounds.minX - 1 && $0.maxX <= bounds.maxX + 1 }, frames.map(\.width).min() ?? 0)
        }
        func openGoals() async throws {
            model.push(.goals(workspaceId: workspace.id), in: .deck)
            try await wait("Goals page") { find(window, "goals.list") != nil }
        }

        try await resize(1700, 1000)
        try await openGoals()
        try await wait("all five active goals") { all("goals.card").count == 5 }
        if ProcessInfo.processInfo.arguments.contains("-AmbulandoBoardInputCheck") {
            try checkFilteredImport()
            try press(window, "goals.tree")
            try await checkBoardInput(window, model: model)
            try await checkSplitLinks(window, model: model, tower: tower, workspace: workspace)
            return
        }
        let wide = layout()
        print("LAYOUT wide columns=\(wide.columns) inside=\(wide.inside) minCardWidth=\(Int(wide.minWidth))")
        try require(wide.columns >= 3 && wide.inside, "a wide window lays the five goals out in three or more columns, all inside the window")
        try require(find(window, "goals.summary") != nil, "page shows its summary")
        try require(find(window, "home.goals.showAll") == nil, "Goals has no Show all cap")
        let order = all("goals.card").map(label)
        print("GOALS_ORDER \(order)")
        try require(order[0].hasPrefix("Ship Ambulando") && order[1].hasPrefix("Run a half marathon") && order[2].hasPrefix("Learn to sail")
                    && order[3].hasPrefix("Read twelve books") && order[4].hasPrefix("Tidy the garden"), "goals are in focus order, none dimmed or capped")
        try require(!order.contains { $0.contains("Out of focus") }, "no goal is marked out of focus on this page")
        try require(find(window, "goals.new") != nil && find(window, "goals.access") != nil, "New goal and Agent access are both visible controls")
        try require(find(window, "goals.access.sheet") == nil, "agent access is not on the page itself")
        try await capture("goals-wide")

        try await resize(1320, 900)
        try await wait("two columns") { layout().columns >= 2 }
        let mid = layout()
        print("LAYOUT mid columns=\(mid.columns) inside=\(mid.inside)")
        try require(mid.columns >= 2 && mid.inside, "a mid-width window uses two columns")
        try await capture("goals-mid")

        try await resize(820, 1000)
        try await wait("one column") { layout().columns == 1 }
        let narrow = layout()
        print("LAYOUT narrow columns=\(narrow.columns) inside=\(narrow.inside) minCardWidth=\(Int(narrow.minWidth))")
        try require(narrow.columns == 1 && narrow.inside && all("goals.card").count == 5, "a narrow window stacks every goal in one column inside the window")
        try await capture("goals-narrow")
        try await resize(600, 900)
        try await wait("one column at minimum width") { layout().columns == 1 }
        let controls = ["goals.new", "goals.access"].compactMap { find(window, $0) }.map { frame(of: $0) }
        let narrowest = layout()
        print("LAYOUT narrowest window=\(Int(window.frame.width)) inside=\(narrowest.inside) controls=\(controls)")
        try require(controls.count == 2 && controls.allSatisfy { $0.minX >= window.frame.minX - 1 && $0.maxX <= window.frame.maxX + 1 }, "New goal and Agent access stay inside the narrowest window")
        try await capture("goals-narrowest")

        // Dark appearance, through the app's own setting.
        try await resize(1320, 900)
        UserDefaults.standard.set("dark", forKey: "appearance")
        try await Task.sleep(for: .milliseconds(800))
        try await capture("goals-dark")
        UserDefaults.standard.set("light", forKey: "appearance")
        try await Task.sleep(for: .milliseconds(600))

        // Agent access: a secondary sheet with the same grants as before.
        let goals = model.goalsModel(for: workspace)
        let grantsBefore: [String] = {
            if case .ready(_, let agents) = goals?.space { return agents.map { "\($0.member.actorId)=\($0.access != nil)" } }
            return []
        }()
        try require(!grantsBefore.isEmpty, "the sample space has agents to choose from")
        let saves = tower.acceptedSaves, requests = tower.requestCount
        try press(window, "goals.access")
        try await wait("access sheet") { window.attachedSheet.map { find($0, "goals.access.sheet") != nil } ?? false }
        let sheet = window.attachedSheet!
        try await Task.sleep(for: .milliseconds(500))
        let rep = sheet.contentView.flatMap { v in v.bitmapImageRepForCachingDisplay(in: v.bounds).map { r in v.cacheDisplay(in: v.bounds, to: r); return r } }
        if let png = rep?.representation(using: .png, properties: [:]) { print("SNAPSHOT_BASE64 goals-access-sheet \(png.base64EncodedString())"); fflush(stdout) }
        try await Task.sleep(for: .seconds(capturePause))
        try press(sheet, "goals.access.done")
        try await wait("access sheet closed") { window.attachedSheet == nil }
        let grantsAfter: [String] = {
            if case .ready(_, let agents) = goals?.space { return agents.map { "\($0.member.actorId)=\($0.access != nil)" } }
            return []
        }()
        try require(grantsAfter == grantsBefore && tower.acceptedSaves == saves, "opening and closing agent access changes no grant")
        print("ACCESS agents=\(grantsBefore.count) grants=\(grantsAfter) tower-saves-unchanged=true requests+\(tower.requestCount - requests)")

        // A card opens its own goal.
        let target = all("goals.card").first { label($0).hasPrefix("Learn to sail") }
        try require(target != nil, "Learn to sail has a card")
        let perform = NSSelectorFromString("accessibilityPerformPress")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        _ = unsafeBitCast(target!.method(for: perform), to: Action.self)(target!, perform)
        try await wait("goal detail") { find(window, "goal.detail") != nil }
        try await Task.sleep(for: .milliseconds(800))
        guard case .goal(_, let openedId) = model.deckPath.last else { throw Failure(description: "Card did not push a goal") }
        try require(tower.goal(openedId)?.name == "Learn to sail", "the card opened its own goal (\(tower.goal(openedId)?.name ?? "nil"))")
        try await capture("goals-card-detail")
        model.popToRoot(.deck)
        try await openGoals()
        try await wait("cards again") { all("goals.card").count == 5 }

        // New goal through the existing form's Create goal control; it opens the new goal and joins the page.
        let before = tower.goalIds(status: .active).count
        try press(window, "goals.new")
        try await wait("goal form") { window.attachedSheet.map { find($0, "goal.form.name") != nil } ?? false }
        let form = window.attachedSheet!
        form.makeKey()
        try await Task.sleep(for: .milliseconds(500))
        func typeText(_ text: String) async throws {
            for ch in text { try postKey(form, key: String(ch), code: ch == " " ? 49 : 0, modifiers: ch.isUppercase ? .shift : []) }
            try await Task.sleep(for: .milliseconds(400))
        }
        try await typeText("A goal with a deliberately long name that wraps across several lines so the card must stay readable")
        try postKey(form, key: "\r", code: 36, modifiers: [])
        try await Task.sleep(for: .milliseconds(300))
        try await typeText("Created from the plus button")
        if let view = form.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                print("SNAPSHOT_BASE64 goals-new-form \(png.base64EncodedString())"); fflush(stdout)
            }
        }
        try press(form, "goal.form.save")
        try await wait("goal saved") { window.attachedSheet == nil && tower.goalIds(status: .active).count == before + 1 }
        try await wait("new goal opened") { find(window, "goal.detail") != nil }
        model.popToRoot(.deck)
        try await openGoals()
        try await wait("six cards") { all("goals.card").count == 6 }
        try require(all("goals.card").contains { label($0).hasPrefix("A goal with a deliberately long name") }, "the new goal is on the page")
        try await resize(820, 1000)
        try await wait("narrow with long title") { layout().columns == 1 }
        try await capture("goals-narrow-long-title")
        try await resize(1320, 900)

        // Empty: every goal removed.
        for id in tower.goalIds(status: .active) + tower.goalIds(status: .completed) + tower.goalIds(status: .archived) { tower.softDelete(id) }
        await goals?.refresh()
        try await wait("empty Goals") { find(window, "goals.empty") != nil && all("goals.card").isEmpty }
        try require(find(window, "goals.new") != nil, "New goal stays available with no goals")
        try await capture("goals-empty-wide")
        try await resize(820, 1000)
        try await capture("goals-empty-narrow")
        try press(window, "goals.empty.new")
        try await wait("form from the empty state") { window.attachedSheet.map { find($0, "goal.form.name") != nil } ?? false }
        try postKey(window.attachedSheet!, key: "\u{1b}", code: 53, modifiers: [])
        try await wait("form closed") { window.attachedSheet == nil }
        print("PASS goals overview: every goal as a Home card with no cap, three-plus columns wide / two mid / one narrow, none outside the window, focus order kept, New goal and Agent access controls, access in a sheet with grants unchanged, a card opens its own goal, plus creates through the existing form and a long title stays readable, empty state with New goal")
    }
}

private final class BoardGestureEvent: NSEvent, @unchecked Sendable {
    var target: NSWindow?
    var location = CGPoint.zero
    var kind = NSEvent.EventType.scrollWheel
    var precise = false
    override var window: NSWindow? { target }
    var number = 0
    override var windowNumber: Int { number }
    override var locationInWindow: NSPoint { location }
    override var type: NSEvent.EventType { kind }
    override var scrollingDeltaY: CGFloat { precise ? -12 : 1 }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var momentumPhase: NSEvent.Phase { [] }
    override var phase: NSEvent.Phase { [] }
    override var magnification: CGFloat { 0.25 }
}

extension MacThreadRegression {
    static func checkFilteredImport() throws {
        let workspace = UUID().uuidString.lowercased()
        func row(_ completed: Bool) throws -> GoalDocument {
            let raw = ["workspace_id": workspace, "channel_id": UUID().uuidString.lowercased(),
                       "id": UUID().uuidString.lowercased()]
            let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: raw))
            var goal = Goal(name: "Output", description: "Test")
            if completed { goal.status = .completed }
            return GoalDocument(file: file, versionId: "1", goal: goal, storage: .relational)
        }
        let a = try row(false), b = try row(true)
        let choices = [a, b].goalChoices
        try require(Set(choices.map(\.label)).count == 2, "duplicate names have distinct labels")
        try require(GoalSearchButton.matches(choices, "").count == 2 &&
                    GoalSearchButton.matches(choices, String(b.id.prefix(8))).map(\.id) == [b.id] &&
                    GoalSearchButton.matches(choices, "missing").isEmpty, "live suggestions, narrowing and empty state")
        let matches = [a, b].filter { GoalBoardFilter.completed.matches($0.id, goal: $0.goal, graph: nil) }
        func destination(_ id: String?, _ rows: [GoalDocument]) -> String? {
            GoalPlanImportView.destination(selected: id, matching: rows, filtered: true, workspace: workspace,
                                           channels: [a.file.channelId, b.file.channelId], personal: a.file.channelId)
        }
        try require(destination(a.id, matches) == nil && destination(a.id, []) == nil &&
                    destination(nil, []) == nil && destination(b.id, matches) == b.file.channelId,
                    "filtered import only targets an explicitly selected matching goal")
    }

    static func checkSplitLinks(_ window: NSWindow, model: AppModel, tower: SampleGoalsTower, workspace: WorkspaceRecord) async throws {
        guard let goals = model.goalsModel(for: workspace) else { throw Failure(description: "No sample goals") }
        func seed(_ x: Double, _ predecessors: Set<String>) throws -> String {
            let goal = Goal(name: "Swarming", description: "Split fixture")
            var tree = try GoalTree(goal)
            tree.x = x
            tree.y = -600
            tree.predecessors = predecessors
            return tower.seed(try tree.applying(to: goal))
        }
        let a = try seed(-600, []), b = try seed(0, []), c = try seed(800, [a, b])
        let release = Goal(name: "Publish", description: "Outcome fixture")
        var output = try GoalTree(release)
        output.predecessors = [c]
        output.deliverable = true
        _ = tower.seed(try output.applying(to: release))
        await goals.refresh()
        UserDefaults.standard.removeObject(forKey: "goals.view." + goals.boundary.id)
        let overview = GoalsOverview(goals: goals, workspace: workspace, newGoal: {}).environment(model)
        window.contentView = NSHostingView(rootView: overview)
        try await Task.sleep(for: .milliseconds(700))
        try require(find(window, "goals.outcome") != nil, "Focus opens the marked output")
        try press(window, "goals.expand")
        try await Task.sleep(for: .milliseconds(300))
        try require(findAll(window, "goals.branch").count == 3, "Expand reveals both branches")
        try press(window, "goals.hide")
        try await Task.sleep(for: .milliseconds(250))
        try press(window, "goals.hide")
        try press(window, "goals.switch")
        try await Task.sleep(for: .milliseconds(300))
        try require(UserDefaults.standard.string(forKey: "goals.outcome." + goals.boundary.id) != nil, "Choice persisted")
        try press(window, "goals.full")
        try await Task.sleep(for: .milliseconds(450))
        try require(window.contentView.flatMap(findBoard) != nil, "Full board opens Tree")
        print("PASS outcome, branch expansion, visibility toggle, saved choice and Full board")
        let docs = goals.goals.filter { [a, b, c].contains($0.id) }
        let split = PlanBoard(goals: goals, mode: "Split", filter: .all, docs: docs,
                              selected: .constant(c), editing: .constant(nil)).environment(model)
        window.contentView = NSHostingView(rootView: split)
        try await Task.sleep(for: .milliseconds(700))
        func findBoard(_ view: NSView) -> GoalBoardEventView? {
            if let board = view as? GoalBoardEventView { return board }
            return view.subviews.compactMap(findBoard).first
        }
        guard let root = window.contentView, let board = findBoard(root) else { throw Failure(description: "No split board") }
        let event = BoardGestureEvent()
        event.target = window
        event.number = window.windowNumber
        event.location = board.convert(CGPoint(x: board.bounds.midX + 88, y: board.bounds.midY - 30), to: nil)
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(350))
        guard let points = board.centers?(), let left = points[b], let right = points[c], board.pan != .zero else {
            throw Failure(description: "Split fixture did not transform")
        }
        let point = board.convert(CGPoint(x: (left.x + right.x) / 2, y: left.y + 4), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let click = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure(description: "Cannot create split event") }
            NSApp.sendEvent(click)
        }
        try await Task.sleep(for: .milliseconds(600))
        guard let sheet = window.attachedSheet, findAll(sheet, "goals.link.choice").count == 2 else {
            throw Failure(description: "Overlapping transformed links must open a chooser")
        }
        try press(sheet, "goals.link.choice")
        try await Task.sleep(for: .milliseconds(400))
        try require(find(sheet, "goals.link.remove") != nil, "chosen relationship opens link editor")
        print("PASS Split transformed overlapping link click and editor")
    }

    static func checkBoardInput(_ window: NSWindow, model: AppModel) async throws {
        func findBoard(_ view: NSView) -> GoalBoardEventView? {
            if let board = view as? GoalBoardEventView { return board }
            for child in view.subviews {
                if let board = findBoard(child) { return board }
            }
            return nil
        }
        try await Task.sleep(for: .milliseconds(700))
        guard let root = window.contentView, let board = findBoard(root), board.visibleRect.width > 200 else {
            throw Failure(description: "Tree board did not mount")
        }
        let anchor = CGPoint(x: board.bounds.midX + 83, y: board.bounds.midY - 41)
        func check(_ kind: NSEvent.EventType, precise: Bool, factor: CGFloat) async throws {
            let event = BoardGestureEvent()
            event.kind = kind
            event.target = window
            event.number = window.windowNumber
            event.precise = precise
            event.location = board.convert(anchor, to: nil)
            let before = board.zoom
            let pan = board.pan
            NSApp.sendEvent(event)
            try await Task.sleep(for: .milliseconds(250))
            print("BOARD", kind.rawValue, precise, before, board.zoom, board.pan); fflush(stdout)
            try require(abs(board.zoom / before - factor) < 0.001, "board zoom factor")
            try require(abs(board.pan.width - (83 - (83 - pan.width) * factor)) < 0.01 &&
                        abs(board.pan.height - (-41 - (-41 - pan.height) * factor)) < 0.01, "board anchor")
        }
        try await check(.scrollWheel, precise: false, factor: exp(0.16))
        try await check(.scrollWheel, precise: true, factor: exp(-0.108))
        try await check(.magnify, precise: true, factor: 1.25)
        let start = board.pan
        for (type, distance) in [(NSEvent.EventType.leftMouseDown, 0), (.leftMouseDragged, 20),
                                 (.leftMouseDragged, 60), (.leftMouseUp, 60)] {
            let point = board.convert(CGPoint(x: 15 + distance, y: 20), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure(description: "Cannot create drag event") }
            NSApp.sendEvent(event)
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(abs(board.pan.width - start.width - 60) < 1, "empty board pans by drag distance")
        let line = PlanBoard.edgePath(.zero, CGPoint(x: 400, y: 0), false)
        let curve = PlanBoard.edgePath(.zero, CGPoint(x: 400, y: 0), true)
        for zoom: CGFloat in [0.25, 1, 3] {
            let stroke = StrokeStyle(lineWidth: 14 / zoom, lineCap: .round, lineJoin: .round)
            try require(line.strokedPath(stroke).contains(CGPoint(x: 250, y: 49 + 6 / zoom)), "six point hit")
            try require(!line.strokedPath(stroke).contains(CGPoint(x: 250, y: 49 + 9 / zoom)), "nine point miss")
            try require(curve.strokedPath(stroke).contains(CGPoint(x: 266, y: 75.4)), "quadratic parent hit")
        }
        guard let (id, center) = board.centers?().first(where: { board.visibleRect.contains($0.value) }) else {
            throw Failure(description: "No visible goal to click")
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            guard let event = NSEvent.mouseEvent(with: type, location: board.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure(description: "Cannot create click event") }
            NSApp.sendEvent(event)
        }
        try mouse(.leftMouseDown, center)
        try mouse(.leftMouseDragged, CGPoint(x: center.x + 25, y: center.y))
        try mouse(.leftMouseUp, center)
        try await Task.sleep(for: .milliseconds(200))
        try require(find(window, "goal.detail") == nil, "returning drag never opens a goal")
        let previousZoom = board.zoom, previousPan = board.pan
        try mouse(.leftMouseDown, center)
        try mouse(.leftMouseUp, center)
        try await Task.sleep(for: .milliseconds(900))
        guard case .goal(_, let opened) = model.deckPath.last, opened == id else {
            throw Failure(description: "Single click did not open the indicated goal")
        }
        model.deckPath.removeLast()
        try await Task.sleep(for: .milliseconds(900))
        guard let current = findBoard(root), current.zoom == previousZoom, current.pan == previousPan else {
            throw Failure(description: "Board viewport changed after returning")
        }
        print("PASS Goal board zoom, pan, link geometry, drag suppression, single click and viewport return")
    }
}
#endif
