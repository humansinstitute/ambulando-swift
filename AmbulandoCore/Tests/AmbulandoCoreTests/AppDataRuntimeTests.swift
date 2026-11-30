import Foundation
import XCTest
@testable import AmbulandoCore

/// Two Tower connections with the same signer: the original typed workspace (Home) and a workspace served through App Data
/// (Winns) on another origin. Each has its own store partition, queue and routes; nothing may cross.
struct AppDataWorld {
    typealias H = AppDataHarness
    let root: URL
    let identity: IdentityService
    let homeStore: LocalStore, winnsStore: LocalStore
    let homeConnection: ConnectionRecord, winnsConnection: ConnectionRecord
    let homeWorkspace: WorkspaceRecord, winnsWorkspace: WorkspaceRecord
    let home: SampleSurfaceTower
    let winns: FakeAppDataTower
    let transport: StubTransport
    let capabilities: AppDataCapabilities
    let memory: InMemoryAppDataMemory

    var homeSender: WriteSender { sender(homeStore) }
    var winnsSender: WriteSender { sender(winnsStore) }
    func sender(_ store: LocalStore) -> WriteSender {
        WriteSender(store: store, engine: SyncEngine(), identity: identity, transport: transport, staging: root.appendingPathComponent("Staging"), appData: capabilities)
    }

    func api(_ connection: ConnectionRecord) throws -> TowerAPI {
        TowerAPI(client: TowerClient(origin: try TowerOrigin(connection.origin), transport: transport, signer: identity), appData: capabilities)
    }

    static func make(optInWinns: Bool = true, served: Set<String>? = nil) async throws -> AppDataWorld {
        let root = temporaryDirectory()
        let identity = try await makeIdentity()
        let pool = WorkspaceStorePool(catalog: try LocalStore(directory: root.appendingPathComponent("Catalog")), directory: root.appendingPathComponent("Partitions"))
        let homeConnection = ConnectionRecord(origin: try TowerOrigin(H.homeOrigin), signerNpub: TestKeys.npub, towerNpub: nil)
        let winnsConnection = ConnectionRecord(origin: try TowerOrigin(H.winnsOrigin), signerNpub: TestKeys.npub, towerNpub: nil)
        let homeWorkspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId, label: "Pete")))
        let winnsWorkspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId2, label: "Winns")))
        let homeStore = try await pool.store(connection: homeConnection, workspace: homeWorkspace)
        let winnsStore = try await pool.store(connection: winnsConnection, workspace: winnsWorkspace)
        let home = SampleSurfaceTower(workspaceId: Fixtures.workspaceId)
        let winns = H.winns(served: served)
        let transport = StubTransport { request in
            if request.url?.host == "winns.example" { return try winns.handle(request) ?? (404, ["code": "unavailable"]) }
            return try home.handle(request) ?? (404, ["code": "not_found"])
        }
        let optIn = AppDataOptIn(defaults: nil, arguments: [])
        if optInWinns { optIn.enable(try TowerOrigin(H.winnsOrigin)) }
        let memory = InMemoryAppDataMemory()
        return AppDataWorld(root: root, identity: identity, homeStore: homeStore, winnsStore: winnsStore, homeConnection: homeConnection, winnsConnection: winnsConnection,
                            homeWorkspace: homeWorkspace, winnsWorkspace: winnsWorkspace, home: home, winns: winns, transport: transport,
                            capabilities: AppDataCapabilities(optIn: optIn, memory: memory), memory: memory)
    }

    func queuePin(_ store: LocalStore, _ connection: ConnectionRecord, _ workspace: WorkspaceRecord, type: String = "task", resource: String = H.task,
                  pinned: Bool = true, id: String = UUID().uuidString.lowercased()) async throws -> WriteItem {
        try await store.writer.enqueueWrite(id: id, connection: connection, workspace: workspace, intent: WriteIntent(kind: .pinSet, targetId: resource, payload: [
            "resource_type": type, "pinned": pinned, "expected_row_version": 0, "mutation_id": UUID().uuidString.lowercased()]))
    }

    func hostsSeen() -> Set<String> { Set(transport.recorded.compactMap { $0.url?.host }) }
    func homePaths() -> [String] { transport.recorded.filter { $0.url?.host == "tower.example" }.compactMap { $0.url?.path } }
}

