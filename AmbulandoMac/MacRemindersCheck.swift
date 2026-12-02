#if DEBUG
import AppKit
import AmbulandoCore

// Transport delay remains opt-in and belongs only to the isolated Test fixture.
enum MacRemindersFixture {
    static let slowTransport = MacRegressionMemory<Bool>()
    static let reads = MacPersonalTaskReads()
}

final class MacPersonalTaskReads: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    func record(_ request: URLRequest) {
        guard request.httpMethod == "GET", let path = request.url?.path,
              path.contains("/channels/"), path.hasSuffix("/tasks") else { return }
        lock.withLock { paths.append(path) }
    }
    func reset() { lock.withLock { paths.removeAll() } }
    func snapshot() -> [String] { lock.withLock { paths } }
}

extension MacThreadRegression {
    static func remindersCheck(_ window: NSWindow, model: AppModel) async throws {
        guard Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test", let fixture = model.fixture,
              let workspace = model.selectedWorkspace, let store = model.store, let connection = model.connection,
              let manager = model.manager, let sync = model.sync, let writes = model.writes else {
            throw Failure(description: "isolated Test fixture required")
        }
        print("REMINDERS_FIXTURE_DIRECTORY \(fixture.directory.path)")
        let board = try await manager.createDirectMessage(connection, workspace, scopeId: FixtureTower.scopeDMs, participantNpub: connection.signerNpub)
        let personal = fixture.tower.work.seedTask(scope: board.scopeId, channel: board.id, title: "Personal unassigned", state: "ready")
        fixture.tower.work.seedTask(scope: board.scopeId, channel: board.id, title: "Personal blocked", state: "blocked")
        fixture.tower.work.seedTask(scope: board.scopeId, channel: board.id, title: "Personal review", state: "review")
        fixture.tower.work.seedTask(scope: board.scopeId, channel: board.id, title: "Personal backlog", state: "backlog")
        fixture.tower.work.seedTask(scope: board.scopeId, channel: board.id, title: "Personal completed", state: "done")
        fixture.tower.work.seedTask(scope: FixtureTower.scopeAmbulando, channel: FixtureTower.generalChannel, title: "Shared assigned excluded", state: "new", assignee: connection.signerNpub)
        await sync.refreshPersonalTasks(connection, workspace, force: true)
        await sync.engine.waitUntilIdle()
        let cached = try await store.reader.task(workspaceId: workspace.id, id: personal)
        try require(cached != nil, "canonical personal cache populated")
        model.showWorkspaceHome(); await settle()
        model.selectContext(WorkContext(scopeId: FixtureTower.scopeAmbulando, channelId: FixtureTower.generalChannel))
        await settle()
        await sync.engine.waitUntilIdle() // Settle the existing Home/Deck refresh before attributing entry work.
        MacRemindersFixture.reads.reset()
        var entryReads: [String] = []
        var firstExitObservers: Int?
        for visit in 1...6 {
            MacRemindersFixture.slowTransport.save(true)
            let context = model.context
            let readStart = MacRemindersFixture.reads.snapshot().count
            let started = ContinuousClock.now
            try press(window, "sidebar.reminders")
            let routed = started.duration(to: .now)
            try require(model.remindersSelected, "sidebar opens destination synchronously")
            try require(model.context == context, "personal navigation preserves sidebar context")
            try await waitFor(window, "reminder.Personal unassigned", "cached personal task", seconds: 2)
            let populated = started.duration(to: .now)
            try require(populated < .milliseconds(750), "cached row visible within750ms with delayed transport")
            try require(find(window, "reminder.Shared assigned excluded") == nil && find(window, "reminders.other") == nil,
                        "no workspace aggregation")
            for title in ["Personal blocked", "Personal review", "Personal backlog"] {
                try require(find(window, "reminder.\(title)") != nil, "normal open states include \(title)")
            }
            try require(find(window, "reminder.Personal completed") == nil, "completed hidden by default")
            await sync.engine.waitUntilIdle()
            entryReads += MacRemindersFixture.reads.snapshot().dropFirst(readStart)
            MacRemindersFixture.slowTransport.save(false)
            let exitStart = ContinuousClock.now
            model.showWorkspaceHome()
            let exited = exitStart.duration(to: .now)
            await settle()
            await sync.engine.waitUntilIdle() // Home owns its independent broad refresh; measure it separately.
            let observers = await store.changes.observerCount
            if let firstExitObservers { try require(observers <= firstExitObservers + 1, "repeated exits do not accumulate observers") }
            else { firstExitObservers = observers }
            print("REMINDERS_OBSERVERS visit=\(visit) afterExit=\(observers)")
            print("REMINDERS_NAV visit=\(visit) route=\(routed) cachedRow=\(populated) exitDispatch=\(exited)")
        }
        let allReads = MacRemindersFixture.reads.snapshot()
        let navigationReads = entryReads
        print("REMINDERS_HOME_BOUNDARY channelTaskGETs=\(allReads.count - entryReads.count) outsideEntryWindows; Home refresh drained between visits")
        try require(navigationReads.allSatisfy { $0.hasSuffix("/channels/\(board.id)/tasks") }, "actual sidebar visits never fetch unrelated channel tasks")
        try require(navigationReads.count <= 1, "actual sidebar visits reuse fresh canonical cache")
        print("REMINDERS_READS sixActualEntries channelTaskGETs=\(navigationReads.count) unrelated=0")
        MacRemindersFixture.slowTransport.save(false)
        fixture.offline = true
        model.showReminders()
        try await waitFor(window, "reminder.Personal unassigned", "offline cached list")
        try press(window, "reminders.completed"); await settle()
        try await waitFor(window, "reminder.Personal completed", "Show completed uses original records")
        try snapshot(window, model: model, name: "personal-tasks-completed")
        try press(window, "reminders.completed"); await settle()
        try press(window, "reminder.Personal unassigned")
        try await waitFor(window, "task.state", "existing task detail and completion control")
        try require(model.tasksPath.last == .task(workspaceId: workspace.id, taskId: personal), "original task detail identity")
        // Exercise the same durable sender used by the task detail's state menu, while offline.
        try await writes.submit(WriteIntent(kind: .taskState, targetId: personal, payload: ["state": "done"]), connection: connection, workspace: workspace)
        model.tasksPath.removeLast(); await settle(); await settle()
        try require(find(window, "reminder.Personal unassigned") == nil, "pending completion removes open row")
        try press(window, "reminders.completed"); await settle()
        try await waitFor(window, "reminder.Personal unassigned", "pending completion retained under Show completed")
        let pending = try await store.reader.writes(connectionId: connection.id, workspaceId: workspace.id, targetId: personal)
        try require(pending.contains { $0.kind == .taskState && $0.isPending }, "canonical completion queue retained")
        fixture.offline = false
        await writes.kick(connection, force: true)
        await sync.engine.waitUntilIdle()
        let completed = try await store.reader.task(workspaceId: workspace.id, id: personal)
        try require(completed?.state == "done", "completion persisted on original task")
        try await store.writer.applyTombstones(workspaceId: workspace.id, [.task(personal)])
        await settle(); await settle()
        try require(find(window, "reminder.Personal unassigned") == nil, "active query hides revoked task")
        try snapshot(window, model: model, name: "personal-tasks-open")
        model.tasksPath = []
        try await waitFor(window, "tasks.new", "popping personal list restores ordinary Tasks root")
        model.showReminders()
        try await waitFor(window, "reminder.Personal blocked", "personal list reopens after root pop")
        fixture.offline = true
        await model.lock(); await settle()
        try require(find(window, "reminder.Personal blocked") == nil, "lock hides personal rows")
        await model.unlock(pin: FixtureEnvironment.pin)
        model.showReminders()
        try await waitFor(window, "reminder.Personal blocked", "same account offline cache restored", seconds: 10)
        model.selectWorkspace(FixtureTower.lab)
        for _ in 0..<100 {
            if model.selectedWorkspace?.id == FixtureTower.lab { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        model.showReminders(); await settle(); await settle()
        try require(find(window, "reminder.Personal blocked") == nil, "workspace boundary excludes old rows")
        fixture.offline = false
        print("REMINDERS_PASS six delayed cached entry/exit loops; unassigned and all normal open states; no shared aggregation; Show completed; canonical detail; durable offline completion; tombstone; lock and workspace boundary. Synthetic fixture, not live MacBook acceptance.")
    }
}
#endif
