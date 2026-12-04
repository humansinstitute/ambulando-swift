import XCTest
import SQLite3
@testable import AmbulandoCore

private extension StoreReader {
    func timedDeck(workspace: String, channels: [String]? = nil) throws -> Int {
        var ticks = 0
        let start = ContinuousClock.now
        return try withUnsafeMutablePointer(to: &ticks) { count in
            sqlite3_progress_handler(db.handle, 1_000, { context in
                let count = context!.assumingMemoryBound(to: Int.self)
                count.pointee += 1
                return count.pointee > 10_000 ? 1 : 0
            }, count)
            defer {
                sqlite3_progress_handler(db.handle, 0, nil, nil)
                print("DECK_LOADING instructions=\(count.pointee * 1_000) elapsed=\(start.duration(to: .now))")
            }
            return try deckThreads(workspaceId: workspace, channelIds: channels).count
        }
    }
    func deckBlockingProbe(workspace: String, channels: [String]? = nil, started: @Sendable () -> Void) throws -> Int {
        var deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        return try withUnsafeMutablePointer(to: &deadline) { end in
            sqlite3_progress_handler(db.handle, 1_000, { context in
                DispatchTime.now().uptimeNanoseconds >= context!.assumingMemoryBound(to: UInt64.self).pointee ? 1 : 0
            }, end)
            defer { sqlite3_progress_handler(db.handle, 0, nil, nil) }
            started()
            return try deckThreads(workspaceId: workspace, channelIds: channels).count
        }
    }

}

/// Actual Deck store projection, with retained workspace history rather than a nearly empty fresh install.
/// Instruction budget catches shared-reader starvation independently of build-host scheduling.
final class DeckLoadingLatencyTests: XCTestCase {
    private func retainedHistory(canonicalSources: Bool = false) async throws -> ChatHarness {
        let h = try await ChatHarness.make()
        let db = try SQLiteConnection(path: h.store.path, readOnly: false)
        try db.transaction {
            let thread = try db.prepare("INSERT INTO threads(workspace_id,id,channel_id,source_message_id,title,row_version,updated_at,raw) VALUES(?,?,?,?,'Retained discussion',1,'1',?)")
            let message = try db.prepare("INSERT INTO messages(workspace_id,id,channel_id,thread_id,body,sender_npub,created_at,updated_at,row_version,raw) VALUES(?,?,?,?,?,?,?,?,1,?)")
            for t in 0..<1_200 {
                let id = "discussion-\(t)", channel = "history-\(t % 6)"
                try thread.run([.text(h.workspace.id), .text(id), .text(channel), canonicalSources ? .text("\(id)-0") : .null, .blob(Data("{}".utf8))])
                for m in 0..<40 {
                    let stamp = String(format: "2026-11-30T%02d:%02d:%02dZ", t / 60, t % 60, m)
                    try message.run([.text(h.workspace.id), .text("\(id)-\(m)"), .text(channel), .text(id),
                        .text("Cached reply \(m)"), .text(TestKeys.npub), .text(stamp), .text(stamp), .blob(Data("{}".utf8))])
                }
            }
        }
        return h
    }

    func testScopedCanonicalDeckLoadsWithinReaderWorkBudget() async throws {
        let h = try await retainedHistory(canonicalSources: true)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        for channels: [String]? in [nil, ["history-0"], ["history-0", "history-1"]] {
            let count = try await h.store.reader.timedDeck(workspace: h.workspace.id, channels: channels)
            XCTAssertEqual(count, channels?.count == 1 ? 200 : 300)
        }
    }

    func testRetainedDeckLoadsWithinReaderWorkBudget() async throws {
        let h = try await retainedHistory()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        for _ in 0..<2 {
            let count = try await h.store.reader.timedDeck(workspace: h.workspace.id)
            XCTAssertEqual(count, 300)
        }
        let reopened = try LocalStore(directory: h.directory.appendingPathComponent("Store"))
        for attempt in 0..<2 {
            let start = ContinuousClock.now
            let snapshot = try await DeckInboxLoader.load(store: reopened, workspaceId: h.workspace.id, context: .home,
                viewer: TestKeys.npub, origin: nil, windowed: false)
            let elapsed = start.duration(to: .now)
            print("DECK_SNAPSHOT \(attempt == 0 ? "reopened" : "warm") elapsed=\(elapsed) items=\(snapshot.items.count)")
            XCTAssertEqual(snapshot.items.count, 300)
            XCTAssertLessThan(elapsed, .seconds(1), "available Deck content must not wait on repeated workspace body scans")
        }
    }
    func testThreadAndMentionReadsAreNotStarvedByChannelDeck() async throws {
        let h = try await retainedHistory(canonicalSources: true)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let db = try SQLiteConnection(path: h.store.path, readOnly: false)
        try db.prepare("INSERT INTO members(workspace_id,npub,actor_id,kind,display_name) VALUES(?,?,?,'agent','Ready agent')")
            .run([.text(h.workspace.id), .text(TestKeys.npub), .text("agent-actor")])
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deck = Task {
            try? await h.store.reader.deckBlockingProbe(workspace: h.workspace.id, channels: ["history-0"],
                started: { signal.continuation.yield(()) })
        }
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        signal.continuation.finish()
        let start = ContinuousClock.now
        async let page = h.store.reader.threadMessagePage(workspaceId: h.workspace.id, threadId: "discussion-0", size: 20)
        async let members = h.store.reader.directoryMembers(workspaceId: h.workspace.id)
        let result = try await (page, members)
        let elapsed = start.duration(to: .now)
        print("THREAD_AND_MENTIONS_BEHIND_CHANNEL_DECK elapsed=\(elapsed) messages=\(result.0.messages.count)")
        XCTAssertLessThan(elapsed, .seconds(1), "cached thread and agent picker must remain usable during a scoped Deck read")
        XCTAssertEqual(result.0.messages.count, 20)
        XCTAssertEqual(result.0.order.count, 40)
        XCTAssertEqual(result.1.first?.npub, TestKeys.npub)
        XCTAssertEqual(result.1.first?.kind, "agent")
        XCTAssertEqual(result.1.first?.label, "Ready agent")
        let count = await deck.value
        XCTAssertEqual(count, 200, "scoped Deck also completes without the probe interrupting it")
    }

    func testThreadPageIsNotStarvedByAnInflightDeckRead() async throws {
        let h = try await retainedHistory()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deck = Task {
            try await h.store.reader.deckBlockingProbe(workspace: h.workspace.id, started: { signal.continuation.yield(()) })
        }
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        signal.continuation.finish()
        let start = ContinuousClock.now
        let page = try await h.store.reader.threadMessagePage(workspaceId: h.workspace.id, threadId: "discussion-0", size: 20)
        let elapsed = start.duration(to: .now)
        print("THREAD_BEHIND_DECK elapsed=\(elapsed) messages=\(page.messages.count) history=\(page.order.count)")
        XCTAssertLessThan(elapsed, .seconds(1), "cached thread must not queue behind a workspace-wide Deck body scan")
        XCTAssertEqual(page.messages.count, 20)
        XCTAssertEqual(page.order.count, 40, "the complete local history remains available")
        let count = try await deck.value
        XCTAssertEqual(count, 300)
    }

}
