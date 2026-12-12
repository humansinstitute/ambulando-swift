import Foundation
import XCTest
@testable import AmbulandoCore

/// The typed Inbox channel and its scope are the Inbox's own: never ordinary navigation and never Deck activity. A user's own scope that
/// merely shares the name stays visible.
final class TypedInboxNavigationTests: XCTestCase {
    private let ws = TypedWorld.ws

    private func scope(_ id: String, _ name: String, kind: String = "custom") -> ScopeRecord {
        try! ScopeRecord(raw: JSONSerialization.data(withJSONObject: ["id": id, "workspace_id": ws, "name": name, "kind": kind]))
    }
    private func channel(_ id: String, scope: String, name: String, metadata: [String: Any]? = nil) -> ChannelRecord {
        var o: [String: Any] = ["id": id, "workspace_id": ws, "scope_id": scope, "name": name, "kind": "channel"]
        if let metadata { o["metadata"] = metadata }
        return try! ChannelRecord(raw: JSONSerialization.data(withJSONObject: o))
    }
    private let inboxMeta: [String: Any] = ["system_key": "ambulando.inbox", "personal_inbox": ["schema_version": 1, "owner_npub": TestKeys.npub]]
    private let ids = (inboxScope: "b0000000-0000-4000-8000-000000000001", ownScope: "b0000000-0000-4000-8000-000000000002", home: "b0000000-0000-4000-8000-000000000003",
                       inboxChannel: "c0000000-0000-4000-8000-000000000001", general: "c0000000-0000-4000-8000-000000000002", mine: "c0000000-0000-4000-8000-000000000003")

    func testASecondDeviceReadsTheExistingInboxWithoutProvisioning() async throws {
        let first = try await TypedHarness()
        try await first.queueCapture("cold-inbox", "Capture from another device")
        _ = try await first.drain()
        let second = try await TypedHarness(sharing: first)
        let writes = first.port.writes
        let bindingBeforeSync = try await second.store.reader.personalInboxBinding(second.keys)
        XCTAssertNil(bindingBeforeSync)

        try await second.sync()

        let cards = try await second.activeCards()
        XCTAssertEqual(cards.map(\.sourceBody), ["Capture from another device"])
        XCTAssertEqual(first.port.writes, writes)
    }

    func testTheTypedInboxChannelAndItsScopeAreNotOrdinaryNavigation() {
        let scopes = [scope(ids.inboxScope, "Inbox"), scope(ids.home, "Home")]
        let channels = [channel(ids.inboxChannel, scope: ids.inboxScope, name: "Inbox", metadata: inboxMeta), channel(ids.general, scope: ids.home, name: "general")]
        let groups = SidebarNavigation.groups(scopes: scopes, channels: channels, personalOrder: [])
        XCTAssertEqual(groups.map(\.scope.id), [ids.home]); XCTAssertEqual(groups[0].channels.map(\.id), [ids.general])
    }

    func testAScopeThatOnlyHoldsInboxChannelsIsHiddenEvenWhenItsNameIsSuffixed() {
        let scopes = [scope(ids.inboxScope, "Inbox (dma8qz)"), scope(ids.home, "Home")]
        let channels = [channel(ids.inboxChannel, scope: ids.inboxScope, name: "Inbox", metadata: inboxMeta)]
        XCTAssertEqual(SidebarNavigation.hiddenTypedInboxScopeIds(scopes: scopes, channels: channels), [ids.inboxScope])
    }

    func testAScopeNamedInboxWithOrdinaryChannelsStaysVisible() {
        let scopes = [scope(ids.ownScope, "Inbox")]
        let channels = [channel(ids.mine, scope: ids.ownScope, name: "my notes"), channel(ids.inboxChannel, scope: ids.ownScope, name: "Inbox", metadata: inboxMeta)]
        let groups = SidebarNavigation.groups(scopes: scopes, channels: channels, personalOrder: [])
        XCTAssertEqual(groups.map(\.scope.id), [ids.ownScope], "the user's own scope is never hidden")
        XCTAssertEqual(groups[0].channels.map(\.id), [ids.mine], "but the private Inbox channel inside it is")
    }

