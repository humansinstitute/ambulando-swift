import XCTest
@testable import AmbulandoCore

final class SelfChannelTests: XCTestCase {
    private func channel(_ id: String = Fixtures.channel2, workspace: String = Fixtures.workspaceId, participants: [String] = [TestKeys.npub], kind: String = "dm", extra: [String: Any] = [:]) throws -> ChannelRecord {
        var row = Fixtures.channel(id, scope: Fixtures.scopeA, workspace: workspace, name: "Notes to Self")
        row["kind"] = kind; row["participant_npubs"] = participants
        row.merge(extra) { _, new in new }
        return try ChannelRecord(raw: Fixtures.json(row))
    }

    func testBoardOwnershipWorkspaceAndAvailability() throws {
        let own = try channel()
        XCTAssertEqual(SelfDeckNavigation.personalBoard([own], workspace: Fixtures.workspaceId, viewer: TestKeys.npub)?.id, own.id)
        let other = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
        for bad in [try channel(participants: [other]), try channel(participants: [TestKeys.npub, other]),
                    try channel(participants: [TestKeys.npub, TestKeys.npub]), try channel(participants: [TestKeys.npub, ""]),
                    try channel(kind: "channel"), try channel(workspace: Fixtures.workspaceId2),
                    try channel(extra: ["archived_at": "2026-11-01"]), try channel(extra: ["record_state": "deleted"])] {
            XCTAssertNil(SelfDeckNavigation.personalBoard([bad], workspace: Fixtures.workspaceId, viewer: TestKeys.npub))
        }
        XCTAssertNil(SelfDeckNavigation.personalBoard([own], workspace: Fixtures.workspaceId, viewer: other))
        XCTAssertNil(SelfDeckNavigation.personalBoard([], workspace: Fixtures.workspaceId, viewer: TestKeys.npub))
        XCTAssertNil(SelfDeckNavigation.personalBoard([own, try channel(Fixtures.channel1)], workspace: Fixtures.workspaceId, viewer: TestKeys.npub))
    }

    func testColdSourceResolvesOriginalThreadAndRefusesMismatchOrDeniedAccess() async throws {
        let h = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let row = h.tower.seed(channel: Fixtures.channel1, body: "Source")
        let id = row["id"] as! String
        let initial = try await h.store.reader.message(workspaceId: h.workspace.id, id: id)
        XCTAssertNil(initial)
        do { _ = try await h.sync.linkedChatMessage(h.connection, h.workspace, messageId: id, channelId: Fixtures.channel2); XCTFail("Mismatched channel") } catch {}
        let source = try await h.sync.linkedChatMessage(h.connection, h.workspace, messageId: id, channelId: Fixtures.channel1)
        XCTAssertEqual(source.threadId, row["thread_id"] as? String)
        let cached = try await h.store.reader.message(workspaceId: h.workspace.id, id: id)
        XCTAssertEqual(cached?.id, id)
        let denied = WorkspaceSync(store: h.store, engine: h.engine, identity: h.identity,
                                  transport: StubTransport { _ in (403, Fixtures.json(["code": "forbidden"])) })
        do { _ = try await denied.linkedChatMessage(h.connection, h.workspace, messageId: id, channelId: nil); XCTFail("Denied source") } catch {}
        h.tower.delete(id: id)
        do { _ = try await h.sync.linkedChatMessage(h.connection, h.workspace, messageId: id, channelId: nil); XCTFail("Missing source") } catch {}
    }
}
