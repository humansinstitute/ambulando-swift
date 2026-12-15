#if DEBUG
import AppKit
import AmbulandoCore
import QuartzCore

/// Fixture-only scroll regression. Measures real run-loop frame cadence while an NSScrollView is driven at a
/// constant velocity from a display link, with optional concurrent sync writes.
@MainActor final class ScrollLabDriver: NSObject {
    var scroll: NSScrollView
    let speed: CGFloat           // points per second
    var last: CFTimeInterval = 0
    var intervals: [Double] = []
    var tickCost: [Double] = []   // ms spent in the tick itself
    var heavy: [String] = []
    var tickCPU: [Double] = []
    var frameCPU: [Double] = []   // main-thread CPU between consecutive ticks (includes the display cycle work)
    var lastCPU: Double = 0
    let begin = CACurrentMediaTime()
    var dir: CGFloat = 1
    var y: CGFloat = 0
    init(scroll: NSScrollView, speed: CGFloat) { self.scroll = scroll; self.speed = speed }
    static func cpu() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard r == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
    }
    @objc func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let t0 = now
        let cpuNow = ScrollLabDriver.cpu()
        if lastCPU != 0 { frameCPU.append(cpuNow - lastCPU) }
        if last != 0 { intervals.append((now - last) * 1000) }
        let dt = last == 0 ? 0 : now - last
        last = now
        guard let doc = scroll.documentView else { return }
        let travel = max(0, doc.bounds.height - scroll.contentView.bounds.height)
        y += dir * speed * CGFloat(dt)
        if y > travel { y = travel; dir = -1 }
        if y < 0 { y = 0; dir = 1 }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? y : travel - y))
        scroll.reflectScrolledClipView(scroll.contentView)
        let cost = (CACurrentMediaTime() - t0) * 1000
        tickCPU.append(ScrollLabDriver.cpu() - cpuNow)
        lastCPU = cpuNow
        tickCost.append(cost)
        if cost > 30 { heavy.append(String(format: "t=%.1fs y=%.0f dir=%.0f cost=%.0fms", now - begin, y, dir, cost)) }
    }
}

