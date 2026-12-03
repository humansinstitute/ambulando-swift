import XCTest
@testable import AmbulandoCore

/// Replaces the same query while a previous real Deck read is held across cancellation.
@MainActor
final class DeckNavigationLoadingTests: XCTestCase {
    actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        private var released = false
        func wait() async { entered = true; if released { return }; await withCheckedContinuation { continuation = $0 } }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    func testRapidSelectionWithCancelledReadOverlapRemainsReactiveAndScoped() async throws {
        let h = try await ChatHarness.make()
        let store = h.store, w = Fixtures.workspaceId, other = Fixtures.workspaceId2
        let stamp = Date().ISO8601Format()
        let a = WorkContext(scopeId: Fixtures.scopeA, channelId: Fixtures.channel1)
        let b = WorkContext(scopeId: Fixtures.scopeA, channelId: "channel-b")
        var version = 0
        let query = LiveQuery<DeckInboxSnapshot>(initial: DeckInboxSnapshot())
        defer { query.stop() }
        func seed(_ workspace: String, _ channel: String, _ id: String, _ title: String) async throws {
            version += 1
            let changed = try await store.writer.upsertThreads(workspaceId: workspace, [ThreadRecord(workspaceId: workspace, id: id, channelId: channel,
                sourceMessageId: nil, title: title, latest: title, rowVersion: version, updatedAt: stamp, raw: Data(title.utf8))])
            XCTAssertEqual(changed, 1, "reactivity input must be accepted by the real store")
        }
        try await seed(w, Fixtures.channel1, "a", "A")
        try await seed(w, "channel-b", "b", "B")
        try await seed(other, Fixtures.channel1, "foreign", "Foreign")
        func start(_ workspace: String, _ context: WorkContext, gate: Gate? = nil) {
            query.start(store: store, matches: { $0.workspaceId == workspace || $0.workspaceId == nil }) {
                if let gate { await gate.wait() }
                return try await DeckInboxLoader.load(store: store, workspaceId: workspace, context: context, viewer: TestKeys.npub, origin: nil)
            }
        }
        for round in 0..<30 {
            let gate = Gate()
            start(other, a, gate: gate)
            for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(1)) }
            let entered = await gate.entered
            XCTAssertTrue(entered)
            start(w, a); await Task.yield()
            start(w, b); await Task.yield()
            start(w, a)
            await gate.release()
            try await seed(w, "channel-b", "b", "B-\(round)")
            for _ in 0..<200 { if query.loaded { break }; try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(query.loaded, "final selected channel must leave loading round \(round)")
            XCTAssertEqual(query.value.items.map(\.recordId), ["a"])
            try await seed(w, Fixtures.channel1, "a", "A-\(round)")
            for _ in 0..<200 { if query.value.items.first?.title == "A-\(round)" { break }; try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(query.value.items.first?.title, "A-\(round)", "final subscription remains reactive")
            XCTAssertNil(query.error)
        }
        query.stop()
        for _ in 0..<200 { if await store.changes.observerCount == 0 { break }; try await Task.sleep(for: .milliseconds(5)) }
        let remaining = await store.changes.observerCount
        XCTAssertEqual(remaining, 0, "cancelled subscriptions must retire")
    }
}