final class AppDataCapabilityTests: XCTestCase {
    typealias H = AppDataHarness

    func testAnOriginThatWasNeverOptedInIsTypedAndNeverProbed() async throws {
        let w = try await AppDataWorld.make(optInWinns: false)
        for family in AppDataFamily.allCases {
            let access = await (try w.api(w.winnsConnection)).appDataAccess(family, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
            XCTAssertEqual(access.route, .typed, family.rawValue)
        }
        let home = await (try w.api(w.homeConnection)).appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId, appNpub: TestKeys.npub)
        XCTAssertEqual(home.route, .typed)
        XCTAssertTrue(w.transport.recorded.isEmpty, "no request of any kind: Home can never receive a generic call")
    }

    func testOptedInWorkspaceIsGenericPerFamilyOnlyWhereItAnswersTheTable() async throws {
        let w = try await AppDataWorld.make(served: ["personal_pins", "scope_orders"])
        let api = try w.api(w.winnsConnection)
        let pins = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        let order = await api.appDataAccess(.scopeOrder, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        let views = await api.appDataAccess(.resourceViewState, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(pins.route, .generic); XCTAssertEqual(order.route, .generic)
        XCTAssertEqual(views.route, .typed, "this workspace does not advertise the family generically, so it stays typed")
        // Asking again inside the freshness window costs no further probes.
        let before = w.winns.requestCount()
        _ = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(w.winns.requestCount(), before)
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testAnotherWorkspaceOnTheSameOriginDecidesForItself() async throws {
        let w = try await AppDataWorld.make()
        let api = try w.api(w.winnsConnection)
        let served = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        let sibling = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId, appNpub: TestKeys.npub)
        XCTAssertEqual(served.route, .generic)
        XCTAssertEqual(sibling.route, .typed, "same Tower, signer and app, different workspace id: no shared decision")
        XCTAssertNotEqual(served.boundary?.id, sibling.boundary?.id)
    }

    func testATransientFailureNeverFlipsARouteAndAWithdrawnFamilyIsSuspendedNotTyped() async throws {
        let now = LockedClock()
        let w = try await AppDataWorld.make()
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, freshFor: 600, retryAfterUnknown: 30, now: { now.value })
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(H.winnsOrigin), transport: w.transport, signer: w.identity), appData: caps)
        func route() async -> AppDataRoute { await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route }
        w.winns.inject(.status(503, "app_data_unavailable"), matching: "/query")
        let first = await route()
        XCTAssertEqual(first, .typed, "nothing proven yet: typed")
        now.advance(31)
        let second = await route()
        XCTAssertEqual(second, .generic, "a failed probe is retried soon")
        now.advance(601)
        w.winns.inject(.status(503, "app_data_unavailable"), matching: "/query")
        let third = await route()
        XCTAssertEqual(third, .generic, "a transient failure keeps what was proven")
        now.advance(601)
        w.winns.served = []
        let fourth = await route()
        XCTAssertEqual(fourth, .suspended, "a family that was generic and disappeared never falls back to the typed table")
        // A restarted app remembers it, even before the first probe succeeds.
        let reborn = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, now: { now.value })
        let api2 = TowerAPI(client: TowerClient(origin: try TowerOrigin(H.winnsOrigin), transport: w.transport, signer: w.identity), appData: reborn)
        let restored = await api2.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route
        XCTAssertEqual(restored, .suspended)
        w.winns.served = Set(AppDataFamily.allCases.map(\.table)); now.advance(601)
        let recovered = await api2.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route
        XCTAssertEqual(recovered, .generic)
    }

    func testDisablingAnOriginReturnsEverythingToTyped() async throws {
        let w = try await AppDataWorld.make()
        let api = try w.api(w.winnsConnection)
        let on = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route
        XCTAssertEqual(on, .generic)
        w.capabilities.optIn.disable(try TowerOrigin(H.winnsOrigin))
        let off = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route
        XCTAssertEqual(off, .typed)
    }

    func testBoundaryIdsSeparateOriginSignerAppAndWorkspace() throws {
        let origin = try TowerOrigin(H.winnsOrigin), other = try TowerOrigin(H.homeOrigin)
        let base = AppDataBoundary(origin: origin, signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId2)
        let ids = [base, AppDataBoundary(origin: other, signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId2),
                   AppDataBoundary(origin: origin, signerNpub: "npub1x", appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId2),
                   AppDataBoundary(origin: origin, signerNpub: TestKeys.npub, appNpub: "npub1y", workspaceId: Fixtures.workspaceId2),
                   AppDataBoundary(origin: origin, signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId)].map(\.id)
        XCTAssertEqual(Set(ids).count, 5)
    }
}