    func testAChannelNamedInboxWithoutTheMarkerIsAnOrdinaryChannel() {
        let scopes = [scope(ids.home, "Home")]
        let plain = channel(ids.mine, scope: ids.home, name: "Inbox")
        XCTAssertEqual(SidebarNavigation.groups(scopes: scopes, channels: [plain], personalOrder: [])[0].channels.map(\.id), [ids.mine])
        XCTAssertTrue(SidebarNavigation.typedInboxChannelIds([plain]).isEmpty)
    }

    func testTheInboxChannelNeverReachesDeckActivityEvenWhenItsMessagesAreNewest() async throws {
        let h = try await ChatHarness.make()
        let w = h.workspace.id
        let home = try ScopeRecord(raw: JSONSerialization.data(withJSONObject: ["id": ids.home, "workspace_id": w, "name": "Home", "kind": "custom"]))
        let generalRecord = try ChannelRecord(raw: JSONSerialization.data(withJSONObject: ["id": ids.general, "workspace_id": w, "scope_id": ids.home, "name": "general", "kind": "channel"]))
        let inboxRecord = try ChannelRecord(raw: JSONSerialization.data(withJSONObject: ["id": ids.inboxChannel, "workspace_id": w, "scope_id": ids.home, "name": "Inbox", "kind": "channel", "metadata": inboxMeta]))
        _ = try await h.store.writer.upsertScopes(workspaceId: w, [home], complete: true)
        _ = try await h.store.writer.upsertChannels(workspaceId: w, scopeId: ids.home, [generalRecord, inboxRecord], complete: true)
        func message(_ id: String, channel: String, thread: String, at: String, body: String) -> MessageRecord {
            MessageRecord(workspaceId: w, id: id, channelId: channel, threadId: thread, threadSourceId: id, body: body, senderNpub: TestKeys.npub, createdAt: at)
        }
        // Keep both records inside the rolling Deck window so the exclusion is actually exercised.
        let now = Date()
        let teamTime = ISO8601DateFormatter().string(from: now.addingTimeInterval(-3600))
        let captureTime = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        func thread(_ id: String, channel: String) -> ThreadRecord { ThreadRecord(workspaceId: w, id: id, channelId: channel, sourceMessageId: id, title: nil, updatedAt: channel == ids.general ? teamTime : captureTime) }
        _ = try await h.store.writer.upsertThreads(workspaceId: w, [thread("11111111-0000-4000-8000-000000000001", channel: ids.general), thread("11111111-0000-4000-8000-000000000002", channel: ids.inboxChannel)])
        _ = try await h.store.writer.upsertMessages([
            message("11111111-0000-4000-8000-000000000001", channel: ids.general, thread: "11111111-0000-4000-8000-000000000001", at: teamTime, body: "team update"),
            message("11111111-0000-4000-8000-000000000002", channel: ids.inboxChannel, thread: "11111111-0000-4000-8000-000000000002", at: captureTime, body: "private capture"),
        ])
        let unfiltered = try await h.store.reader.deckThreads(workspaceId: w, channelIds: nil)
        XCTAssertTrue(unfiltered.contains { $0.channelId == ids.inboxChannel }, "the capture thread exists locally")
        let snapshot = try await DeckInboxLoader.load(store: h.store, workspaceId: w, context: .home, viewer: TestKeys.npub, origin: nil)
        XCTAssertFalse(snapshot.items.isEmpty, "ordinary activity is still shown")
        XCTAssertTrue(snapshot.items.contains { $0.channelId == ids.general }, "the team channel's conversation is Deck activity")
        XCTAssertTrue(snapshot.items.allSatisfy { $0.channelId != ids.inboxChannel && !$0.subtitle.contains("private capture") }, "no Deck item shows the private capture")
        // The scoped channel list never offers the Inbox channel as a Deck filter.
        let scoped = DeckInboxLoader.scopedChannelIds(WorkContext(scopeId: ids.home, channelId: nil), channels: [generalRecord, inboxRecord])
        XCTAssertEqual(Set(scoped ?? []), [ids.general, ids.inboxChannel], "the raw helper is unchanged; the loader filters the Inbox out itself")
    }
}
