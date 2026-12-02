import XCTest
@testable import AmbulandoCore

private actor ReactionGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !opened { await withCheckedContinuation { waiters.append($0) } }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private struct GatedReactions: HTTPTransport {
    let base: StubTransport
    let entered: ReactionGate
    let release: ReactionGate
    let order: LockedValue<[String]>
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url!.path.hasSuffix("/reactions") {
            // One transport in flight in this test, so the read/append is deterministic.
            order.value += ["reaction"]
            if order.value.count == 1 {
                await entered.open()
                await release.wait()
            }
        } else if request.url!.path.contains("/tasks/") {
            order.value += ["task"]
        }
        return try await base.send(request)
    }
}

private actor ConcurrentReactions: HTTPTransport {
    let base: StubTransport
    let entered: ReactionGate
    let release: ReactionGate
    private(set) var order: [String] = []
    private(set) var peak = 0
    private var active = 0
    init(base: StubTransport, entered: ReactionGate, release: ReactionGate) {
        self.base = base; self.entered = entered; self.release = release
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url!.path.hasSuffix("/reactions") {
            order.append("reaction")
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            if active == 3 { await entered.open() }
            await release.wait()
            try await Task.sleep(for: .milliseconds(5))
            return try await base.send(request)
        }
        if request.url!.path.contains("/tasks/") { order.append("task") }
        return try await base.send(request)
    }
}