final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var value: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Queued writes, reads and the isolation of the two connections, end to end through the real `WriteSender`, `TowerAPI` and store.
final class AppDataWriteTests: XCTestCase {
    typealias H = AppDataHarness

    func state(_ store: LocalStore, _ id: String) async throws -> WriteState? { try await store.reader.writeItem(id: id)?.state }

    func testWinnsPinGoesToAppDataAndHomePinNeverLeavesTheTypedRoutes() async throws {
        let w = try await AppDataWorld.make()
        let winnsItem = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        let homeItem = try await w.queuePin(w.homeStore, w.homeConnection, w.homeWorkspace, resource: Fixtures.channel1, id: "home-pin")
        try await w.winnsSender.drain(w.winnsConnection)
        let afterWinns = try await w.homeStore.reader.writeItem(id: homeItem.id)
        XCTAssertNotNil(afterWinns, "draining Winns never touches Home's queue")
        XCTAssertTrue(w.homePaths().isEmpty, "Winns' sender sent nothing to Home")
        let winnsState = try await state(w.winnsStore, winnsItem.id)
        XCTAssertNil(winnsState, "acknowledged and retired")
        XCTAssertEqual(w.winns.rowsOf("personal_pins").count, 1)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["resource_id"] as? String, H.task)
        let stored = try await w.winnsStore.reader.pin(connectionId: w.winnsConnection.id, workspaceId: Fixtures.workspaceId2, type: .task, resourceId: H.task)
        XCTAssertEqual(stored?.pinned, true, "the acknowledged generic row is stored as the typed pin the UI reads")
        XCTAssertEqual(stored?.rowVersion, 1)
        let winnsRequests = w.winns.recorded.map(\.path)
        XCTAssertTrue(winnsRequests.allSatisfy { $0.hasPrefix("/api/v5/workspaces/\(Fixtures.workspaceId2)/apps/\(TestKeys.npub)/") })

