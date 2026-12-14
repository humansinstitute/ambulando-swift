import Foundation
import XCTest
@testable import AmbulandoCore

/// Pete's report: after switching workspace, the first Deck selection of Product > Discussion showed "No activity here
/// yet" until another channel was opened and the first one reselected. The restored context names a channel before the
/// workspace's channels have synced, so the Inbox must follow the channel list as it arrives.
@MainActor
final class DeckInboxFirstSelectionTests: XCTestCase {
    private let w = Fixtures.workspaceId

    private func eventually(_ message: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 { if condition() { return }; try? await Task.sleep(for: .milliseconds(25)) }
        XCTFail(message)
    }

    func testChannelRestoredBeforeItsChannelListSyncsStillShowsItsDiscussion() async throws {
        // Keep these activity records inside the rolling window on every run.
        let stamp = Date().ISO8601Format()
        let h = try await ChatHarness.make()
        let store = h.store, w = w
        let context = WorkContext(scopeId: Fixtures.scopeA, channelId: Fixtures.channel1)
        let query = LiveQuery<DeckInboxSnapshot>(initial: DeckInboxSnapshot())
        // The Deck card starts the moment the restored context is known: the workspace has no channels stored yet.
        query.start(store: store, matches: { $0.workspaceId == w || $0.workspaceId == nil }) {
            try await DeckInboxLoader.load(store: store, workspaceId: w, context: context, viewer: TestKeys.npub, origin: nil)
        }
        await eventually("first read") { query.loaded }
        XCTAssertTrue(query.value.items.isEmpty)

        // The workspace then syncs: its channel, then the discussion.
        _ = try await store.writer.upsertChannels(workspaceId: w, scopeId: Fixtures.scopeA, [
            ChannelRecord(workspaceId: w, id: Fixtures.channel1, scopeId: Fixtures.scopeA, name: "Discussion", updatedAt: stamp)
        ], complete: true)
        let thread = UUID().uuidString.lowercased()
        try await store.writer.upsertThreads(workspaceId: w, [
            ThreadRecord(workspaceId: w, id: thread, channelId: Fixtures.channel1, sourceMessageId: nil,
                         title: "Goals versus Process", latest: "Processes are repeatable", updatedAt: stamp)
        ])
        await eventually("the discussion appears without leaving the channel") { query.value.items.contains { $0.recordId == thread } }
    }

    /// Switching workspace restarts the card's query. Rows written for the workspace just left, before or after the
    /// switch, must never appear in the new workspace's Inbox.
    func testRapidWorkspaceSwitchNeverShowsTheOldWorkspacesDiscussion() async throws {
        // Keep these activity records inside the rolling window on every run.
        let stamp = Date().ISO8601Format()
        let h = try await ChatHarness.make()
        let store = h.store, a = Fixtures.workspaceId, b = Fixtures.workspaceId2
        let context = WorkContext(scopeId: Fixtures.scopeA, channelId: Fixtures.channel1)
        let query = LiveQuery<DeckInboxSnapshot>(initial: DeckInboxSnapshot())
        func start(_ workspace: String) {
            query.start(store: store, matches: { $0.workspaceId == workspace || $0.workspaceId == nil }) {
                try await DeckInboxLoader.load(store: store, workspaceId: workspace, context: context, viewer: TestKeys.npub, origin: nil)
            }
        }
        let old = UUID().uuidString.lowercased(), new = UUID().uuidString.lowercased()
        try await store.writer.upsertThreads(workspaceId: a, [ThreadRecord(workspaceId: a, id: old, channelId: Fixtures.channel1,
            sourceMessageId: nil, title: "Old workspace", latest: "old", updatedAt: stamp)])
        for _ in 0..<5 { start(a); start(b) }
        try await store.writer.upsertThreads(workspaceId: a, [ThreadRecord(workspaceId: a, id: old, channelId: Fixtures.channel1,
            sourceMessageId: nil, title: "Late old workspace", latest: "late", updatedAt: stamp)])
        try await store.writer.upsertThreads(workspaceId: b, [ThreadRecord(workspaceId: b, id: new, channelId: Fixtures.channel1,
            sourceMessageId: nil, title: "New workspace", latest: "new", updatedAt: stamp)])
        await eventually("new workspace discussion appears") { query.value.items.contains { $0.recordId == new } }
        XCTAssertFalse(query.value.items.contains { $0.recordId == old }, "old workspace rows must not leak")
        XCTAssertEqual(query.value.items.count, 1)
    }

    func testScopedDeckOnlyChangesForReferencedDisplays() async throws {
        let h = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let w = h.workspace.id, stamp = Date().ISO8601Format()
        let key = String(repeating: "51", count: 32)
        let assigned = Bech32.encode(hrp: "npub", data: Data(repeating: 0x51, count: 32))
        let task = TaskRecord(workspaceId: w, id: "a", scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                              title: "Active", description: nil, state: "in_progress", priority: "rock",
                              assignedToNpub: assigned, rowVersion: 1, createdAt: stamp, updatedAt: stamp)
        try await h.store.writer.upsertTasks(workspaceId: w, [task])
        let first = try await DeckInboxLoader.load(store: h.store, workspaceId: w, context: .home,
                                                    viewer: nil, origin: nil, scopedDisplays: true)
        XCTAssertEqual(first.inProgress.visible.first?.assigneeNpub, assigned)
        func refresh(_ pubkey: String, _ npub: String, _ name: String) async throws -> DeckInboxSnapshot {
            let profile = ProfileRecord(pubkey: pubkey, npub: npub, displayName: name, status: .found, checkedAt: Date())
            try await h.store.writer.recordProfileCheck(connectionId: h.connection.id, found: [profile],
                                                       checked: [pubkey: npub], at: Date())
            return try await DeckInboxLoader.refreshingDisplays(first, store: h.store, workspaceId: w, viewer: nil)
        }
        let unrelated = try await refresh(String(repeating: "52", count: 32), TestKeys.npub, "Unrelated")
        XCTAssertEqual(unrelated, first)
        let changed = try await refresh(key, assigned, "New assignee")
        XCTAssertEqual(changed.people.person(assigned).name, "New assignee")
        let full = try await DeckInboxLoader.load(store: h.store, workspaceId: w, context: .home,
                                                  viewer: nil, origin: nil, scopedDisplays: true)
        XCTAssertEqual(changed, full)
    }
}
