import Foundation
import XCTest
@testable import AmbulandoCore

/// Two workspaces on the same Tower, signer and application namespace that differ only by workspace UUID
/// (an original workspace and a migrated copy). Nothing may be shared, even when content ids collide.
final class WorkspaceSiblingIsolationTests: XCTestCase {
    private func workspace(_ id: String, label: String) throws -> WorkspaceRecord {
        try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(id, label: label)))
    }

    private func connection() throws -> ConnectionRecord {
        ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: nil)
    }

    private func seed(_ store: LocalStore, connection: ConnectionRecord, workspace: WorkspaceRecord, label: String) async throws {
        _ = try await store.writer.saveConnection(connection)
        try await store.writer.upsertScopes(workspaceId: workspace.id,
            [ScopeRecord(raw: Fixtures.json(Fixtures.scope(Fixtures.scopeA, workspace: workspace.id, name: label)))], complete: true)
        try await store.writer.upsertChannels(workspaceId: workspace.id, scopeId: Fixtures.scopeA,
            [ChannelRecord(raw: Fixtures.json(Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, workspace: workspace.id, name: label)))], complete: true)
    }

    func testSiblingBoundariesNeverShareIdentityPathOrCacheRoot() async throws {
        let home = try workspace(Fixtures.workspaceId, label: "Pete"), winns = try workspace(Fixtures.workspaceId2, label: "Winns")
        let conn = try connection()
        let a = try WorkspaceBoundary(connection: conn, workspace: home), b = try WorkspaceBoundary(connection: conn, workspace: winns)
        XCTAssertEqual(a.origin, b.origin); XCTAssertEqual(a.signerNpub, b.signerNpub); XCTAssertEqual(a.appNpub, b.appNpub)
        XCTAssertEqual(a.connectionNamespace, b.connectionNamespace)
        XCTAssertNotEqual(a.id, b.id)
        let root = temporaryDirectory()
        XCTAssertNotEqual(FileCache(root: root.appendingPathComponent(a.id)).root, FileCache(root: root.appendingPathComponent(b.id)).root)
    }

    func testSameContentIDsDraftsQueuesAndCursorsStayPerWorkspaceAndDeletionIsLocal() async throws {
        let root = temporaryDirectory(), conn = try connection()
        let home = try workspace(Fixtures.workspaceId, label: "Pete"), winns = try workspace(Fixtures.workspaceId2, label: "Winns")
        let catalog = try LocalStore(directory: root.appendingPathComponent("Catalog"))
        let pool = WorkspaceStorePool(catalog: catalog, directory: root.appendingPathComponent("Partitions"))
        let a = try await pool.store(connection: conn, workspace: home), b = try await pool.store(connection: conn, workspace: winns)
        XCTAssertNotEqual(a.path, b.path)
        for (store, ws, label) in [(a, home, "home"), (b, winns, "winns")] {
            try await seed(store, connection: conn, workspace: ws, label: label)
            let target = ChatTarget(connectionId: conn.id, workspaceId: ws.id, channelId: Fixtures.channel1)
            try await store.writer.saveDraft(target, Draft(text: "draft-\(label)", mentions: []))
            try await store.writer.saveEventCursor(connectionId: conn.id, workspaceId: ws.id, "cursor-\(label)")
            _ = try await store.writer.enqueueWrite(id: "same-write", connection: conn, workspace: ws,
                intent: WriteIntent(kind: .taskState, targetId: "same-task", payload: ["state": label]))
        }
        for (store, ws, label) in [(a, home, "home"), (b, winns, "winns")] {
            let channels = try await store.reader.channels(workspaceId: ws.id)
            let draft = try await store.reader.draft(ChatTarget(connectionId: conn.id, workspaceId: ws.id, channelId: Fixtures.channel1))
            let cursor = try await store.reader.eventCursor(connectionId: conn.id, workspaceId: ws.id)
            let write = try await store.reader.writeItem(id: "same-write")
            XCTAssertEqual(channels.map(\.name), [label]); XCTAssertEqual(draft?.text, "draft-\(label)")
            XCTAssertEqual(cursor, "cursor-\(label)"); XCTAssertEqual(write?.string("state"), label); XCTAssertEqual(write?.workspaceId, ws.id)
            // The sibling's workspace id reads nothing from this partition.
            let other = ws.id == home.id ? winns : home
            let none = try await store.reader.channels(workspaceId: other.id)
            let noCursor = try await store.reader.eventCursor(connectionId: conn.id, workspaceId: other.id)
            XCTAssertTrue(none.isEmpty); XCTAssertNil(noCursor)
        }
        // Leaving/losing one workspace removes only its partition's content, queue and files.
        try await b.writer.replaceWorkspaces(connectionId: conn.id, [])
        try await b.writer.upsertScopes(workspaceId: winns.id, [], complete: true)
        try await b.writer.upsertChannels(workspaceId: winns.id, scopeId: Fixtures.scopeA, [], complete: true)
        let survivingChannels = try await a.reader.channels(workspaceId: home.id)
        let survivingScopes = try await a.reader.scopes(workspaceId: home.id)
        let survivingWrite = try await a.reader.writeItem(id: "same-write")
        let survivingCursor = try await a.reader.eventCursor(connectionId: conn.id, workspaceId: home.id)
        XCTAssertEqual(survivingChannels.map(\.name), ["home"]); XCTAssertEqual(survivingScopes.map(\.name), ["home"])
        XCTAssertEqual(survivingWrite?.string("state"), "home"); XCTAssertEqual(survivingCursor, "cursor-home")
    }

    func testLegacyCatalogWithBothWorkspacesImportsOnlyEachOwnWorkspace() async throws {
        let root = temporaryDirectory(), conn = try connection()
        let home = try workspace(Fixtures.workspaceId, label: "Pete"), winns = try workspace(Fixtures.workspaceId2, label: "Winns")
        let catalog = try LocalStore(directory: root.appendingPathComponent("Catalog"))
        try await seed(catalog, connection: conn, workspace: home, label: "home")
        try await catalog.writer.replaceWorkspaces(connectionId: conn.id, [home, winns])
        try await seed(catalog, connection: conn, workspace: winns, label: "winns")
        try await catalog.writer.saveDraft(ChatTarget(connectionId: conn.id, workspaceId: home.id, channelId: Fixtures.channel1), Draft(text: "home draft", mentions: []))
        try await catalog.writer.saveEventCursor(connectionId: conn.id, workspaceId: home.id, "home-cursor")
        let pool = WorkspaceStorePool(catalog: catalog, directory: root.appendingPathComponent("Partitions"))
        let a = try await pool.store(connection: conn, workspace: home), b = try await pool.store(connection: conn, workspace: winns)
        let homeNames = try await a.reader.channels(workspaceId: home.id).map(\.name)
        let winnsNames = try await b.reader.channels(workspaceId: winns.id).map(\.name)
        let homeLeak = try await a.reader.channels(workspaceId: winns.id)
        let winnsLeak = try await b.reader.channels(workspaceId: home.id)
        XCTAssertEqual(homeNames, ["home"]); XCTAssertEqual(winnsNames, ["winns"])
        XCTAssertTrue(homeLeak.isEmpty); XCTAssertTrue(winnsLeak.isEmpty)
        let winnsDraft = try await b.reader.draft(ChatTarget(connectionId: conn.id, workspaceId: home.id, channelId: Fixtures.channel1))
        let winnsCursor = try await b.reader.eventCursor(connectionId: conn.id, workspaceId: home.id)
        XCTAssertNil(winnsDraft); XCTAssertNil(winnsCursor)
        let homeDraft = try await a.reader.draft(ChatTarget(connectionId: conn.id, workspaceId: home.id, channelId: Fixtures.channel1))
        XCTAssertEqual(homeDraft?.text, "home draft")
    }

    /// A write queued while A is active must reach only A's workspace even when B's sender runs afterwards.
    func testQueuedWriteInHomeFlushesOnlyToHomeEvenAfterWinnsSenderRuns() async throws {
        let root = temporaryDirectory(), conn = try connection()
        let home = try workspace(Fixtures.workspaceId, label: "Pete"), winns = try workspace(Fixtures.workspaceId2, label: "Winns")
        let pool = WorkspaceStorePool(catalog: try LocalStore(directory: root.appendingPathComponent("Catalog")), directory: root.appendingPathComponent("Partitions"))
        let a = try await pool.store(connection: conn, workspace: home), b = try await pool.store(connection: conn, workspace: winns)
        let identity = try await makeIdentity()
        func sender(_ store: LocalStore, _ log: StubTransport) -> WriteSender {
            WriteSender(store: store, engine: SyncEngine(), identity: identity, transport: log, staging: root.appendingPathComponent("Staging"))
        }
        let homeLog = StubTransport { _ in (503, ["code": "unavailable"]) }, winnsLog = StubTransport { _ in (503, ["code": "unavailable"]) }
        let homeSender = sender(a, homeLog), winnsSender = sender(b, winnsLog)
        let queued = try await a.writer.enqueueWrite(id: "queued-in-home", connection: conn, workspace: home,
            intent: WriteIntent(kind: .taskState, targetId: Fixtures.channel1, payload: ["state": "done"]))
        // The user switches to Winns: its sender drains. Nothing may be sent, and nothing of Home's moves.
        try await winnsSender.drain(conn)
        XCTAssertTrue(winnsLog.recorded.isEmpty)
        let stillQueued = try await a.reader.writeItem(id: queued.id)
        XCTAssertNotNil(stillQueued)
        try await homeSender.drain(conn)
        let paths = homeLog.recorded.compactMap { $0.url?.path }
        XCTAssertFalse(paths.isEmpty)
        XCTAssertTrue(paths.allSatisfy { $0.contains(home.id) && !$0.contains(winns.id) })
        XCTAssertTrue(winnsLog.recorded.isEmpty)
    }
}