extension MacThreadRegression {
    /// Deliver phased wheel events to the actual thread. Direct clip scrolling skips SwiftUI interaction phases.
    private static func swipe(_ scroll: NSScrollView, _ delta: Int32) async throws {
        for phase: Int64 in [1] + Array(repeating: 2, count: 15) + [4] {
            let dy: Int32 = phase == 2 ? delta : 0
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: dy, wheel2: 0, wheel3: 0) else {
                throw Failure(description: "Cannot create wheel event")
            }
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            guard let wheel = NSEvent(cgEvent: event) else { throw Failure(description: "Missing wheel") }
            scroll.scrollWheel(with: wheel)
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(700))
    }

    private static func checkThreadGestures(_ scroll: NSScrollView, window: NSWindow,
                                            receive: (Bool) async throws -> Void) async throws {
        let start = scroll.contentView.bounds.minY
        let before = MacHangDiagnostics.shared.snapshot()
        for _ in 0..<10 {
            try await swipe(scroll, 20)
            try require(abs(scroll.contentView.bounds.minY - start) > 80, "Wheel failed to leave latest")
            try await swipe(scroll, -60)
            try require(abs(scroll.contentView.bounds.minY - start) < 80, "Wheel failed to return")
        }
        let after = MacHangDiagnostics.shared.snapshot()
        let starts = after["thread.query.start", default: 0] - before["thread.query.start", default: 0]
        let bodies = after["message.cell.body", default: 0] - before["message.cell.body", default: 0]
        print("LAB gestures=10 starts=\(starts) cells=\(bodies)")
        try require(starts == 0 && bodies < ThreadView.renderPageSize, "Gestures restarted query or rebuilt rows")

        try await receive(false)
        try await Task.sleep(for: .milliseconds(700))
        try await swipe(scroll, 20)
        let offset = scroll.contentView.bounds.minY
        try await receive(true)
        try require(abs(offset - scroll.contentView.bounds.minY) < 60, "Arrival moved the reading position")
        try require(!containsText(window, "Scroll fixture arrival"), "Arrival replaced the pinned page")
        try press(window, "thread.newer")
        for _ in 0..<40 {
            if containsText(window, "Scroll fixture arrival") { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure(description: "Arrival unavailable on newest page")
    }

    private static func labLargestScroll(_ root: NSView, minWidth: CGFloat) -> NSScrollView? {
        var best: (NSScrollView, CGFloat)?
        func visit(_ view: NSView) {
            if let s = view as? NSScrollView, s.bounds.width >= minWidth, let h = s.documentView?.bounds.height, h > s.bounds.height + 100 {
                let area = s.bounds.width * s.bounds.height
                if area > (best?.1 ?? 0) { best = (s, area) }
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return best?.0
    }

    private static func pct(_ s: [Double], _ p: Double) -> Double {
        guard !s.isEmpty else { return 0 }
        let a = s.sorted(); return a[min(a.count - 1, Int(Double(a.count) * p / 100))]
    }

    static func scrollLab(_ window: NSWindow, model: AppModel) async throws {
        let env = ProcessInfo.processInfo.environment
        let view = env["SCROLL_LAB_VIEW"] ?? "deck"            // deck | channeldeck | thread
        let sync = env["SCROLL_LAB_SYNC"] == "1"
        let seconds = Double(env["SCROLL_LAB_SECONDS"] ?? "8") ?? 8
        let speed = CGFloat(Double(env["SCROLL_LAB_SPEED"] ?? "1500") ?? 1500)
        let label = env["SCROLL_LAB_LABEL"] ?? "lab"
        let rows = Int(env["SCROLL_LAB_ROWS"] ?? "120") ?? 120
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let store = model.store, let w = model.selectedWorkspace?.id, let connection = model.connection?.id,
              let workspace = model.selectedWorkspace else { throw NSError(domain: "lab", code: 1) }
        if view != "thread" { fixture.offline = true }
        UserDefaults.standard.set(true, forKey: AppMode.chatPreference)
        model.showWorkspaceHome()
        try await Task.sleep(for: .seconds(1))
        let channel = FixtureTower.generalChannel, scope = FixtureTower.scopeAmbulando
        let actor = Bech32.encode(hrp: "npub", data: Data(repeating: 0x81, count: 32))
        let profile = Bech32.encode(hrp: "npub", data: Data(repeating: 0x82, count: 32))
        let origin = FixtureEnvironment.origin
        let start = ServerClock.shared.now(origin: origin), stamp = start.ISO8601Format()
        if view != "thread" {
            let seeds = (0..<rows).map { i in
                TaskRecord(workspaceId: w, id: "seed-\(i)", scopeId: scope, channelId: channel, title: "Deck scroll \(i) with a moderately long title to wrap on narrow widths",
                           description: nil, state: "ready", priority: "rock", assignedToNpub: nil, rowVersion: 1, createdAt: stamp,
                           updatedAt: start.addingTimeInterval(-Double(i % 5) * 86400 - Double(i)).ISO8601Format())
            }
            try await store.writer.upsertTasks(workspaceId: w, seeds)
            // Messages as activity rows with distinct threads
            let msgs = (0..<rows).map { i in
                MessageRecord(workspaceId: w, id: String(format: "lab-msg-%03d", i), channelId: channel, threadId: "lab-thread-\(i)",
                              body: "Seeded message \(i) with some body text so the row has a subtitle", senderNpub: profile,
                              createdAt: start.addingTimeInterval(-Double(i % 5) * 86400 - Double(i) * 30).ISO8601Format())
            }
            try await store.writer.upsertMessages(msgs)
        }
        let design = FixtureTower.designChannel
        var richThread: String?
        if view == "thread" {
            let bodies = performanceRichBodies()
            let rootBody = "Scroll lab rich thread root"
            fixture.tower.postAsMember(channel: design, body: rootBody)
            model.openChannel(design, in: workspace, force: true)
            var root: MessageRecord?
            for _ in 0..<100 {
                root = try await store.reader.latestMessages(workspaceId: w, channelId: design, limit: 200).first { $0.body == rootBody }
                if root != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard let root, let t = root.threadId else { throw NSError(domain: "lab", code: 2) }
            richThread = t
            for i in 0..<60 { fixture.tower.postAsMember(channel: design, body: bodies[i % bodies.count] + "\n\nReply \(i + 1)", threadId: t) }
            model.openThread(t, channelId: design, in: workspace)
            for _ in 0..<150 {
                if try await store.reader.threadMessageIds(workspaceId: w, threadId: t).count >= 61 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try require(try await store.reader.threadMessageIds(workspaceId: w, threadId: t).count >= 61, "Incomplete rich thread")
        }
        func surface() -> NSScrollView? {
            guard let root = window.contentView else { return nil }
            if view == "thread" { return threadScrollView(window) }
            return labLargestScroll(root, minWidth: 450)
        }
        switch view {
        case "deck": model.showWorkspaceHome(); model.mode = .deck
        case "channeldeck": model.selectContext(WorkContext(scopeId: scope, channelId: channel)); model.mode = .deck
        default: model.openInChat(channelId: design, threadId: richThread)
        }
        try await Task.sleep(for: .seconds(3))
        guard let scroll = surface() else { throw Failure(description: "Missing scroll fixture") }
        let sz = scroll.documentView?.bounds.height ?? 0
        print("LAB \(label) view=\(view) sync=\(sync) window=\(Int(window.frame.width))x\(Int(window.frame.height)) viewport=\(Int(scroll.bounds.height)) doc=\(Int(sz)) screen=\(window.screen?.maximumFramesPerSecond ?? 0)Hz pid=\(getpid())")
        if env["SCROLL_LAB_GESTURES"] == "1" {
            if let richThread {
                try await checkThreadGestures(scroll, window: window) { pinned in
                    fixture.tower.postAsMember(channel: design, body: pinned ? "Scroll fixture arrival" : "Following latest", threadId: richThread)
                    model.openThread(richThread, channelId: design, in: workspace)
                    for _ in 0..<80 {
                        if pinned ? find(window, "thread.newer") != nil : containsText(window, "Following latest") { return }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    throw Failure(description: "Missing reply or page control after arrival, pinned=\(pinned)")
                }
            } else {
                let start = scroll.contentView.bounds.minY
                try await swipe(scroll, -60)
                try require(abs(scroll.contentView.bounds.minY - start) > 300, "Deck did not scroll")
                try await swipe(scroll, 80)
                try require(abs(scroll.contentView.bounds.minY - start) < 80, "Deck did not return")
                let priorBodies = MacHangDiagnostics.shared.snapshot()["deck.activity.body", default: 0]
                var height = sz
                for page in 2...4 {
                    let started = CACurrentMediaTime()
                    try press(window, "deck.inbox.more")
                    for _ in 0..<100 {
                        if (scroll.documentView?.bounds.height ?? 0) > height + 500 { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let expanded = scroll.documentView?.bounds.height ?? 0
                    try require(expanded > height + 500, "Deck failed to grow from \(height) to \(expanded), requested \(model.deckMemories.values.map(\.visible))")
                    print("LAB page=\(page) expandedMS=\((CACurrentMediaTime() - started) * 1000) height=\(expanded)")
                    height = expanded
                    await settle()
                }
                let added = MacHangDiagnostics.shared.snapshot()["deck.activity.body", default: 0] - priorBodies
                print("LAB expansion cell evaluations=\(added)")
                try require(priorBodies >= DeckInbox.pageSize && added < DeckInbox.pageSize * 2,
                            "Expansion materialized offscreen pages")
                let saved = model.context
                model.selectContext(view == "deck" ? WorkContext(scopeId: scope, channelId: channel) : .home)
                try await Task.sleep(for: .seconds(1))
                let started = CACurrentMediaTime()
                model.selectContext(saved)
                for _ in 0..<150 {
                    if (surface()?.documentView?.bounds.height ?? 0) >= height - 100 {
                        print("LAB restoredMS=\((CACurrentMediaTime() - started) * 1000)")
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                try require((surface()?.documentView?.bounds.height ?? 0) >= height - 100, "Deck lost pagination")
            }
            print("PASS scroll gestures \(view)")
            return
        }
        if env["SCROLL_LAB_EXPANDED"] == "1" {
            for _ in 0..<3 {
                try press(window, "deck.inbox.more")
                try await Task.sleep(for: .milliseconds(700))
            }
            let expanded = scroll.documentView?.bounds.height ?? 0
            try require(expanded > sz * 2, "Deck expansion missing")
            print("LAB expanded height=\(expanded)")
        }
        let driver = ScrollLabDriver(scroll: scroll, speed: speed)
        let link = window.displayLink(target: driver, selector: #selector(ScrollLabDriver.tick(_:)))
        let (ticks, feed) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let writer = Task.detached {
            for await tick in ticks {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(80))
                let now = ServerClock.shared.now(origin: origin).ISO8601Format()
                try await store.writer.upsertTasks(workspaceId: w, [TaskRecord(workspaceId: w, id: "storm", scopeId: scope, channelId: channel,
                    title: "Live task \(tick)", description: nil, state: "in_progress", priority: "rock", assignedToNpub: actor, rowVersion: tick,
                    createdAt: stamp, updatedAt: now, raw: Data("{\"row_version\":\(tick)}".utf8))])
                try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: String(format: "sync-%04d", tick), channelId: channel,
                    threadId: "sync-review", body: "Live reply \(tick)", senderNpub: profile, createdAt: now)])
                let raw = try JSONSerialization.data(withJSONObject: ["workspace_id": w, "id": FixtureTower.uuid(901, "f1c7dddd"), "agent_npub": actor, "display_name": "Live agent \(tick)", "row_version": tick])
                try await store.writer.replaceWorkspaceAgents(workspaceId: w, [WorkspaceAgentRecord(raw: raw)])
                let key = String(repeating: "82", count: 32)
                try await store.writer.recordProfileCheck(connectionId: connection, found: [ProfileRecord(pubkey: key, npub: profile, displayName: "Live profile \(tick)", eventId: String(tick), eventCreatedAt: tick, status: .found, checkedAt: Date())], checked: [key: profile], at: Date())
            }
        }
        let before = MacHangDiagnostics.shared.snapshot()
        link.add(to: .main, forMode: .common)
        print("SCROLL_BEGIN \(label)"); fflush(stdout)
        let cpu0 = ScrollLabDriver.cpu(), t0 = CACurrentMediaTime()
        var n = 0
        while CACurrentMediaTime() - t0 < seconds {
            if sync { feed.yield(n); n += 1 }
            try await Task.sleep(for: .milliseconds(100))
        }
        let cpu = ScrollLabDriver.cpu() - cpu0, wall = (CACurrentMediaTime() - t0) * 1000
        link.invalidate()
        feed.finish()
        try await writer.value
        let after = MacHangDiagnostics.shared.snapshot()
        for key in ["thread.query.start", "message.cell.body", "deck.activity.body"] {
            print("LAB \(key)=\(after[key, default: 0] - before[key, default: 0])")
        }
        let iv = Array(driver.intervals.dropFirst(30))   // drop warm-up frames
        try require(!iv.isEmpty && driver.scroll.window != nil, "Missing frame samples or detached scroll view")
        let nominal = 1000 / Double(max(1, window.screen?.maximumFramesPerSecond ?? 60))
        let hitch = iv.reduce(0) { $0 + max(0, $1 - nominal) }
        print(String(format: "LAB %@ RESULT frames=%d nominal=%.1fms p95=%.1f p99=%.1f max=%.1f over2x=%d over4x=%d hitch=%.0fms (%.1f%% of wall) mainCPU=%.0fms (%.0f%% of wall) tickCost p50=%.2f p99=%.2f max=%.2f",
                     label, iv.count, nominal, pct(iv, 95), pct(iv, 99), iv.max() ?? 0, iv.filter { $0 > nominal * 2 }.count, iv.filter { $0 > nominal * 4 }.count,
                     hitch, hitch / wall * 100, cpu, cpu / wall * 100, pct(driver.tickCost, 50), pct(driver.tickCost, 99), driver.tickCost.max() ?? 0))
        let fc = Array(driver.frameCPU.dropFirst(30)), tc = Array(driver.tickCPU.dropFirst(30))
        print(String(format: "LAB %@ CPU perFrame(main-thread CPU between ticks) p50=%.2f p95=%.2f p99=%.2f max=%.2f sum=%.0fms | inTick p50=%.2f p95=%.2f p99=%.2f max=%.2f sum=%.0fms | frames=%d",
                     label, pct(fc, 50), pct(fc, 95), pct(fc, 99), fc.max() ?? 0, fc.reduce(0, +), pct(tc, 50), pct(tc, 95), pct(tc, 99), tc.max() ?? 0, tc.reduce(0, +), fc.count))
        print("HEAVY \(driver.heavy.prefix(40).joined(separator: " | "))")
        fflush(stdout)
    }
}

#endif