        let beforeHome = w.winns.requestCount()
        try await w.homeSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), beforeHome, "Home's sender never reaches the Winns Tower")
        XCTAssertFalse(w.homePaths().isEmpty)
        XCTAssertTrue(w.homePaths().allSatisfy { $0.hasPrefix("/api/v4/") }, "Home stays 100% typed: \(w.homePaths())")
        XCTAssertFalse(w.homePaths().contains { $0.contains("/api/v5/") })
        XCTAssertEqual(w.hostsSeen(), ["tower.example", "winns.example"])
    }

    func testAWriteQueuedInOneWorkspaceFlushesOnlyThroughItsOwnConnectionAfterTheUserSwitches() async throws {
        let w = try await AppDataWorld.make()
        let queued = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        // The user switches to Home and its sender runs first: nothing of Winns is sent or lost.
        try await w.homeSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), 0)
        let still = try await state(w.winnsStore, queued.id)
        XCTAssertEqual(still, .queued)
        // Even handed the Home connection, the Winns sender refuses an item stamped with another origin.
        try await w.winnsSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), 0)
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").count, 1)
    }

    func testALostResponseReplaysTheReceiptAndAppliesOnce() async throws {
        let w = try await AppDataWorld.make()
        let item = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let first = try await state(w.winnsStore, item.id)
        XCTAssertEqual(first, .retrying, "the response was lost after the commit")
        try await w.winnsStore.writer.retryWrite(id: item.id, force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["row_version"] as? String, "1", "applied once")
        XCTAssertEqual(w.winns.rowsOf("personal_pins").count, 1)
    }

    func testAStaleDeviceCannotResurrectAPinUnpinnedElsewhereButAMatchingStateIsDone() async throws {
        let w = try await AppDataWorld.make()
        let key = AppDataCodec.NewRowKey.personalPin(type: "task", resourceId: H.task)
        w.winns.external("personal_pins", id: key, data: H.pinData(H.task, pinned: true))
        w.winns.external("personal_pins", id: key, data: ["pinned": false])
        let stale = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, id: "stale")
        // The first attempt plans against the current row (unpinned, v2): pinning is a fresh, legitimate action here.
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, stale.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["pinned"] as? Bool, true)
        // A concurrent unpin lands between this device's read and its write: CAS conflict, newer state kept, no silent rebase.
        let unpin = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, pinned: false, id: "racer")
        w.winns.inject(.status(409, "raced"), matching: "never")
        let before = w.winns.rowsOf("personal_pins").first?["row_version"] as? String
        w.winns.external("personal_pins", id: key, data: ["pinned": false])   // someone else already unpinned
        try await w.winnsSender.drain(w.winnsConnection)
        let after = try await state(w.winnsStore, unpin.id)
        XCTAssertNil(after, "already in the wanted state: done without another write")
        XCTAssertNotEqual(before, w.winns.rowsOf("personal_pins").first?["row_version"] as? String)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["pinned"] as? Bool, false)
    }

    func testACASConflictAtWriteTimeKeepsTheNewerRowAndFailsTheWriteForTheUser() async throws {
        let w = try await AppDataWorld.make()
        let key = AppDataCodec.NewRowKey.personalPin(type: "task", resourceId: H.task)
        w.winns.external("personal_pins", id: key, data: H.pinData(H.task, pinned: false))
        let item = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, id: "racing")
        // Another device pins and then unpins after this device's read: the PATCH meets version 3 and must not overwrite it.
        w.winns.inject(.dropResponseAfterCommit, matching: "never")
        let tower = w.winns
        let racing = StubTransport { request in
            if request.httpMethod == "PATCH" { tower.external("personal_pins", id: key, data: ["pinned": false]); tower.external("personal_pins", id: key, data: ["order_position": 4]) }
            return try tower.handle(request) ?? (404, ["code": "unavailable"])
        }
        let sender = WriteSender(store: w.winnsStore, engine: SyncEngine(), identity: w.identity, transport: racing, staging: w.root.appendingPathComponent("Staging"), appData: w.capabilities)
        try await sender.drain(w.winnsConnection)
        let failed = try await w.winnsStore.reader.writeItem(id: item.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.lastStatus, 409)
        XCTAssertEqual(failed?.lastError, WriteSender.pinConflict)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["pinned"] as? Bool, false, "the other device's state was kept")
    }

    func testAnExistingRowUnderAnotherIdIsAdoptedNotDuplicated() async throws {
        let w = try await AppDataWorld.make()
        // A row copied from the typed workspace keeps its typed id; the natural key (type, resource) is what identifies it.
        w.winns.external("personal_pins", id: H.uuid(777), data: H.pinData(H.task, pinned: false))
        let item = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").count, 1)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["id"] as? String, H.uuid(777))
        XCTAssertEqual(w.winns.rowsOf("personal_pins").first?["pinned"] as? Bool, true)
    }

    func testAFilePinIsRefusedLocallyBecauseTheReleasedEnumHasNoFileValue() async throws {
        let w = try await AppDataWorld.make()
        let item = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, type: "file")
        let before = w.winns.requestCount()
        try await w.winnsSender.drain(w.winnsConnection)
        let failed = try await w.winnsStore.reader.writeItem(id: item.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.lastCode, "pin_type_unsupported")
        XCTAssertEqual(w.winns.requestCount() - before, 1, "only the capability probe; no write left the device")
        XCTAssertEqual(w.winns.requestCount("POST") + w.winns.requestCount("PATCH") + w.winns.requestCount("DELETE"), 1, "the probe is a POST query")
        XCTAssertTrue(w.winns.rowsOf("personal_pins").isEmpty)
    }

    func testHostingBlockIsPermanentAndRateLimitRetriesWithoutWriting() async throws {
        let w = try await AppDataWorld.make()
        let blocked = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, id: "blocked")
        w.winns.inject(.status(402, "hosting_exhausted"), matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let item = try await w.winnsStore.reader.writeItem(id: blocked.id)
        XCTAssertEqual(item?.state, .failed); XCTAssertEqual(item?.lastStatus, 402)
        XCTAssertEqual(item?.lastError, "This workspace's hosting is paused, so changes can't be saved right now.")
        let limited = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace, resource: H.uuid(41), id: "limited")
        try await w.winnsStore.writer.discardWrite(id: blocked.id)
        w.winns.inject(.status(429, "rate_limited"), matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let retrying = try await state(w.winnsStore, limited.id)
        XCTAssertEqual(retrying, .retrying)
        XCTAssertTrue(w.winns.rowsOf("personal_pins").isEmpty)
    }

    func testASuspendedFamilyHoldsItsQueueAndTouchesNeitherStore() async throws {
        let w = try await AppDataWorld.make()
        let api = try w.api(w.winnsConnection)
        let route = await api.appDataAccess(.personalPin, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).route
        XCTAssertEqual(route, .generic)
        w.winns.served = []
        await w.capabilities.forgetAll()
        let item = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        try await w.winnsSender.drain(w.winnsConnection)
        let held = try await w.winnsStore.reader.writeItem(id: item.id)
        XCTAssertEqual(held?.state, .retrying)
        XCTAssertEqual(held?.lastCode, "app_data_suspended")
        XCTAssertTrue(w.homePaths().isEmpty)
        XCTAssertEqual(w.winns.requestCount("PUT") + w.winns.requestCount("PATCH"), 0)
        do { _ = try await api.personalPins(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub); XCTFail("reads are suspended too") }
        catch TowerError.http(503, "app_data_suspended", _) {}
    }

    func testPinsAreReadThroughKeysetQueriesWithTombstonesAndOrderingAlwaysSupported() async throws {
        let w = try await AppDataWorld.make()
        w.winns.queryPageCap = 2
        for (n, type) in ["task", "document", "channel", "thread"].enumerated() {
            let resource = H.uuid(300 + n)
            var data = H.pinData(resource, type: type); data["order_position"] = n
            w.winns.external("personal_pins", id: H.uuid(200 + n), data: data)
        }
        w.winns.external("personal_pins", id: H.uuid(210), data: H.pinData(H.uuid(310)), deleted: true)
        let result = try await (try w.api(w.winnsConnection)).personalPins(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(result.pins.count, 4)
        XCTAssertTrue(result.ordering)
        XCTAssertEqual(Set(result.pins.map(\.resourceType)), [.task, .document, .channel, .thread])
        XCTAssertEqual(result.pins.first { $0.resourceType == .thread }?.orderPosition, 3)
        XCTAssertTrue(w.winns.recorded.filter { $0.path.hasSuffix("/query") }.count >= 3, "paged at two rows per page")
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testReorderCommitsEveryMovedPositionInOneAtomicBatchAndAStaleMoveKeepsTheLatestOrder() async throws {
        let w = try await AppDataWorld.make()
        let kinds = ["task", "document", "channel"]
        for (n, type) in kinds.enumerated() {
            var data = H.pinData(H.uuid(400 + n), type: type); data["order_position"] = n
            w.winns.external("personal_pins", id: H.uuid(450 + n), data: data)
        }
        let api = try w.api(w.winnsConnection)
        let pins = try await api.personalPins(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub).pins.sorted(by: PinRecord.displayOrder)
        let target = pins[2], anchor = pins[0]
        let move = WriteIntent(kind: .pinMove, targetId: target.resourceId, payload: [
            "resource_type": target.resourceType.rawValue, "resource_id": target.resourceId, "expected_row_version": target.rowVersion,
            "before": ["resource_type": anchor.resourceType.rawValue, "resource_id": anchor.resourceId, "expected_row_version": anchor.rowVersion] as [String: any Sendable],
            "mutation_id": "move-1"])
        _ = try await w.winnsStore.writer.enqueueWrite(id: "move", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: move)
        try await w.winnsSender.drain(w.winnsConnection)
        let order = w.winns.rowsOf("personal_pins").sorted { ($0["order_position"] as! Int) < ($1["order_position"] as! Int) }.map { $0["resource_id"] as! String }
        XCTAssertEqual(order, [target.resourceId, pins[0].resourceId, pins[1].resourceId])
        XCTAssertEqual(w.winns.recorded.filter { $0.path.hasSuffix("/batch") }.count, 1, "one atomic batch")
        let gone = try await state(w.winnsStore, "move")
        XCTAssertNil(gone)

        // The same move prepared on stale versions conflicts without writing and the latest order is kept.
        _ = try await w.winnsStore.writer.enqueueWrite(id: "stale-move", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: move)
        try await w.winnsSender.drain(w.winnsConnection)
        let failed = try await w.winnsStore.reader.writeItem(id: "stale-move")
        XCTAssertEqual(failed?.state, .failed); XCTAssertEqual(failed?.lastCode, "pin_order_conflict")
        let order2 = w.winns.rowsOf("personal_pins").sorted { ($0["order_position"] as! Int) < ($1["order_position"] as! Int) }.map { $0["resource_id"] as! String }
        XCTAssertEqual(order2, order)
    }

    func testReadPositionsAreMonotonicGenericWatermarksAndTheTypedReadStaysTheSourceOfActivityCounters() async throws {
        let w = try await AppDataWorld.make()
        let state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: H.task, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 20, viewedActivityVersion: 3, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: true)
        func mark(_ version: Int, id: String) async throws {
            _ = try await w.winnsStore.writer.enqueueWrite(id: id, connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
                "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": version] as [String: any Sendable]] as [any Sendable]]))
            try await w.winnsSender.drain(w.winnsConnection)
        }
        try await mark(12, id: "v1")
        XCTAssertEqual(w.winns.rowsOf("resource_view_states").first?["viewed_activity_version"] as? String, "12")
        try await mark(7, id: "v2")
        XCTAssertEqual(w.winns.rowsOf("resource_view_states").first?["viewed_activity_version"] as? String, "12", "never backwards")
        XCTAssertEqual(w.winns.rowsOf("resource_view_states").first?["row_version"] as? String, "1", "a behind watermark sends nothing")
        try await mark(20, id: "v3")
        XCTAssertEqual(w.winns.rowsOf("resource_view_states").first?["viewed_activity_version"] as? String, "20")
        let stored = try await w.winnsStore.reader.viewStates(workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(stored.first?.viewedActivityVersion, 20)
        XCTAssertEqual(stored.first?.unread, false)
        // Overlay: a typed read that still reports an older watermark never shows the resource unread again.
        let typed = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: H.task, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 20, viewedActivityVersion: 3, rowVersion: 1, updatedAt: "x")
        let merged = TowerAPI.overlay([typed], viewed: ["task:\(H.task)": 20, "thread:x": 99])
        XCTAssertEqual(merged.first?.viewedActivityVersion, 20)
        XCTAssertEqual(merged.first?.activityVersion, 20)
        XCTAssertEqual(TowerAPI.overlay([typed], viewed: ["task:\(H.task)": 1]).first?.viewedActivityVersion, 3, "the larger watermark wins")
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testScopeOrderSavesThroughACASWriteAndReportsAConflictWithoutReplaying() async throws {
        let w = try await AppDataWorld.make()
        let manager = ScopeChannelManager(store: w.winnsStore, identity: w.identity, transport: w.transport, appData: w.capabilities)
        let a = Fixtures.scopeA, b = Fixtures.scopeB
        try await manager.saveScopeOrder(w.winnsConnection, w.winnsWorkspace, scopeIds: [a, b])
        XCTAssertEqual(w.winns.rowsOf("scope_orders").first?["scope_ids"] as? [String], [a, b])
        let key = AppDataCodec.NewRowKey.scopeOrder
        XCTAssertEqual(w.winns.rowsOf("scope_orders").first?["id"] as? String, key)
        try await manager.saveScopeOrder(w.winnsConnection, w.winnsWorkspace, scopeIds: [b, a])
        XCTAssertEqual(w.winns.rowsOf("scope_orders").first?["row_version"] as? String, "2")
        let stored = try await w.winnsStore.reader.state(WorkspaceSync.scopeOrderKey(Fixtures.workspaceId2))
        XCTAssertEqual(stored, "[\"\(b)\",\"\(a)\"]".replacingOccurrences(of: "-", with: "-"))
        // Another session saves between the read and the write.
        let tower = w.winns
        let racing = StubTransport { request in
            if request.httpMethod == "PATCH" { tower.external("scope_orders", id: key, data: ["scope_ids": [a]]) }
            return try tower.handle(request) ?? (404, ["code": "unavailable"])
        }
        let racer = ScopeChannelManager(store: w.winnsStore, identity: w.identity, transport: racing, appData: w.capabilities)
        do { try await racer.saveScopeOrder(w.winnsConnection, w.winnsWorkspace, scopeIds: [b]); XCTFail("must conflict") }
        catch ManagementError.conflict(let message) { XCTAssertEqual(message, "Your scope order changed in another session. Try your move again.") }
        XCTAssertEqual(w.winns.rowsOf("scope_orders").first?["scope_ids"] as? [String], [a], "the other session's order stands")
        let kept = try await w.winnsStore.reader.state(WorkspaceSync.scopeOrderKey(Fixtures.workspaceId2))
        XCTAssertEqual(kept, "[\"\(a)\"]", "and is what the sidebar shows")
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testHomeScopeOrderStaysOnTheTypedRoute() async throws {
        let w = try await AppDataWorld.make()
        let manager = ScopeChannelManager(store: w.homeStore, identity: w.identity, transport: w.transport, appData: w.capabilities)
        _ = try? await manager.saveScopeOrder(w.homeConnection, w.homeWorkspace, scopeIds: [Fixtures.scopeA])
        XCTAssertEqual(w.winns.requestCount(), 0)
        XCTAssertTrue(w.homePaths().allSatisfy { $0.hasPrefix("/api/v4/") })
        XCTAssertFalse(w.homePaths().isEmpty)
    }

    func testDeletingOrLeavingOneWorkspaceNeverTouchesTheOthersGenericState() async throws {
        let w = try await AppDataWorld.make()
        _ = try await w.queuePin(w.winnsStore, w.winnsConnection, w.winnsWorkspace)
        try await w.winnsSender.drain(w.winnsConnection)
        _ = try await w.homeStore.writer.upsertPins(connectionId: w.homeConnection.id, workspaceId: Fixtures.workspaceId, [], complete: true)
        let winnsPin = try await w.winnsStore.reader.pin(connectionId: w.winnsConnection.id, workspaceId: Fixtures.workspaceId2, type: .task, resourceId: H.task)
        XCTAssertEqual(winnsPin?.pinned, true)
        // Losing access to Winns forgets its negotiated routes; the durable "was generic" memory stays with that boundary only.
        let boundary = AppDataBoundary(origin: try TowerOrigin(H.winnsOrigin), signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(w.memory.generic(boundary), [.personalPin])
        let homeBoundary = AppDataBoundary(origin: try TowerOrigin(H.homeOrigin), signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId)
        XCTAssertTrue(w.memory.generic(homeBoundary).isEmpty)
        await w.capabilities.forget(boundary)
        XCTAssertEqual(w.winns.rowsOf("personal_pins").count, 1, "forgetting a boundary deletes no server data")
    }
}
