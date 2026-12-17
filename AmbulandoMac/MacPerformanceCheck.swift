#if DEBUG
import AmbulandoCore
import AppKit
import SwiftUI

/// Test-only read seam and accepted snapshots from the real retained Deck card.
@MainActor
enum MacDeckNavigationProbe {
    static var enabled = false
    static var delayMilliseconds = 0
    static var renderedQuery: ObjectIdentifier?
    static var last: (workspace: String, context: WorkContext, snapshot: DeckInboxSnapshot, query: ObjectIdentifier)?
    static func record(_ snapshot: DeckInboxSnapshot, workspace: String, context: WorkContext, query: ObjectIdentifier) {
        guard enabled, renderedQuery == query else { return }
        last = (workspace, context, snapshot, query)
    }
}

/// Responsiveness measurements on the isolated Test fixture: cached thread opening, channel switching, scrolling a long
/// rich thread and typing while sync writes bursts into the store. Prints `PERF` lines (milliseconds and counters) so a
/// build can be compared with another on the same machine and scenario. These are fixture timings on the build host,
/// not input latency on another Mac.
extension MacThreadRegression {
    static func deckSyncCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let store = model.store, let w = model.selectedWorkspace?.id, let connection = model.connection?.id else {
            throw Failure(description: "Deck sync requires isolated fixtures")
        }
        // Only the simulated sync below owns these rows. A complete fixture refresh removes local seeds.
        let wasOffline = fixture.offline
        fixture.offline = true
        defer { fixture.offline = wasOffline }
        model.showWorkspaceHome()
        await settle()
        MacDeckNavigationProbe.enabled = true
        defer { MacDeckNavigationProbe.enabled = false }
        let channel = FixtureTower.generalChannel, scope = FixtureTower.scopeAmbulando
        let actor = Bech32.encode(hrp: "npub", data: Data(repeating: 0x81, count: 32))
        let profile = Bech32.encode(hrp: "npub", data: Data(repeating: 0x82, count: 32))
        let origin = FixtureEnvironment.origin
        let startTime = ServerClock.shared.now(origin: origin)
        let stamp = startTime.ISO8601Format()
        let rows = (0..<60).map { index in
            TaskRecord(workspaceId: w, id: "seed-\(index)", scopeId: scope, channelId: channel,
                       title: "Deck scroll \(index)", description: nil, state: "ready", priority: "rock",
                       assignedToNpub: nil, rowVersion: 1, createdAt: stamp,
                       updatedAt: startTime.addingTimeInterval(-Double(index % 5) * 86400).ISO8601Format())
        }
        try await store.writer.upsertTasks(workspaceId: w, rows)
        await settle()
        func deckScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 450,
               let height = scroll.documentView?.bounds.height, height > scroll.bounds.height + 100 { return scroll }
            return view.subviews.lazy.compactMap { deckScroll($0) }.first
        }
        let before = counts(), cpu = mainCPU(), probe = PhaseProbe()
        // Pace the writer from scroll progress so both navigations overlap writes on slower hosts too.
        let (ticks, feed) = AsyncStream<Int>.makeStream()
        let writer = Task.detached {
            for await tick in ticks {
                try await Task.sleep(for: .milliseconds(80))
                let now = ServerClock.shared.now(origin: origin).ISO8601Format()
                let task = TaskRecord(workspaceId: w, id: "storm", scopeId: scope, channelId: channel,
                    title: "Live task \(tick)", description: nil, state: "in_progress", priority: "rock",
                    assignedToNpub: actor, rowVersion: tick, createdAt: stamp, updatedAt: now,
                    raw: Data("{\"row_version\":\(tick)}".utf8))
                try await store.writer.upsertTasks(workspaceId: w, [task])
                try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: String(format: "sync-%02d", tick), channelId: channel,
                    threadId: "sync-review", body: "Live reply \(tick)", senderNpub: profile, createdAt: now)])
                let raw = try JSONSerialization.data(withJSONObject: ["workspace_id": w, "id": FixtureTower.uuid(901, "f1c7dddd"),
                    "agent_npub": actor, "display_name": "Live agent \(tick)", "row_version": tick])
                try await store.writer.replaceWorkspaceAgents(workspaceId: w, [WorkspaceAgentRecord(raw: raw)])
                let key = String(repeating: "82", count: 32)
                let person = ProfileRecord(pubkey: key, npub: profile, displayName: "Live profile \(tick)",
                                           eventId: String(tick), eventCreatedAt: tick, status: .found, checkedAt: Date())
                try await store.writer.recordProfileCheck(connectionId: connection, found: [person], checked: [key: profile], at: Date())
            }
        }
        defer { writer.cancel() }
        var steps: [Double] = [], navigation: [Double] = []
        for index in 0..<100 {
            try await Task.sleep(for: .milliseconds(24))
            if index % 5 == 0 { feed.yield(index / 5 * 2 + 1) }
            if index % 5 == 2 { feed.yield(index / 5 * 2 + 2) }
            if index == 25 || index == 65 {
                let start = ContinuousClock.now
                let target = index == 25 ? WorkContext(scopeId: scope, channelId: channel) : .home
                model.selectContext(target)
                model.mode = .deck
                while MacDeckNavigationProbe.last?.context != target && ContinuousClock.now - start < .seconds(4) {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try require(MacDeckNavigationProbe.last?.context == target, "Deck navigation completed during sync")
                _ = render(window)
                navigation.append(ms(ContinuousClock.now - start))
            }
            if let root = window.contentView, let scroll = deckScroll(root) {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(index % 20) * 28))
                scroll.reflectScrolledClipView(scroll.contentView)
                steps.append(render(window))
            }
        }
        feed.finish()
        try await writer.value
        let stalls = await probe.stop()
        print("PERF deckSync draw[\(summary(steps))] nav=\(navigation) cpu=\(mainCPU() - cpu) bodies=\(delta(before, "deck.inbox.body")) \(stalls)")
        try require(steps.count >= 80, "scrolled real Deck")
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if let snapshot = MacDeckNavigationProbe.last?.snapshot,
               snapshot.items.filter({ $0.recordId.hasPrefix("seed-") }).count == 60,
               snapshot.inProgress.visible.contains(where: { $0.title == "Live task 40" }),
               snapshot.people.person(actor).name == "Live agent 40",
               snapshot.people.person(profile).name == "Live profile 40",
               snapshot.items.contains(where: { $0.latestSenderNpub == profile && $0.subtitle == "Live reply 40" }) {
                print("PASS continuous Deck sync")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(description: "Deck missed a live task, message, agent or profile")
    }

    private static func counts() -> [String: Int] { MacHangDiagnostics.shared.snapshot() }
    private static func delta(_ before: [String: Int], _ key: String) -> Int { (counts()[key] ?? 0) - (before[key] ?? 0) }
    private static func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    /// CPU time the main thread has used (ms). Less sensitive than wall time to other work on a shared build host.
    private static func mainCPU() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
    }

    private static func summary(_ samples: [Double]) -> String {
        let r = LatencyReport(samples: samples)
        return String(format: "n=%d p50=%.1f p95=%.1f max=%.1f", r.count, r.percentile(50), r.percentile(95), r.max)
    }

    /// Bodies with the shapes that cost most to lay out: tables, nested lists, code and diagram fences, quotes, headings,
    /// mentions, links and images (a storage image reference and a remote one).
    static func performanceRichBodies() -> [String] {
        let prose = String(repeating: "A paragraph with **bold**, _emphasis_, `inline code` and a [link](https://example.com/perf) that wraps across lines. ", count: 5)
        return [
            RichMessageLayoutFixture.bodyText,
            "## Deployment plan\n\n\(prose)\n\n> Quoted guidance with a **strong** phrase\n> spanning two lines.\n\n- [x] Build\n- [ ] Verify\n  - nested item one\n  - nested item two\n- [ ] Release",
            "```swift\nstruct Probe {\n    let name: String\n    func run() -> Int { name.count }\n}\n```\n\n```mermaid\ngraph TD\n  A[Sync] --> B{Changed?}\n  B -->|yes| C[Reload]\n  B -->|no| D[Skip]\n```\n\n\(prose)",
            "### Evidence table\n\n| Step | Owner | State |\n| --- | --- | --- |\n| Baseline | @[Ana](mention:person:\(FixtureTower.ana)) | **done** |\n| Change | Rick | _active_ |\n| Verify | Bea | pending |\n\n![Flow diagram](storage://f1c70000-0000-4000-8000-00000000e001)\n\n![Remote chart](https://example.com/chart.png)\n\n\(prose)",
            "1. First ordered step with [a link](https://example.com/one)\n2. Second step\n3. Third step with `code`\n\n---\n\n\(prose)\n\n\(prose)"
        ]
    }

    /// Samples main-actor responsiveness (every 2 ms, off the main actor) until `stop` is called.
    private final class PhaseProbe {
        private let done = StormFlag()
        private let task: Task<[MainActorProbe.Sample], Never>
        init() { let done = done; task = Task.detached(priority: .userInitiated) { await MainActorProbe.timeline { await done.value } } }
        func stop() async -> String {
            await done.set()
            let r = LatencyReport(samples: await task.value.map(\.latency))
            return String(format: "mainActor p99=%.1f max=%.1f", r.percentile(99), r.max)
        }
    }

    /// Polls (yielding the main actor) until `key` has advanced past `start`, then returns the elapsed time.
    private static func waitForMark(_ key: String, after start: [String: Int], since t0: ContinuousClock.Instant, seconds: Double = 8) async throws -> Double {
        let end = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < end {
            if delta(start, key) > 0 { return ms(ContinuousClock.now - t0) }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw Failure(description: "Timed out waiting for \(key)")
    }

    /// Lays out and draws the window now; returns how long that took on the main thread.
    private static func render(_ window: NSWindow) -> Double {
        let t0 = ContinuousClock.now
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return ms(ContinuousClock.now - t0)
    }

    private static func messageScroll(_ window: NSWindow) throws -> NSScrollView {
        let geometry = try popoutMessageRegion(window)
        guard let root = window.contentView else { throw Failure(description: "No content view") }
        let local = root.convert(window.convertFromScreen(geometry.region), from: nil)
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView, document.frame.height > 200,
               root.convert(scroll.bounds, from: scroll).intersection(local).height > local.height * 0.6 { best = scroll }
            view.subviews.forEach(visit)
        }
        visit(root)
        guard let best else { throw Failure(description: "Popout scroll view missing") }
        return best
    }

    private static func composerTextView(_ window: NSWindow) -> NSTextView? {
        var found: [NSTextView] = []
        func visit(_ view: NSView) {
            if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { found.append(text) }
            view.subviews.forEach(visit)
        }
        if let root = window.contentView { visit(root) }
        // The channel composer is the lowest editable text view in the window.
        return found.min { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
    }

    private static func taskListCheck(_ window: NSWindow, model: AppModel, store: LocalStore, workspace: WorkspaceRecord) async throws {
        let w = workspace.id
        let ids = (0..<500).map { String(format: "10000000-0000-4000-8000-%012d", $0) }
        func record(_ i: Int, revision: Int = 1, parentIndex: Int = 0) -> TaskRecord {
            let title = revision > 1 && i == 1 ? "Live replacement" : (1...20).contains(i) ? "Batch \(i)" : "Fixture \(i)"
            let parent = i >= 498 ? ids[parentIndex] : ""
            let raw = Data(#"{"metadata":{"parent_task_id":"\#(parent)"},"title":"\#(title)"}"#.utf8)
            return TaskRecord(workspaceId: w, id: ids[i], scopeId: FixtureTower.scopeAmbulando,
                              channelId: FixtureTower.generalChannel, title: title, description: nil,
                              state: i == 499 ? "done" : "blocked", priority: "rock", assignedToNpub: nil,
                              rowVersion: revision, createdAt: "2099-01-01T00:00:00Z", updatedAt: "2099-01-0\(revision)T00:00:00Z", raw: raw)
        }
        let records = ids.indices.map { record($0) }
        let rows = records.map { TaskRow(task: $0, writes: []) }
        let baseline = await Task.detached {
            let start = ContinuousClock.now
            let eligible = rows.filter { row in !Set(rows.compactMap { TaskTreeNode($0.task).parentId }).contains(row.id) }
            return (eligible.count, ContinuousClock.now - start)
        }.value
        let (snapshot, indexTime) = await Task.detached {
            let start = ContinuousClock.now
            let snapshot = TasksSnapshot(rows: rows)
            return (snapshot, ContinuousClock.now - start)
        }.value
        let start = ContinuousClock.now
        let eligible = rows.filter { snapshot.selectable.contains($0.id) }
        let lookup = ContinuousClock.now - start
        try require(eligible.count == 499 && baseline.0 == eligible.count && !snapshot.selectable.contains(ids[0]), "parent excluded")
        try require(snapshot.subtasks[ids[0]] == .init(done: 1, total: 2), "direct child progress")
        let cache = MacTaskTableCache()
        func project(_ value: TasksSnapshot, _ query: String = "") -> MacTaskTableCache.Projection {
            cache.project(value, query: query, sort: .updated, grouping: .status, me: nil)
        }
        try require(project(snapshot).groups.first?.rows.count == 499, "blocked group")
        let cached = ContinuousClock.now
        var selected = Set<String>()
        for id in ids[1...20] {
            selected.insert(id)
            try require(selected.isSubset(of: project(snapshot).selectable), "selection retained")
        }
        let reuse = ContinuousClock.now - cached
        try require(cache.builds == 1 && project(snapshot, "Batch").selectable == selected, "selection reuse and search")
        var refreshed = snapshot
        var changed = rows
        changed[1] = TaskRow(task: record(1, revision: 2), writes: [])
        refreshed.replaceRows(changed)
        try require(project(refreshed, "Batch").selectable.count == 19 && cache.builds == 3, "refresh invalidates search")
        try require(project(refreshed).groups.first?.rows.first?.title == "Live replacement", "updated order")
        try require(cache.project(refreshed, query: "", sort: .title, grouping: .none, me: nil).groups.count == 1, "regroup")
        print("PERF tasks rows=500 legacyHeaderMs=\(ms(baseline.1)) indexMs=\(ms(indexTime)) indexedHeaderMs=\(ms(lookup)) cached20Ms=\(ms(reuse))")
        fflush(stdout)

        try await store.writer.upsertTasks(workspaceId: w, records)
        model.selectContext(.home)
        model.mode = .tasks
        await settle()
        try await waitFor(window, "task.Fixture 0", "unfiltered list")
        model.taskListFilter = "Batch"
        // Batch 1 is already visible before the filter takes effect.
        for _ in 0..<100 {
            if find(window, "task.Fixture 0") == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(find(window, "task.Fixture 0") == nil, "filter removed nonmatches")
        try await waitFor(window, "task.Batch 1", "filtered tasks")
        try press(window, "tasks.selectAll")
        await settle()
        try require(containsText(window, "20 selected"), "filtered bulk selection")
        guard let root = window.contentView, let connection = model.connection else { throw Failure(description: "Missing window or connection") }
        func menu(_ title: String) throws -> [NativeMessageAction] {
            func locate(_ view: NSView) -> NativeMessageActions.Coordinator? {
                if let button = view as? NSButton, button.identifier?.rawValue == "task.actions.\(title)" {
                    return button.target as? NativeMessageActions.Coordinator
                }
                return view.subviews.lazy.compactMap { locate($0) }.first
            }
            guard let items = locate(root)?.deferredItems?() else { throw Failure(description: "Missing task menu for \(title)") }
            return items
        }
        func invoke(_ title: String, in items: [NativeMessageAction]) throws {
            guard let action = (items + items.flatMap(\.children)).first(where: { $0.title == title })?.perform else {
                throw Failure(description: "Missing action \(title)")
            }
            action()
        }
        let oldMenu = try menu("Batch 1")
        model.taskListFilter = "Batch 20"
        await settle()
        try press(window, "tasks.selectAll")
        await settle()
        try require(containsText(window, "19 selected"), "filter preserves hidden selections")
        try press(window, "tasks.selectAll")
        await settle()
        try require(containsText(window, "20 selected"), "filtered select all restores one match")
        model.taskListFilter = ""
        await settle()
        func taskScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.bounds.width > 400,
               let height = scroll.documentView?.bounds.height, height > 10000 { return scroll }
            return view.subviews.lazy.compactMap { taskScroll($0) }.first
        }
        guard let scroll = taskScroll(root) else { throw Failure(description: "Missing long task list") }
        var draws = [Double]()
        for step in 0...20 {
            if step == 5 { try await store.writer.upsertTasks(workspaceId: w, [record(1, revision: 2)]) }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(min(step, 20 - step)) * 240))
            scroll.reflectScrolledClipView(scroll.contentView)
            await Task.yield()
            draws.append(render(window))
            try await Task.sleep(for: .milliseconds(20))
        }
        try await waitFor(window, "task.Live replacement", "updated selected row")
        try require(containsText(window, "20 selected"), "selection survived refresh")
        try invoke("Deselect", in: oldMenu)
        try invoke("Pebble", in: oldMenu)
        await settle()
        try require(containsText(window, "20 selected"), "stale revision cannot change selection")
        try require(try await store.reader.writes(connectionId: connection.id, workspaceId: w, targetId: ids[1]).isEmpty,
                    "stale revision cannot submit")
        let liveMenu = try menu("Live replacement")
        try invoke("Deselect", in: liveMenu)
        await settle()
        try require(containsText(window, "19 selected"), "current menu can deselect")
        let unselectedMenu = try menu("Live replacement")
        try invoke("Select", in: unselectedMenu)
        await settle()
        try require(containsText(window, "20 selected"), "current menu can select")
        let queued = try await store.writer.enqueueWrite(connection: connection, workspace: workspace,
            intent: WriteIntent(kind: .taskState, targetId: ids[1], payload: ["state": "done"]))
        for _ in 0..<30 {
            if containsText(window, "19 selected") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(containsText(window, "19 selected"), "pending task removed from selection")
        try invoke("Select", in: unselectedMenu)
        try invoke("Pebble", in: liveMenu)
        await settle()
        try require(containsText(window, "19 selected"), "stale menu cannot select pending task")
        try require(try await store.reader.writes(connectionId: connection.id, workspaceId: w, targetId: ids[1]).count == 1,
                    "pending task rejects a second write")
        var prior = TaskWriteIndex([queued]).row(records[1])
        try require(prior.state == "done", "active overlay")
        for state in [WriteState.failed, .conflict] {
            try await store.writer.markWrite(id: queued.id, state: state)
            guard let item = try await store.reader.writeItem(id: queued.id) else { throw Failure(description: "Missing feedback") }
            let index = TaskWriteIndex([item])
            let row = index.row(records[1])
            try require(index.affects(prior) && !index.affects(row), "feedback transition invalidates once")
            try require(row.pending.isEmpty && row.writes == [item] && row.state == "blocked", "feedback without overlay")
            try require(TasksSnapshot(rows: [row]).selectable.isEmpty, "unresolved write excludes selection")
            prior = row
        }
        // Changing only a child leaves the parent's revision untouched. Its
        // own edits remain allowed, but a retained Select must now be denied.
        try invoke("Deselect", in: menu("Batch 2"))
        await settle()
        let leafMenu = try menu("Batch 2")
        try invoke("Select", in: leafMenu)
        await settle()
        try require(containsText(window, "19 selected"), "leaf can be selected")
        try await store.writer.upsertTasks(workspaceId: w, [record(498, revision: 2, parentIndex: 2)])
        for _ in 0..<30 {
            if containsText(window, "18 selected") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(containsText(window, "18 selected"), "new parent leaves selection")
        try invoke("Select", in: leafMenu)
        await settle()
        let parentMenu = try menu("Batch 2")
        try require(containsText(window, "18 selected") && !parentMenu.contains { $0.title == "Select" }
                    && parentMenu.contains { $0.title == "Size" }, "parent retains own edits only")
        try press(window, "tasks.bulk.clear")
        await settle()
        try require(find(window, "tasks.bulk") == nil, "selection cleared")
        print("PERF tasks scrollDrawMedianMs=\(draws.sorted()[10]) maxMs=\(draws.max() ?? 0) filter hidden-selection live pending feedback stale-menu parent PASS")
    }

    static func performanceCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture, let store = model.store,
              let workspace = model.selectedWorkspace else {
            throw Failure(description: "Performance check requires the isolated Test fixture")
        }
        if ProcessInfo.processInfo.environment["AMBULANDO_PERF_ONLY"] == "tasks" {
            let offline = fixture.offline
            fixture.offline = true
            defer { fixture.offline = offline }
            try await taskListCheck(window, model: model, store: store, workspace: workspace)
            return
        }
        let label = ProcessInfo.processInfo.environment["AMBULANDO_PERF_LABEL"] ?? "run"
        func report(_ name: String, _ text: String) { print("PERF \(label) \(name) \(text)"); fflush(stdout) }
        report("configuration", "renderPageSize=\(ThreadView.renderPageSize)")
        let ws = workspace.id
        let design = FixtureTower.designChannel, general = FixtureTower.generalChannel, deploys = FixtureTower.deploysChannel

        // Seed a long rich thread through the fixture Tower so sync stores it exactly as a real catch-up would.
        let bodies = performanceRichBodies()
        let rootBody = "Performance rich thread root"
        fixture.tower.postAsMember(channel: design, body: rootBody)
        model.openChannel(design, in: workspace, force: true)
        var root: MessageRecord?
        for _ in 0..<100 {
            root = try await store.reader.latestMessages(workspaceId: ws, channelId: design, limit: 200).first { $0.body == rootBody }
            if root != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let root, let richThread = root.threadId else { throw Failure(description: "Seeded rich thread missing") }
        for index in 0..<60 { fixture.tower.postAsMember(channel: design, body: bodies[index % bodies.count] + "\n\nReply \(index + 1)", threadId: richThread) }
        model.openThread(richThread, channelId: design, in: workspace)
        for _ in 0..<150 {
            if try await store.reader.threadMessageIds(workspaceId: ws, threadId: richThread).count >= 61 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(try await store.reader.threadMessageIds(workspaceId: ws, threadId: richThread).count >= 61, "rich thread synced")
        let plainThread = FixtureTower.threadReview
        // `AMBULANDO_PERF_ONLY=typing` runs only the typing phase (no earlier thread popouts or channel switches);
        // `opens` stops after the thread-open phase and its release count.
        let only = ProcessInfo.processInfo.environment["AMBULANDO_PERF_ONLY"]
        if only == "navigation" {
            try await navigationLoadingCheck(window, model: model)
            return
        }
        if only == "loading" {
            try await loadingCheck(window, model: model, richThread: richThread)
            return
        }
        // Without accessibility clients the AX-located steps (popout presence, the scroll phase) are skipped.
        let ax = ProcessInfo.processInfo.environment["AMBULANDO_PERF_NOAX"] != "1"
        if only != "typing" {

        // 1. Cached thread opening: the thread's rows are already local; time to its loaded snapshot and to a drawn window.
        model.openInChat(channelId: general)
        await settle()
        for (name, channel, thread) in [("plain", general, plainThread), ("rich", design, richThread)] {
            let probe = PhaseProbe(), bodiesAtStart = counts()
            var loaded: [Double] = [], drawn: [Double] = [], cpu: [Double] = [], first: (Double, Double)?
            for attempt in 0..<9 {
                model.focusedThread = nil
                try await Task.sleep(for: .milliseconds(400))
                _ = render(window)
                let before = counts(), t0 = ContinuousClock.now, c0 = mainCPU()
                model.openInChat(channelId: channel, threadId: thread)
                let query = try await waitForMark("thread.query.loaded", after: before, since: t0)
                await Task.yield()
                _ = render(window)
                let total = ms(ContinuousClock.now - t0)
                if attempt == 0 { first = (query, total) } else { loaded.append(query); drawn.append(total); cpu.append(mainCPU() - c0) }
            }
            if ax { try await waitFor(window, "thread.focus", "\(name) thread popout") }
            let stalls = await probe.stop()
            report("threadOpen.\(name)", String(format: "first query=%.1f drawn=%.1f; cached query[%@] drawn[%@] mainCPU[%@] cellBodies=%d starts=%d loads=%d reads=%d %@", first?.0 ?? 0, first?.1 ?? 0,
                                                summary(loaded), summary(drawn), summary(cpu), delta(bodiesAtStart, "message.cell.body"), delta(bodiesAtStart, "thread.query.start"),
                                                delta(bodiesAtStart, "thread.query.loaded"), delta(bodiesAtStart, "thread.query.read"), stalls))
            if name == "rich", let budget = ProcessInfo.processInfo.environment["AMBULANDO_PERF_RICH_CPU_BUDGET_MS"].flatMap(Double.init) {
                try require(LatencyReport(samples: cpu).percentile(50) < budget, "rich-thread median main CPU exceeds \(budget) ms investigation budget")
            }
        }

        // Closed popouts must release their screen state (and so stop all their reads).
        model.focusedThread = nil
        try await Task.sleep(for: .seconds(1))
        let live = counts()
        report("released", "liveThreadStates=\(live["live.threadState"] ?? 0) liveComposerStates=\(live["live.composerState"] ?? 0) livePanels=\(live["live.panelState"] ?? 0) after 18 popouts closed")
        if only == "opens" {
            if let hold = ProcessInfo.processInfo.environment["AMBULANDO_PERF_HOLD"].flatMap(Double.init) {
                print("PERF \(label) holding \(hold)s"); fflush(stdout)
                try await Task.sleep(for: .seconds(hold))
            }
            print("PASS performance check (\(label))"); fflush(stdout); return
        }

        // 2. Long rich thread scrolling: step through the 50-message page and back, drawing each step.
        if ax {
        model.focusedThread = nil
        try await Task.sleep(for: .milliseconds(400))
        model.openInChat(channelId: design, threadId: richThread)
        try await waitFor(window, "thread.focus", "rich thread popout")
        try await Task.sleep(for: .seconds(1))
        let scroll = try messageScroll(window)
        guard let document = scroll.documentView else { throw Failure(description: "No scroll document") }
        let travel = max(0, document.bounds.height - scroll.contentView.bounds.height)
        try require(travel > 2000, "rich thread page is long (\(Int(travel))pt travel)")
        var steps: [Double] = []
        let bodiesBefore = counts(), scrollProbe = PhaseProbe(), scrollCPU = mainCPU()
        for pass in 0..<2 {
            for step in 0...60 {
                let fraction = Double(step) / 60
                let y = document.isFlipped ? travel * (pass == 0 ? fraction : 1 - fraction) : travel * (pass == 0 ? 1 - fraction : fraction)
                let t0 = ContinuousClock.now
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.displayIfNeeded()
                steps.append(ms(ContinuousClock.now - t0))
                await Task.yield()
            }
        }
        let scrollStalls = await scrollProbe.stop()
        report("richScroll", String(format: "travel=%.0fpt steps[%@] mainCPU=%.0f cellBodies=%d %@", travel, summary(steps), mainCPU() - scrollCPU,
                                     delta(bodiesBefore, "message.cell.body"), scrollStalls))
        }

        // 3. Channel switching between channels whose rows are local (the Mac Chat list of the selected channel).
        model.focusedThread = nil
        try await Task.sleep(for: .milliseconds(400))
        let channels = [general, design, deploys, general, deploys, design]
        for channel in channels { model.openInChat(channelId: channel); try await Task.sleep(for: .milliseconds(500)) }
        var switches: [Double] = [], switchDrawn: [Double] = [], switchCPU: [Double] = []
        let switchProbe = PhaseProbe(), switchBefore = counts()
        for round in 0..<4 {
            for channel in [general, design, deploys] {
                _ = round
                _ = render(window)
                let before = counts(), t0 = ContinuousClock.now, c0 = mainCPU()
                model.openInChat(channelId: channel)
                switches.append(try await waitForMark("inbox.query.loaded", after: before, since: t0))
                await Task.yield()
                _ = render(window)
                switchDrawn.append(ms(ContinuousClock.now - t0))
                switchCPU.append(mainCPU() - c0)
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        let switchStalls = await switchProbe.stop()
        report("channelSwitch", "query[\(summary(switches))] drawn[\(summary(switchDrawn))] mainCPU[\(summary(switchCPU))] inboxReads=\(delta(switchBefore, "inbox.query.read")) cellBodies=\(delta(switchBefore, "message.cell.body")) \(switchStalls)")
        }

        if let hold = ProcessInfo.processInfo.environment["AMBULANDO_PERF_HOLD"].flatMap(Double.init) {
            // Diagnostics only: keeps the process alive so heap/leaks can inspect what closed screens left behind.
            print("PERF \(label) holding \(hold)s"); fflush(stdout)
            try await Task.sleep(for: .seconds(hold))
        }

        // 4. Typing in the focused thread's composer over its channel's Chat list, without and then during sync bursts
        // (unrelated channel rows and reactions every 100 ms, a reply in the open thread every second).
        model.openInChat(channelId: general)
        try await Task.sleep(for: .seconds(1))
        model.openInChat(channelId: general, threadId: plainThread)
        if ax { try await waitFor(window, "thread.focus", "plain thread popout") }
        try await Task.sleep(for: .seconds(1))
        guard let composer = composerTextView(window) else { throw Failure(description: "Thread composer missing") }
        window.makeFirstResponder(composer)
        let burstSeed = (0..<40).map { _ in UUID().uuidString.lowercased() }
        let seedRows = burstSeed.enumerated().map { index, id in
            MessageRecord(workspaceId: ws, id: id, channelId: deploys, threadId: nil, body: "Burst seed \(index)",
                          senderNpub: FixtureTower.ana, createdAt: String(format: "2026-11-30T00:00:%02d.000Z", index))
        }
        _ = try await store.writer.upsertMessages(seedRows)
        try await Task.sleep(for: .milliseconds(500))

        for burst in [false, true] {
            let typed = burst ? "during sync burst typing sample " : "idle typing sample text "
            let text = String(repeating: typed, count: 8)
            let before = counts(), typingCPU = mainCPU()
            let done = StormFlag()
            async let probe = MainActorProbe.timeline { await done.value }
            let writer = Task.detached(priority: .utility) { () -> Int in
                guard burst else { return 0 }
                var written = 0
                for tick in 0..<60 {
                    let rows = (0..<40).map { i -> MessageRecord in
                        let n = tick * 40 + i
                        return MessageRecord(workspaceId: ws, id: UUID().uuidString.lowercased(), channelId: deploys, threadId: nil,
                                             body: "Burst message \(n) " + String(repeating: "lorem ipsum ", count: 10), senderNpub: FixtureTower.rick,
                                             createdAt: String(format: "2026-11-30T01:%02d:%02d.%03dZ", (n / 60) % 60, n % 60, n % 1000))
                    }
                    written += (try? await store.writer.upsertMessages(rows)) ?? 0
                    let reaction = ReactionRecord(workspaceId: ws, id: UUID().uuidString.lowercased(), targetType: "message", targetId: burstSeed[tick % burstSeed.count],
                                                  emoji: "👍", reactorNpub: FixtureTower.rick, updatedAt: "2026-11-30T02:00:00Z")
                    try? await store.writer.upsertReaction(reaction)
                    if tick % 10 == 9 {
                        let relevant = MessageRecord(workspaceId: ws, id: UUID().uuidString.lowercased(), channelId: general, threadId: plainThread,
                                                     body: "Relevant burst message \(tick)", senderNpub: FixtureTower.ana,
                                                     createdAt: ISO8601DateFormatter().string(from: Date()))
                        written += (try? await store.writer.upsertMessages([relevant])) ?? 0
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return written
            }
            var keys: [Double] = [], late: [Double] = []
            let interval = 30.0
            let start = ContinuousClock.now
            for (index, character) in text.enumerated() {
                let due = start + .milliseconds(Int(Double(index) * interval))
                if ContinuousClock.now < due { try await Task.sleep(until: due, clock: .continuous) }
                late.append(max(0, ms(ContinuousClock.now - due)))
                let t0 = ContinuousClock.now
                composer.insertText(String(character), replacementRange: composer.selectedRange())
                window.displayIfNeeded()
                keys.append(ms(ContinuousClock.now - t0))
            }
            let written = await writer.value
            try await Task.sleep(for: .milliseconds(300))
            await done.set()
            let samples = await probe
            let main = LatencyReport(samples: samples.map(\.latency))
            try require(composer.string == text, "composer kept every typed character (\(composer.string.count)/\(text.count))")
            report(burst ? "typing.burst" : "typing.idle", String(
                format: "keys=%d keystroke[%@] lateness[%@] mainCPU=%.0f mainActor p99=%.1f max=%.1f rowsWritten=%d inboxReads=%d threadReads=%d peopleReads=%d extrasReads=%d cellBodies=%d",
                keys.count, summary(keys), summary(late), mainCPU() - typingCPU, main.percentile(99), main.max, written, delta(before, "inbox.query.read"),
                delta(before, "thread.query.read"), delta(before, "chat.people.read"), delta(before, "chat.extras.read"), delta(before, "message.cell.body")))
            if burst {
                // Selective invalidation: unrelated channel rows and reactions must not re-read people or the Chat list,
                // and closed popouts must not read at all (one visible thread reads at most once per burst tick).
                try require(delta(before, "chat.people.read") == 0, "no directory re-read for unrelated sync (\(delta(before, "chat.people.read")))")
                try require(delta(before, "inbox.query.read") <= 12, "Chat list reads only for its channel's messages (\(delta(before, "inbox.query.read")))")
                try require(delta(before, "thread.query.read") <= 70, "only the open thread reads during the burst (\(delta(before, "thread.query.read")))")
            }
            composer.selectAll(nil)
            composer.insertText("", replacementRange: composer.selectedRange())
            try await Task.sleep(for: .milliseconds(500))
        }
        print("PASS performance check (\(label))"); fflush(stdout)
    }
}
// Measures the real SwiftUI screen queries and a synchronous window draw after each query completes.
// Network fault switches affect only the isolated fixture; no production transport is changed.
extension MacThreadRegression {
    static func loadingCheck(_ window: NSWindow, model: AppModel, richThread: String) async throws {
        guard let fixture = model.fixture else { throw Failure(description: "Missing fixture") }
        if ProcessInfo.processInfo.environment["AMBULANDO_LOADING_RETAINED"] == "1", let store = model.store, let workspace = model.selectedWorkspace {
            let stamp = Date().ISO8601Format()
            var messages: [MessageRecord] = [], threads: [ThreadRecord] = []
            for t in 0..<1200 {
                let id = "loading-history-\(t)"
                threads.append(ThreadRecord(workspaceId: workspace.id, id: id, channelId: FixtureTower.generalChannel,
                    sourceMessageId: "\(id)-0", title: "Retained history \(t)", updatedAt: FixtureTower.sampleServerTime))
                for m in 0..<40 {
                    messages.append(MessageRecord(workspaceId: workspace.id, id: "\(id)-\(m)", channelId: FixtureTower.generalChannel,
                        threadId: id, body: "Retained reply \(m)", createdAt: stamp))
                }
            }
            try await store.writer.upsertThreads(workspaceId: workspace.id, threads)
            try await store.writer.upsertMessages(messages)
            print("LOADING retained messages=48000 threads=1200"); fflush(stdout)
        }
        let budget = ProcessInfo.processInfo.environment["AMBULANDO_LOADING_BUDGET_MS"].flatMap(Double.init) ?? 150
        var failures: [String] = []
        for network in ["normal", "delayed", "offline"] {
            fixture.offline = network == "offline"
            MacTransportFixture.slowTransport.save(network == "delayed")
            defer { fixture.offline = false; MacTransportFixture.slowTransport.save(false) }
            for screen in ["deck", "deck-channel", "plain", "large"] {
                for attempt in 0..<3 {
                    model.focusedThread = nil
                    model.mode = .chat
                    await Task.yield()
                    try await Task.sleep(for: .milliseconds(150))
                    let before = counts(), start = ContinuousClock.now, cpu = mainCPU()
                    let isDeck = screen.hasPrefix("deck")
                    if isDeck {
                        model.selectContext(screen == "deck" ? .home : WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
                        model.deckSurface = .dashboard
                        model.mode = .deck
                    } else {
                        model.openInChat(channelId: screen == "plain" ? FixtureTower.generalChannel : FixtureTower.designChannel,
                                         threadId: screen == "plain" ? FixtureTower.threadReview : richThread)
                    }
                    let screenBudget = isDeck || screen == "plain" ? min(budget, 1000) : budget
                    let query = try await waitForMark(isDeck ? "deck.inbox.loaded" : "thread.query.loaded", after: before, since: start)
                    await Task.yield()
                    _ = render(window)
                    let drawn = ms(ContinuousClock.now - start), used = mainCPU() - cpu
                    print(String(format: "LOADING %@ %@ attempt=%d query=%.1f drawn=%.1f cpu=%.1f budget=%.0f", network, screen, attempt, query, drawn, used, screenBudget)); fflush(stdout)
                    if query > screenBudget { failures.append("\(network)/\(screen)/\(attempt) query=\(Int(query))ms") }
                    if screen == "plain", attempt == 0, let store = model.store, let workspace = model.selectedWorkspace {
                        guard let agent = try await store.reader.directoryMembers(workspaceId: workspace.id).first(where: { $0.kind == "agent" }) else {
                            throw Failure(description: "Fixture agent missing")
                        }
                        let deck = Task.detached {
                            try await DeckInboxLoader.load(store: store, workspaceId: workspace.id,
                                context: WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel),
                                viewer: FixtureTower.ana, origin: nil, windowed: false)
                        }
                        let pickerStart = ContinuousClock.now
                        try type(window, "@")
                        while find(window, "mention.\(agent.label)") == nil && ContinuousClock.now < pickerStart + .seconds(1) {
                            try await Task.sleep(for: .milliseconds(20))
                        }
                        try require(find(window, "mention.\(agent.label)") != nil, "agent picker is ready during scoped Deck read (\(network))")
                        let picker = ms(ContinuousClock.now - pickerStart)
                        try press(window, "mention.\(agent.label)")
                        try require(try textView(window).string.contains("@\(agent.label)"), "agent selection reaches native composer")
                        let field = try textView(window)
                        field.selectAll(nil); field.insertText("", replacementRange: field.selectedRange())
                        _ = try await deck.value
                        print(String(format: "LOADING %@ agentPicker=%.1f selected=true", network, picker)); fflush(stdout)
                    }
                }
            }
        }
        try require(failures.isEmpty, "cached loading exceeds \(budget)ms: \(failures.joined(separator: ", "))")
        print("PASS actual Deck/thread cached loading"); fflush(stdout)
    }
    /// Drives the actual retained Deck view through the same context selection as sidebar buttons.
    static func navigationLoadingCheck(_ window: NSWindow, model: AppModel) async throws {
        guard let store = model.store, let workspace = model.selectedWorkspace, let fixture = model.fixture else {
            throw Failure(description: "Missing navigation fixture")
        }
        // Verify the production diagnostics boundary independently of any customer content.
        let diagnostics = MacHangDiagnostics(), owner = NSObject()
        for index in 0..<100 {
            diagnostics.deckSelection(AnyHashable("private-fixture-id-\(index)"), owner: ObjectIdentifier(owner), loaded: false)
            let generation = diagnostics.deckStart(AnyHashable("private-fixture-id-\(index)"), owner: ObjectIdentifier(owner))
            diagnostics.deckEvent(.readBegan, generation: generation)
            diagnostics.deckEvent(.readFinished, generation: generation)
            diagnostics.deckEvent(.accepted, generation: generation)
        }
        let diagnosticText = diagnostics.deckDiagnosticsText()
        try require(!diagnosticText.contains("private-fixture-id") && diagnosticText.components(separatedBy: "event=").count == 49, "Deck diagnostics are bounded and never export identity values")
        print("PASS content-free Deck diagnostics capacity=48 identityExcluded=true"); fflush(stdout)
        MacDeckNavigationProbe.enabled = true
        MacDeckNavigationProbe.delayMilliseconds = ProcessInfo.processInfo.environment["AMBULANDO_NAV_DELAY_MS"].flatMap(Int.init) ?? 80
        defer { MacDeckNavigationProbe.enabled = false; MacDeckNavigationProbe.delayMilliseconds = 0 }
        print("NAV fixtureRoot=\(fixture.directory.path)"); fflush(stdout)
        let channels = try await store.reader.channels(workspaceId: workspace.id)
        let selected = [FixtureTower.generalChannel, FixtureTower.designChannel, FixtureTower.deploysChannel].compactMap { id in channels.first { $0.id == id } }
        try require(selected.count == 3, "three real channels synced")
        model.focusedThread = nil
        model.mode = .deck; model.deckSurface = .dashboard
        let rounds = min(30, max(1, ProcessInfo.processInfo.environment["AMBULANDO_NAV_ROUNDS"].flatMap(Int.init) ?? 30))
        for network in ["normal", "delayed", "offline"] {
            fixture.offline = network == "offline"
            MacTransportFixture.slowTransport.save(network == "delayed")
            defer { fixture.offline = false; MacTransportFixture.slowTransport.save(false) }
            for round in 0..<rounds {
                for channel in [selected[0], selected[1], selected[0], selected[2]] {
                    let start = ContinuousClock.now
                    MacDeckNavigationProbe.last = nil
                    if channel.id == selected[1].id && round % 5 == 0 { model.dataRefresh.start(model) }
                    model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
                    // Yield/draw each intermediate selection so SwiftUI reuses the live card, rather than coalescing model mutations.
                    _ = render(window)
                    try await Task.sleep(for: .milliseconds(round % 2 == 0 ? 1 : 20))
                    if channel.id == selected[2].id {
                        let loadDeadline = ContinuousClock.now + .seconds(4)
                        while (MacDeckNavigationProbe.last?.context.channelId != channel.id || MacDeckNavigationProbe.last?.workspace != workspace.id) && ContinuousClock.now < loadDeadline {
                            try await Task.sleep(for: .milliseconds(2))
                        }
                        if MacDeckNavigationProbe.last?.context.channelId != channel.id || MacDeckNavigationProbe.last?.workspace != workspace.id {
                            let exported = await model.diagnosticsText()
                            try require(exported.contains("Mac Deck lifecycle") && exported.contains("event=readBegan"), "existing diagnostics export contains the stalled Deck lifecycle")
                            print(MacHangDiagnostics.shared.deckDiagnosticsText()); fflush(stdout)
                            throw Failure(description: "final visible Deck query did not leave loading within four seconds")
                        }
                        let elapsed = ms(ContinuousClock.now - start)
                        print("NAV \(network) round=\(round) final=deploys loadedMs=\(elapsed)"); fflush(stdout)
                        try require(model.context.channelId == channel.id, "final selected channel retained")
                        try require(!containsText(window, "Loading activity"), "final inbox left loading")
                        guard let accepted = MacDeckNavigationProbe.last else { throw Failure(description: "No accepted native snapshot") }
                        try require(accepted.workspace == workspace.id && accepted.context.channelId == channel.id, "accepted snapshot belongs to selected workspace/channel")
                        try require(accepted.snapshot.items.allSatisfy { $0.channelId == channel.id }, "no stale cross-channel card")
                        let marker = "navigation-\(network)-\(round)"
                        let stamp = Date().ISO8601Format()
                        try await store.writer.upsertThreads(workspaceId: workspace.id, [ThreadRecord(workspaceId: workspace.id, id: marker,
                            channelId: channel.id, sourceMessageId: nil, title: marker, latest: marker, updatedAt: stamp, raw: Data(marker.utf8))])
                        let deadline = ContinuousClock.now + .seconds(4)
                        while MacDeckNavigationProbe.last?.snapshot.items.contains(where: { $0.recordId == marker }) != true && ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        try require(MacDeckNavigationProbe.last?.snapshot.items.contains { $0.recordId == marker } == true, "final channel remains reactive without restart")
                        try require(MacDeckNavigationProbe.last?.query == accepted.query, "same real view query receives the live write")
                        try await store.writer.applyTombstones(workspaceId: workspace.id, [.thread(marker)])
                    }
                }
            }
        }
        print("PASS reused native Deck navigation \(rounds * 3) A-B-A-C loops / \(rounds * 12) selections"); fflush(stdout)
    }

}
#endif