final class ReactionSchedulingTests: XCTestCase {
    func testGlobalConcurrencyBoundAndForegroundPriorityWithFullPool() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let task = h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Priority")
        let ids = (0..<45).map { _ in UUID().uuidString.lowercased() }
        let entered = ReactionGate(), release = ReactionGate()
        let transport = ConcurrentReactions(base: h.transport, entered: entered, release: release)
        let engine = SyncEngine(maxConcurrent: 3)
        let sync = WorkspaceSync(store: h.store, engine: engine, identity: h.chat.identity, transport: transport)
        await sync.refreshReactions(h.connection, h.workspace, scope: "channel", messageIds: ids)
        await entered.wait()
        await sync.refreshTask(h.connection, h.workspace, taskId: task)
        await release.open()
        await engine.waitUntilIdle()
        let order = await transport.order, peak = await transport.peak
        XCTAssertEqual(peak, 3, "all reads use the engine's existing concurrency bound")
        XCTAssertLessThanOrEqual(order.prefix { $0 != "task" }.count, 3)
        XCTAssertEqual(order.filter { $0 == "reaction" }.count, WorkspaceSync.reactionTargetLimit)
        print("REACTION_POOL maxConcurrent=3 peak=\(peak) readsBeforeTask=\(order.prefix { $0 != "task" }.count) targets=40")
    }

    func testUnchangedReactionReadsDoNotPublish() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let w = h.workspace.id, target = UUID().uuidString.lowercased()
        let row = ReactionRecord(workspaceId: w, id: UUID().uuidString.lowercased(), targetType: "message", targetId: target,
            emoji: "heart", reactorNpub: TestKeys.npub, updatedAt: "today")
        func revision() -> UInt64 { h.store.changes.revisions.value(of: [.reactions]) }
        let empty = revision()
        try await h.store.writer.replaceReactions(workspaceId: w, targets: [target], [])
        XCTAssertEqual(revision(), empty, "empty per-target reads must not trigger a screen reload")
        try await h.store.writer.replaceReactions(workspaceId: w, targets: [target], [row])
        let added = revision()
        XCTAssertGreaterThan(added, empty)
        try await h.store.writer.replaceReactions(workspaceId: w, targets: [target], [row])
        XCTAssertEqual(revision(), added)
        try await h.store.writer.replaceReactions(workspaceId: w, targets: [target], [])
        XCTAssertGreaterThan(revision(), added, "removal still publishes")
        let removed = revision()
        try await h.store.writer.replaceReactions(workspaceId: w, targets: [target], [])
        XCTAssertEqual(revision(), removed)
    }

    func testTaskNavigationCanRunBetweenReactionTargets() async throws {
        for count in [2, 40] { try await checkNavigation(count: count) }
    }

    private func checkNavigation(count: Int) async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let task = h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Open task")
        let ids = (0..<count).map { _ in h.chat.tower.seed(channel: Fixtures.channel1, body: "Post")["id"] as! String }
        let entered = ReactionGate(), release = ReactionGate(), order = LockedValue<[String]>([])
        let engine = SyncEngine(maxConcurrent: 1)
        let sync = WorkspaceSync(store: h.store, engine: engine, identity: h.chat.identity,
            transport: GatedReactions(base: h.transport, entered: entered, release: release, order: order))
        await sync.refreshReactions(h.connection, h.workspace, scope: Fixtures.channel1, messageIds: ids)
        await entered.wait()
        await sync.refreshTask(h.connection, h.workspace, taskId: task)
        await release.open()
        await engine.waitUntilIdle()
        let beforeTask = order.value.prefix { $0 != "task" }.count
        print("REACTION_NAVIGATION targets=\(count) reactionReadsBeforeTask=\(beforeTask)")
        XCTAssertEqual(beforeTask, 1, "user navigation must wait for at most the in-flight target, not the entire reaction waterfall")
        XCTAssertEqual(order.value.filter { $0 == "reaction" }.count, count, "all targets still reconcile")
        let saved = try await h.store.reader.task(workspaceId: h.workspace.id, id: task)
        XCTAssertEqual(saved?.title, "Open task")
    }

    func testOverlappingChannelAndThreadCallersCoalesceTargets() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let ids = (0..<40).map { _ in UUID().uuidString.lowercased() }
        let entered = ReactionGate(), release = ReactionGate(), order = LockedValue<[String]>([])
        let engine = SyncEngine(maxConcurrent: 1)
        let sync = WorkspaceSync(store: h.store, engine: engine, identity: h.chat.identity,
            transport: GatedReactions(base: h.transport, entered: entered, release: release, order: order))
        await sync.refreshReactions(h.connection, h.workspace, scope: "channel", messageIds: ids)
        await entered.wait()
        for index in 0..<10 {
            await sync.refreshReactions(h.connection, h.workspace, scope: index.isMultiple(of: 2) ? "channel" : "thread", messageIds: ids + [ids.last!])
        }
        await release.open()
        await engine.waitUntilIdle()
        let requests = h.transport.recorded.filter { $0.url!.path.hasSuffix("/reactions") }
        let targets = requests.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "target_id" }?.value }
        XCTAssertEqual(Set(targets), Set(ids))
        XCTAssertLessThanOrEqual(requests.count, 41, "one running target may rerun; queued targets merge across both views")
    }

    func testPauseDropsQueuedTargetsAndLateResponseCannotEraseCache() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let ids = (0..<40).map { _ in UUID().uuidString.lowercased() }
        let row = ReactionRecord(workspaceId: h.workspace.id, id: UUID().uuidString.lowercased(), targetType: "message", targetId: ids[0],
            emoji: "heart", reactorNpub: TestKeys.npub, updatedAt: "today")
        try await h.store.writer.replaceReactions(workspaceId: h.workspace.id, targets: ids, [row])
        let entered = ReactionGate(), release = ReactionGate(), order = LockedValue<[String]>([])
        let engine = SyncEngine(maxConcurrent: 1)
        let sync = WorkspaceSync(store: h.store, engine: engine, identity: h.chat.identity,
            transport: GatedReactions(base: h.transport, entered: entered, release: release, order: order))
        await sync.refreshReactions(h.connection, h.workspace, scope: "channel", messageIds: ids)
        await entered.wait()
        await engine.pause()
        await release.open()
        await engine.waitUntilIdle()
        XCTAssertEqual(order.value.count, 1)
        let cached = try await h.store.reader.reactions(workspaceId: h.workspace.id, targetIds: ids)
        XCTAssertEqual(cached, [row])
    }

    func testFailedTargetKeepsCacheWhileOthersCompleteAndLaterRefreshRepairsIt() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let ids = (0..<2).map { _ in UUID().uuidString.lowercased() }
        let rows = ids.map { ReactionRecord(workspaceId: h.workspace.id, id: UUID().uuidString.lowercased(), targetType: "message", targetId: $0,
            emoji: "heart", reactorNpub: TestKeys.npub, updatedAt: "today") }
        try await h.store.writer.replaceReactions(workspaceId: h.workspace.id, targets: ids, rows)
        let failing = LockedValue(true)
        let transport = StubTransport { request in
            let target = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "target_id" }?.value
            if target == ids[0], failing.value { return (503, ["code": "unavailable"]) }
            return try h.transport.handlerResult(request)
        }
        let sync = WorkspaceSync(store: h.store, engine: h.engine, identity: h.chat.identity, transport: transport)
        await sync.refreshReactions(h.connection, h.workspace, scope: "channel", messageIds: ids)
        await h.engine.waitUntilIdle()
        let kept = try await h.store.reader.reactions(workspaceId: h.workspace.id, targetIds: ids)
        XCTAssertEqual(kept, [rows[0]], "failure is not an empty list, while the other target reconciles")
        failing.value = false
        await sync.refreshReactions(h.connection, h.workspace, scope: "channel", messageIds: ids)
        await h.engine.waitUntilIdle()
        let repaired = try await h.store.reader.reactions(workspaceId: h.workspace.id, targetIds: ids)
        XCTAssertTrue(repaired.isEmpty)
    }
}
