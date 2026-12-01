import XCTest
@testable import AmbulandoCore

/// Selective reads and burst coalescing of `LiveQuery`, and a thread-shaped snapshot over a real store: relevant
/// changes arrive, unrelated ones read nothing, and access removal reads everything again.
@MainActor
final class LiveQuerySelectiveTests: XCTestCase {
    struct Failed: Error {}

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [Set<ChangeKey>?] = []
        private var counts: [String: Int] = [:]
        var fail = false
        var delay: Duration?
        func record(_ changes: Set<ChangeKey>?) { lock.withLock { log.append(changes) } }
        func count(_ part: String) { lock.withLock { counts[part, default: 0] += 1 } }
        var all: [Set<ChangeKey>?] { lock.withLock { log } }
        func reads(_ part: String) -> Int { lock.withLock { counts[part] ?? 0 } }
    }

    func testFirstReadIsCompleteAndLaterReadsGetTheirChanges() async throws {
        let coalescer = ChangeCoalescer(interval: .milliseconds(5))
        let calls = Calls()
        let query = LiveQuery<Int>(initial: 0)
        query.start(changes: coalescer, matches: { $0.table != .tasks }) { changes, previous in
            calls.record(changes)
            return (previous ?? 0) + 1
        }
        try await Task.sleep(for: .milliseconds(60))
        await coalescer.record([ChangeKey(.members, "w")])
        try await Task.sleep(for: .milliseconds(60))
        await coalescer.record([ChangeKey(.tasks, "w")])   // not matching: no read
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.all.count, 2)
        XCTAssertNil(calls.all[0] as Set<ChangeKey>?, "the first read of a query reads everything")
        XCTAssertEqual(calls.all[1], [ChangeKey(.members, "w")])
        XCTAssertEqual(query.value, 2, "a selective read is given the value of the last read")
        // A restart (new screen, workspace or page) is a new query: its first read is complete again.
        query.start(changes: coalescer, matches: { _ in true }) { changes, previous in
            calls.record(changes)
            XCTAssertNil(previous)
            return 10
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.all.count, 3)
        XCTAssertNil(calls.all[2] as Set<ChangeKey>?, "restart reads everything")
        query.stop()
    }

    func testFailedSelectiveReadKeepsItsChangesForTheNextRead() async throws {
        let coalescer = ChangeCoalescer(interval: .milliseconds(5))
        let calls = Calls()
        let query = LiveQuery<Int>(initial: 0)
        query.start(changes: coalescer, matches: { _ in true }) { changes, previous in
            calls.record(changes)
            if calls.fail { throw Failed() }
            return (previous ?? 0) + 1
        }
        try await Task.sleep(for: .milliseconds(60))
        calls.fail = true
        await coalescer.record([ChangeKey(.reactions, "w")])
        try await Task.sleep(for: .milliseconds(60))
        calls.fail = false
        await coalescer.record([ChangeKey(.members, "w")])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.all.last, [ChangeKey(.reactions, "w"), ChangeKey(.members, "w")], "the failed read's changes are not lost")
        XCTAssertEqual(query.value, 2)
        query.stop()
    }

    func testFailedFirstReadIsRetriedCompletely() async throws {
        let coalescer = ChangeCoalescer(interval: .milliseconds(5))
        let calls = Calls()
        calls.fail = true
        let query = LiveQuery<Int>(initial: 0)
        query.start(changes: coalescer, matches: { _ in true }) { changes, _ in
            calls.record(changes)
            if calls.fail { throw Failed() }
            return 7
        }
        try await Task.sleep(for: .milliseconds(60))
        calls.fail = false
        await coalescer.record([ChangeKey(.members, "w")])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(calls.all.count, 2)
        XCTAssertNil(calls.all[1] as Set<ChangeKey>?, "no successful read yet: the next read is complete")
        XCTAssertEqual(query.value, 7)
        query.stop()
    }

    /// Batches arriving while a read is running merge into one following read instead of queueing a read each.
    func testBurstDuringASlowReadCoalescesIntoOneFollowingRead() async throws {
        let coalescer = ChangeCoalescer(interval: .milliseconds(2))
        let calls = Calls()
        let query = LiveQuery<Int>(initial: 0)
        query.start(changes: coalescer, matches: { _ in true }) { changes, previous in
            calls.record(changes)
            try await Task.sleep(for: .milliseconds(400))
            return (previous ?? 0) + 1
        }
        try await Task.sleep(for: .milliseconds(20))   // the first read is in flight
        for index in 0..<12 {
            await coalescer.record([ChangeKey(.messages, "w", chatScope: .conversation(channelId: "c", threadId: "t\(index)"))])
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertLessThanOrEqual(calls.all.count, 3, "12 batches during reads must not queue 12 reads (\(calls.all.count))")
        let delivered = calls.all.compactMap { $0 }.reduce(into: Set<ChangeKey>()) { $0.formUnion($1) }
        XCTAssertEqual(delivered.count, 12, "every change reaches a read")
        query.stop()
    }

    /// A thread-shaped snapshot over a real store, read part by part as the thread screen does.
    struct Snap: Sendable, Equatable { var messages: [String] = []; var people = 0; var reactions = 0 }

    func testThreadSnapshotReadsOnlyWhatChangesAffect() async throws {
        let store = try LocalStore(directory: temporaryDirectory(), coalesceInterval: .milliseconds(5))
        let w = Fixtures.workspaceId, c1 = Fixtures.channel1, c2 = Fixtures.channel2, thread = UUID().uuidString.lowercased()
        let root = MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: c1, threadId: thread, body: "root", createdAt: "2026-11-01T00:00:00Z")
        _ = try await store.writer.upsertMessages([root])
        let calls = Calls()
        let query = LiveQuery<Snap>(initial: Snap())
        query.start(store: store, matches: ChatInvalidation.thread(workspaceId: w, channelId: c1, threadId: thread)) { changes, previous in
            let refresh = ChatRefresh(changes)
            let kept = refresh.everything ? nil : previous
            var next = kept ?? Snap()
            if refresh.everything { calls.count("everything") }
            if kept == nil || refresh.messages || refresh.threads {
                calls.count("messages")
                next.messages = try await store.reader.threadMessages(workspaceId: w, threadId: thread, limit: 500).map(\.body)
            }
            if kept == nil || refresh.people {
                calls.count("people")
                next.people = try await store.reader.people(workspaceId: w).memberNpubs.count
            }
            if kept == nil || refresh.extras {
                calls.count("extras")
                next.reactions = try await store.reader.reactions(workspaceId: w, targetIds: next.messages.isEmpty ? [] : [root.id]).count
            }
            return next
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value.messages, ["root"])
        let base = (calls.reads("messages"), calls.reads("people"), calls.reads("extras"))

        // A sync burst in another channel reads nothing.
        let burst = (0..<200).map { MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: c2, body: "other \($0)", createdAt: "2026-11-02T00:00:00Z") }
        _ = try await store.writer.upsertMessages(burst)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(calls.reads("messages"), base.0)
        XCTAssertEqual(calls.reads("people"), base.1)
        XCTAssertEqual(calls.reads("extras"), base.2)

        // A reaction reads extras only, and arrives.
        try await store.writer.upsertReaction(ReactionRecord(workspaceId: w, id: UUID().uuidString.lowercased(), targetType: "message", targetId: root.id,
                                                             emoji: "👍", reactorNpub: TestKeys.npub, updatedAt: "2026-11-02T00:00:00Z"))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value.reactions, 1)
        XCTAssertEqual(calls.reads("messages"), base.0)
        XCTAssertEqual(calls.reads("people"), base.1)

        // A directory change reads people only.
        try await store.writer.replaceMembers(workspaceId: w, [try MemberRecord(workspaceId: w, raw: Fixtures.json(Fixtures.member(TestKeys.npub, name: "Pete")))])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value.people, 1)
        XCTAssertEqual(calls.reads("messages"), base.0)

        // A reply in this thread arrives (messages read again, people kept).
        let peopleBefore = calls.reads("people")
        _ = try await store.writer.upsertMessages([MessageRecord(workspaceId: w, id: UUID().uuidString.lowercased(), channelId: c1, threadId: thread, body: "reply",
                                                                 createdAt: "2026-11-03T00:00:00Z")])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value.messages, ["root", "reply"])
        XCTAssertEqual(calls.reads("people"), peopleBefore)

        // Removed records (access loss) read everything again and show no removed rows.
        let everything = calls.reads("everything")
        _ = try await store.writer.reconcileMessages(workspaceId: w, channelId: c1, threadId: nil, after: nil,
                                                     through: MessageKey(createdAt: "2027-01-01T00:00:00Z", id: "~"), keep: [])
        await store.changes.record([ChangeKey(.access, w)])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(query.value.messages, [])
        XCTAssertGreaterThan(calls.reads("everything"), everything)
        query.stop()
    }
}
