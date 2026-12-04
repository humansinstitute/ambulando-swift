import Foundation

extension WorkspaceSync {
    /// One coalesced generic journal job per existing boundary scheduler. Views remain SQLite-only.
    @discardableResult public func refreshCoreApplication(priority: SyncPriority, force: Bool) async -> Bool {
        guard let coreApplication else { return false }
        await engine.enqueue("core-journal", priority: priority, force: force, retries: SyncBackoff.readRetries) {
            try await coreApplication.catchUp()
        }
        return true
    }
}

extension WorkspaceSync {
    func backgroundRefreshCore(_ connection: ConnectionRecord, outbox: OutboxSender?, writes: WriteSender?, budget: Duration) async -> BackgroundRefreshReport {
        let started = Date()
        var report = BackgroundRefreshReport(result: .skippedLocked, startedAt: started, finishedAt: started)
        guard let coreApplication, case .unlocked(let npub) = await identity.state, npub == connection.signerNpub else {
            report.finishedAt = Date(); try? await store.writer.setState(BackgroundRefreshReport.stateKey, String(decoding: JSONEncoder().encode(report), as: UTF8.self)); return report
        }
        let outcome = await withTaskGroup(of: BackgroundRefreshReport.Result.self) { group in
            group.addTask {
                do {
                    try await engine.perform("core-journal", priority: .background) { try await coreApplication.catchUp() }
                    try Task.checkCancellation()
                    await outbox?.kick(connection); await writes?.kick(connection)
                    await engine.waitUntilIdle()
                    try Task.checkCancellation()
                    return .completed
                } catch is CancellationError { return .expired }
                catch { return .failed }
            }
            group.addTask { do { try await Task.sleep(for: budget) } catch { return .expired }; return .expired }
            let first = await group.next() ?? .expired
            group.cancelAll()
            if first == .expired { await engine.cancelAll() }
            return first
        }
        report.result = outcome; report.workspaces = 1; report.sentPending = outcome == .completed && (outbox != nil || writes != nil)
        report.finishedAt = Date()
        if outcome == .failed { report.error = "The app workspace could not refresh; cached work and pending changes are preserved." }
        try? await store.writer.setState(BackgroundRefreshReport.stateKey, String(decoding: JSONEncoder().encode(report), as: UTF8.self))
        return report
    }
}
