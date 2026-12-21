import Foundation

/// Lifetime is one WorkspaceSync, never a process-global freshness cache. Keys contain the full account,
/// connection and workspace boundary. Navigation and unchanged notification polls may reuse a baseline; reconciliation always dirties it.
actor InboxSnapshots {
    private var running: [String: Task<Void, Error>] = [:]
    private var scoped: [String: Task<Bool, Error>] = [:]
    private var fileRunning: [String: Task<Void, Error>] = [:]
    private var pendingFileIds: [String: Set<String>] = [:]
    private var dirty = Set<String>()
    private var baselines = Set<String>()
    private var gone: [String: ContinuousClock.Instant] = [:]
    static let goneLifetime: Duration = .seconds(600)

    /// View states can outlive their record. A record Tower says does not exist (404, or 400 resource-not-found; never a
    /// 403, which can be lifted) is not fetched again for a while, so leftovers do not use up the hydration budget that
    /// readable records need. Entries expire, and any access change for the workspace clears them.
    func isGone(_ resource: String) -> Bool {
        guard let until = gone[resource] else { return false }
        if ContinuousClock.now < until { return true }
        gone[resource] = nil
        return false
    }
    func markGone(_ resource: String) { gone[resource] = ContinuousClock.now + Self.goneLifetime }

    func hasBaseline(_ key: String) -> Bool { baselines.contains(key) }
    func markBaseline(_ key: String) { baselines.insert(key) }

    func recordChangedFiles(_ key: String, ids: Set<String>) {
        guard !ids.isEmpty else { return }
        pendingFileIds[key, default: []].formUnion(ids)
    }

    func takeChangedFiles(_ key: String) -> Set<String> {
        pendingFileIds.removeValue(forKey: key) ?? []
    }

    func restoreChangedFiles(_ key: String, ids: Set<String>) {
        guard !ids.isEmpty else { return }
        pendingFileIds[key, default: []].formUnion(ids)
    }

    func refresh(_ key: String, reuseBaseline: Bool, work: @escaping @Sendable () async throws -> Void) async throws {
        while let task = scoped[key] ?? fileRunning[key].map({ t in Task<Bool, Error> { try await t.value; return true } }) {
            _ = try? await task.value
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        if let task = running[key] {
            if !reuseBaseline { dirty.insert(key) }
            try await task.value
            try Task.checkCancellation()
            return
        }
        if reuseBaseline && baselines.contains(key) { return }
        let task = Task { try await self.run(key, work: work) }
        running[key] = task
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: { task.cancel() }
    }

    /// Keep a complete snapshot from deleting a row that a newer scoped read just added.
    func refreshScoped(_ key: String, work: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
        while running[key] != nil || scoped[key] != nil {
            try Task.checkCancellation()
            if let task = running[key] { _ = try? await task.value }
            else if let task = scoped[key] { _ = try? await task.value }
        }
        try Task.checkCancellation()
        let task = Task {
            defer { scoped[key] = nil }
            return try await work()
        }
        scoped[key] = task
        return try await withTaskCancellationHandler {
            let complete = try await task.value
            try Task.checkCancellation()
            return complete
        } onCancel: { task.cancel() }
    }

    /// Serializes incremental or complete file-inbox reconciliation against full inbox snapshots for the same workspace.
    func refreshFileInbox(_ key: String, work: @escaping @Sendable () async throws -> Void) async throws {
        while running[key] != nil || fileRunning[key] != nil {
            try Task.checkCancellation()
            if let task = running[key] { _ = try? await task.value }
            else if let task = fileRunning[key] { _ = try? await task.value }
        }
        try Task.checkCancellation()
        let task = Task {
            defer { fileRunning[key] = nil }
            try await work()
        }
        fileRunning[key] = task
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: { task.cancel() }
    }

    func isDirty(_ key: String) -> Bool { dirty.contains(key) }

    func invalidate(_ key: String) {
        baselines.remove(key)
        gone = gone.filter { !$0.key.hasPrefix(key + "/") }
        if running[key] != nil { dirty.insert(key) }
    }

    private func run(_ key: String, work: @escaping @Sendable () async throws -> Void) async throws {
        defer { running[key] = nil; dirty.remove(key) }
        do {
            repeat {
                dirty.remove(key)
                let subsumed = pendingFileIds.removeValue(forKey: key) ?? []
                try Task.checkCancellation()
                do {
                    try await work()
                } catch {
                    if !subsumed.isEmpty { pendingFileIds[key, default: []].formUnion(subsumed) }
                    throw error
                }
                try Task.checkCancellation()
            } while dirty.contains(key)
            baselines.insert(key)
        } catch {
            baselines.remove(key)
            throw error
        }
    }
}
