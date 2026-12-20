import Foundation
import XCTest
@testable import AmbulandoCore

/// The typed `resource-view-states` routes of one Tower: a stand-in for Home and for the typed side of the Winns candidate.
final class TypedViewTower: @unchecked Sendable {
    private let lock = NSLock()
    private var puts: [String] = []
    var states: [[String: Any]] = []
    var putCount: Int { lock.withLock { puts.count } }

    func handle(_ request: URLRequest) -> (Int, Any) {
        if request.httpMethod == "GET", request.url?.lastPathComponent == "sync-encryption" {
            return (200, ["enabled": false])
        }
        guard let path = request.url?.path, path.contains("/resource-view-states") else { return (404, ["code": "not_found"]) }
        if request.httpMethod == "GET" { return (200, ["states": lock.withLock { states }, "has_more": false]) }
        lock.withLock { puts.append(path) }
        return (404, ["code": "not_found"])   // "gone": the typed write has nothing left to say, which retires the item
    }
}

/// Two Tower connections with the same signer: the original typed workspace (Home) and a workspace on a second NStack candidate
/// that serves read positions through App Data (Winns). Each has its own store partition, queue and routes; nothing may cross.
struct AppDataWorld {
    typealias H = AppDataHarness
    let root: URL
    let identity: IdentityService
    let homeStore: LocalStore, winnsStore: LocalStore
    let homeConnection: ConnectionRecord, winnsConnection: ConnectionRecord
    let homeWorkspace: WorkspaceRecord, winnsWorkspace: WorkspaceRecord
    let home: TypedViewTower, winnsTyped: TypedViewTower
    let winns: FakeAppDataTower
    let transport: StubTransport
    let capabilities: AppDataCapabilities
    let memory: InMemoryAppDataMemory

    var homeSender: WriteSender { sender(homeStore) }
    var winnsSender: WriteSender { sender(winnsStore) }
    func sender(_ store: LocalStore, capabilities: AppDataCapabilities? = nil) -> WriteSender {
        WriteSender(store: store, engine: SyncEngine(), identity: identity, transport: transport, staging: root.appendingPathComponent("Staging"), appData: capabilities ?? self.capabilities)
    }

    func api(_ connection: ConnectionRecord, capabilities: AppDataCapabilities? = nil) throws -> TowerAPI {
        TowerAPI(client: TowerClient(origin: try TowerOrigin(connection.origin), transport: transport, signer: identity), appData: capabilities ?? self.capabilities)
    }

    static func make(optInWinns: Bool = true, mode: FakeAppDataTower.CapabilityMode = .ready, memory: InMemoryAppDataMemory = InMemoryAppDataMemory()) async throws -> AppDataWorld {
        let root = temporaryDirectory()
        let identity = try await makeIdentity()
        let pool = WorkspaceStorePool(catalog: try LocalStore(directory: root.appendingPathComponent("Catalog")), directory: root.appendingPathComponent("Partitions"))
        let homeConnection = ConnectionRecord(origin: try TowerOrigin(H.homeOrigin), signerNpub: TestKeys.npub, towerNpub: nil)
        let winnsConnection = ConnectionRecord(origin: try TowerOrigin(H.winnsOrigin), signerNpub: TestKeys.npub, towerNpub: nil)
        let homeWorkspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId, label: "Pete")))
        let winnsWorkspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId2, label: "Winns")))
        let homeStore = try await pool.store(connection: homeConnection, workspace: homeWorkspace)
        let winnsStore = try await pool.store(connection: winnsConnection, workspace: winnsWorkspace)
        let home = TypedViewTower(), winnsTyped = TypedViewTower()
        let winns = H.winns()
        winns.capabilityMode = mode
        if mode == .notInstalled { winns.uninstall() }
        let transport = StubTransport { request in
            if request.url?.host == "winns.example" { return try winns.handle(request) ?? winnsTyped.handle(request) }
            return home.handle(request)
        }
        let optIn = AppDataOptIn(defaults: nil, arguments: [])
        if optInWinns { optIn.enable(try TowerOrigin(H.winnsOrigin)) }
        return AppDataWorld(root: root, identity: identity, homeStore: homeStore, winnsStore: winnsStore, homeConnection: homeConnection, winnsConnection: winnsConnection,
                            homeWorkspace: homeWorkspace, winnsWorkspace: winnsWorkspace, home: home, winnsTyped: winnsTyped, winns: winns, transport: transport,
                            capabilities: AppDataCapabilities(optIn: optIn, memory: memory), memory: memory)
    }

    var homeBoundary: AppDataBoundary { get throws { AppDataBoundary(origin: try TowerOrigin(H.homeOrigin), signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId) } }
    var winnsBoundary: AppDataBoundary { get throws { AppDataBoundary(origin: try TowerOrigin(H.winnsOrigin), signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId2) } }

    /// The cached view state the generic write needs (scope, channel, activity version) is what the typed sync already stored.
    func seedViewState(_ store: LocalStore, workspace: String, resource: String = H.task, activity: Int = 20, viewed: Int = 3) async throws {
        let state = ViewStateRecord(workspaceId: workspace, resourceType: .task, resourceId: resource, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: activity, viewedActivityVersion: viewed, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        _ = try await store.writer.upsertViewStates(workspaceId: workspace, [state], complete: false)
    }

    @discardableResult
    func queueMark(_ store: LocalStore, _ connection: ConnectionRecord, _ workspace: WorkspaceRecord, version: Int, resource: String = H.task, id: String = UUID().uuidString.lowercased()) async throws -> WriteItem {
        try await store.writer.enqueueWrite(id: id, connection: connection, workspace: workspace, intent: WriteIntent(kind: .viewMark, targetId: resource, payload: [
            "resources": [["resource_type": "task", "resource_id": resource, "viewed_activity_version": version] as [String: any Sendable]] as [any Sendable]]))
    }

    func hostsSeen() -> Set<String> { Set(transport.recorded.compactMap { $0.url?.host }) }
    func homePaths() -> [String] { transport.recorded.filter { $0.url?.host == "tower.example" }.compactMap { $0.url?.path } }
    func winnsPaths() -> [String] { transport.recorded.filter { $0.url?.host == "winns.example" }.compactMap { $0.url?.path } }
    func winnsTypedPaths() -> [String] { winnsPaths().filter { $0.hasPrefix("/api/v4/") && !$0.hasSuffix("/sync-encryption") } }
    func winnsWrites() -> Int { winns.requestCount("POST") + winns.requestCount("PATCH") + winns.requestCount("DELETE") - winns.recorded.filter { $0.method == "POST" && ($0.path.hasSuffix("/query") || $0.path.hasSuffix("/sync")) }.count }
}

final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var value: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Per-workspace negotiation from the capabilities route.
final class AppDataCapabilityTests: XCTestCase {
    typealias H = AppDataHarness
    let ws2 = Fixtures.workspaceId2, app = TestKeys.npub

    func route(_ api: TowerAPI, _ workspace: String? = nil) async -> AppDataAccess {
        await api.appDataAccess(.resourceViewState, workspaceId: workspace ?? ws2, appNpub: app)
    }

    func testAnOriginThatWasNeverOptedInIsTypedAndNeverAsked() async throws {
        let w = try await AppDataWorld.make(optInWinns: false)
        let winns = await route(try w.api(w.winnsConnection)), home = await route(try w.api(w.homeConnection), Fixtures.workspaceId)
        XCTAssertEqual(winns.route, .typed); XCTAssertEqual(home.route, .typed)
        XCTAssertTrue(w.transport.recorded.isEmpty, "no request of any kind: Home can never receive a generic call")
    }

    func testReadyCapabilitiesMakeOnlyReadPositionsGenericAndEveryOtherFamilyIsNeverAsked() async throws {
        let w = try await AppDataWorld.make()
        let access = await route(try w.api(w.winnsConnection))
        XCTAssertEqual(access.route, .generic)
        XCTAssertNotNil(access.client)
        let reason = await w.capabilities.reasons(try w.winnsBoundary)
        XCTAssertEqual(reason[.resourceViewState], "ready")
        let again = await route(try w.api(w.winnsConnection))
        XCTAssertEqual(again.route, .generic)
        XCTAssertEqual(w.winns.recorded.map(\.path), ["/api/v5/workspaces/\(ws2)/apps/\(app)/capabilities"], "one status request, no table probe, answered once per window")
        XCTAssertEqual(w.winns.recorded.map(\.method), ["GET"])
        XCTAssertEqual(w.winns.profileHeaders, [nil], "a workspace on manifest 1 is asked exactly as the installed build asks")
        XCTAssertTrue(w.homePaths().isEmpty)
        XCTAssertEqual(AppDataFamily.allCases, [.resourceViewState, .fileResourceViewState], "pins, scope order and feeds have no generic family to route")
    }

    func testAnotherWorkspaceOnTheSameOriginDecidesForItselfAndNeverInheritsGeneric() async throws {
        let w = try await AppDataWorld.make()
        let api = try w.api(w.winnsConnection)
        let served = await route(api)
        let sibling = await route(api, Fixtures.workspaceId)
        XCTAssertEqual(served.route, .generic)
        XCTAssertNotEqual(sibling.route, .generic, "same Tower, signer and app, different workspace id: no shared decision")
        XCTAssertNotEqual(served.boundary?.id, sibling.boundary?.id)
        XCTAssertTrue(w.winnsPaths().contains { $0.contains(Fixtures.workspaceId) }, "the sibling asked about itself, with its own boundary")
    }

    func testNotInstalledFallsBackToTypedAndThatIsTheOnlyTypedFallback() async throws {
        let w = try await AppDataWorld.make(mode: .notInstalled)
        let access = await route(try w.api(w.winnsConnection))
        XCTAssertEqual(access.route, .typed)
        let reasons = await w.capabilities.reasons(try w.winnsBoundary)
        XCTAssertEqual(reasons[.resourceViewState], "not_installed")
        XCTAssertEqual(w.winns.recorded.count, 1)
    }

    func testEveryOtherAnswerSuspendsAndNeverFallsBackToTyped() async throws {
        let modes: [(FakeAppDataTower.CapabilityMode, String)] = [
            (.transient("app_data_unavailable"), "app_data_unavailable"), (.transient("app_data_not_configured"), "app_data_not_configured"),
            (.transient("app_data_bad_config"), "app_data_bad_config"), (.neutral, "unavailable"), (.notReady, "not_ready"), (.unverifiedBinding, "not_ready"),
            (.manifestMismatch(String(repeating: "f", count: 64)), "manifest_mismatch")]
        for (mode, why) in modes {
            let w = try await AppDataWorld.make(mode: mode)
            let access = await route(try w.api(w.winnsConnection))
            XCTAssertEqual(access.route, .suspended, "\(mode)")
            XCTAssertNil(access.client)
            let reasons = await w.capabilities.reasons(try w.winnsBoundary)
            XCTAssertEqual(reasons[.resourceViewState], why, "\(mode)")
        }
    }

    func testABlockedAnswerIsAskedAgainSoonAndRecoversWithoutEverBeingTyped() async throws {
        let now = LockedClock()
        let w = try await AppDataWorld.make(mode: .transient("app_data_unavailable"))
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, freshFor: 600, retryAfterBlocked: 30, now: { now.value })
        let api = try w.api(w.winnsConnection, capabilities: caps)
        let first = await route(api), cached = await route(api)
        XCTAssertEqual(first.route, .suspended); XCTAssertEqual(cached.route, .suspended)
        XCTAssertEqual(w.winns.requestCount(), 1, "blocked answers are not re-asked on every call")
        w.winns.capabilityMode = .ready
        now.advance(31)
        let recovered = await route(api)
        XCTAssertEqual(recovered.route, .generic)
        XCTAssertEqual(w.winns.requestCount(), 2)
        XCTAssertTrue(w.winnsTypedPaths().isEmpty)
        // A definite answer is trusted for the full window, then a 503 suspends rather than demotes to typed.
        now.advance(300)
        w.winns.capabilityMode = .transient("app_data_bad_config")
        let still = await route(api)
        XCTAssertEqual(still.route, .generic)
        now.advance(301)
        let blocked = await route(api)
        XCTAssertEqual(blocked.route, .suspended)
        XCTAssertTrue(w.winnsTypedPaths().isEmpty)
    }

    func testAFamilyThatWasGenericIsSuspendedNotTypedWhenItIsLaterNotInstalledAndARestartRemembersIt() async throws {
        let now = LockedClock()
        let w = try await AppDataWorld.make()
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, now: { now.value })
        let api = try w.api(w.winnsConnection, capabilities: caps)
        let first = await route(api)
        XCTAssertEqual(first.route, .generic)
        XCTAssertEqual(w.memory.generic(try w.winnsBoundary), [.resourceViewState])
        now.advance(601); w.winns.uninstall()
        let gone = await route(api)
        XCTAssertEqual(gone.route, .suspended, "authority was generic: never fork it back into the typed table")
        let reasons = await caps.reasons(try w.winnsBoundary)
        XCTAssertEqual(reasons[.resourceViewState], "not_installed_after_generic")
        // A restarted app starts from the durable memory, so a first answer of not_installed still cannot demote the family.
        let reborn = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, now: { now.value })
        let restored = await route(try w.api(w.winnsConnection, capabilities: reborn))
        XCTAssertEqual(restored.route, .suspended)
        w.winns.capabilityMode = .ready; w.winns.served = Set(AppDataFamily.allCases.map(\.table)); now.advance(31)
        let back = await route(try w.api(w.winnsConnection, capabilities: reborn))
        XCTAssertEqual(back.route, .generic)
    }

    func testDisablingAnOriginThatWasNeverGenericReturnsToTypedWithoutAnyRequest() async throws {
        let w = try await AppDataWorld.make(mode: .notInstalled)
        let api = try w.api(w.winnsConnection)
        let first = await route(api)
        XCTAssertEqual(first.route, .typed, "not installed and never generic: the only initial typed fallback")
        let before = w.winns.requestCount()
        w.capabilities.optIn.disable(try TowerOrigin(H.winnsOrigin))
        let off = await route(api)
        XCTAssertEqual(off.route, .typed)
        XCTAssertEqual(w.winns.requestCount(), before)
    }

    func testOptingOutAfterGenericSuspendsAndNeverReturnsToTypedEvenAcrossARestart() async throws {
        let w = try await AppDataWorld.make()
        let api = try w.api(w.winnsConnection)
        let on = await route(api)
        XCTAssertEqual(on.route, .generic)
        let before = w.winns.requestCount()
        w.capabilities.optIn.disable(try TowerOrigin(H.winnsOrigin))
        let off = await route(api)
        XCTAssertEqual(off.route, .suspended, "the typed table is no longer authoritative")
        XCTAssertEqual(w.winns.requestCount(), before, "and holding costs no request")
        let decision = await w.capabilities.decision(.resourceViewState, boundary: try w.winnsBoundary, client: TowerClient(origin: try TowerOrigin(H.winnsOrigin), transport: w.transport, signer: w.identity))
        XCTAssertEqual(decision.reason, "opted_out_after_generic")
        // Restart: fresh actor and a fresh opt-in object (switch stays off), only the durable memory survives.
        let reborn = AppDataCapabilities(optIn: AppDataOptIn(defaults: nil, arguments: []), memory: w.memory)
        let after = await route(try w.api(w.winnsConnection, capabilities: reborn))
        XCTAssertEqual(after.route, .suspended)
        let others = await route(try w.api(w.winnsConnection, capabilities: reborn), Fixtures.workspaceId)
        XCTAssertEqual(others.route, .typed, "another workspace of the same Tower that was never generic is unaffected")
        // Opting back in restores generic, never typed.
        reborn.optIn.enable(try TowerOrigin(H.winnsOrigin))
        let back = await route(try w.api(w.winnsConnection, capabilities: reborn))
        XCTAssertEqual(back.route, .generic)
    }

    func testOptingOutAfterGenericHoldsTheQueueWithNoTypedAndNoGenericWrite() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let on = await route(try w.api(w.winnsConnection))
        XCTAssertEqual(on.route, .generic)
        w.capabilities.optIn.disable(try TowerOrigin(H.winnsOrigin))
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        let held = try await w.winnsStore.reader.writeItem(id: item.id)
        XCTAssertEqual(held?.state, .retrying)
        XCTAssertEqual(held?.lastCode, "app_data_suspended")
        XCTAssertEqual(w.winnsTyped.putCount, 0)
        XCTAssertTrue(w.winnsTypedPaths().isEmpty)
        XCTAssertEqual(w.winnsWrites(), 0)
    }

    func testHomeIsNeverAskedAndNeverGeneric() async throws {
        let w = try await AppDataWorld.make()
        let before = w.transport.recorded.count
        let home = await route(try w.api(w.homeConnection), Fixtures.workspaceId)
        XCTAssertEqual(home.route, .typed)
        XCTAssertTrue(w.transport.recorded.dropFirst(before).isEmpty)
        XCTAssertTrue(w.memory.generic(try w.homeBoundary).isEmpty)
    }

    func testCapabilityParsingReadsLimitsAndToleratesANumericManifestVersion() throws {
        let body = #"{"contract":"app-data-v5","app_slug":"ambulando","manifest_version":1,"manifest_sha256":"\#(AppDataRelease.manifestSha256)","ready":true,"tables":[{"name":"resource_view_states","binding":{"state":"active","verified":true}}],"limits":{"snapshot":{"max_rows":2000,"max_bytes":8000000},"batch":{"max_ops":100}}}"#
        let status = AppDataCapabilityStatus.parse(status: 200, body: Data(body.utf8))
        let decision = AppDataDecision.decide(status, family: .resourceViewState, everGeneric: false)
        XCTAssertEqual(decision.route, .generic)
        XCTAssertEqual(decision.limits, .init(snapshotMaxRows: 2000, snapshotMaxBytes: 8_000_000, batchMaxOps: 100))
        XCTAssertEqual(AppDataCapabilityStatus.parse(status: 200, body: Data("{}".utf8)), .error(status: 200, code: nil), "a 200 that is not the contract proves nothing")
        XCTAssertEqual(AppDataDecision.decide(.error(status: 0, code: "transport"), family: .resourceViewState, everGeneric: false).route, .suspended, "a transport failure is never 'not installed'")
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

/// Queued writes, reads and the isolation of the two connections, end to end through the real `WriteSender`, `TowerAPI` and store.
final class AppDataWriteTests: XCTestCase {
    typealias H = AppDataHarness
    let table = "resource_view_states"

    func state(_ store: LocalStore, _ id: String) async throws -> WriteState? { try await store.reader.writeItem(id: id)?.state }

    func testWinnsReadPositionGoesToAppDataAndHomeNeverLeavesTheTypedRoutes() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        try await w.seedViewState(w.homeStore, workspace: Fixtures.workspaceId)
        let winnsItem = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        let homeItem = try await w.queueMark(w.homeStore, w.homeConnection, w.homeWorkspace, version: 12, id: "home-mark")
        try await w.winnsSender.drain(w.winnsConnection)
        let homeAfterWinns = try await w.homeStore.reader.writeItem(id: homeItem.id)
        XCTAssertNotNil(homeAfterWinns, "draining Winns never touches Home's queue")
        XCTAssertTrue(w.homePaths().isEmpty, "Winns' sender sent nothing to Home")
        let retired = try await state(w.winnsStore, winnsItem.id)
        XCTAssertNil(retired, "acknowledged and retired")
        XCTAssertEqual(w.winns.rowsOf(table).count, 1)
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "12")
        XCTAssertEqual(w.winns.rowsOf(table).first?["id"] as? String, AppDataCodec.NewRowKey.resourceViewState(type: "task", resourceId: H.task))
        XCTAssertEqual(w.winnsTyped.putCount, 0, "a generic workspace sends no typed write for this family")
        XCTAssertTrue(w.winnsTypedPaths().isEmpty)
        let stored = try await w.winnsStore.reader.viewStates(workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(stored.first?.viewedActivityVersion, 12)

        let beforeHome = w.winns.requestCount()
        try await w.homeSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), beforeHome, "Home's sender never reaches the Winns Tower")
        XCTAssertEqual(w.home.putCount, 1, "Home stays typed")
        XCTAssertTrue(w.homePaths().allSatisfy { $0.hasPrefix("/api/v4/") }, "Home stays 100% typed: \(w.homePaths())")
        XCTAssertEqual(w.hostsSeen(), ["tower.example", "winns.example"])
    }

    func testAWriteQueuedInOneWorkspaceFlushesOnlyThroughItsOwnConnectionAfterTheUserSwitches() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let queued = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.homeSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), 0)
        let still = try await state(w.winnsStore, queued.id)
        XCTAssertEqual(still, .queued)
        try await w.winnsSender.drain(w.homeConnection)   // even handed the Home connection, the Winns sender refuses a foreign item
        XCTAssertEqual(w.winns.requestCount(), 0)
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winns.rowsOf(table).count, 1)
        XCTAssertEqual(w.home.putCount, 0, "nothing of Winns reached Home")
    }

    func testCapabilityOffFallsBackToTypedOnlyWhenNotInstalled() async throws {
        let w = try await AppDataWorld.make(mode: .notInstalled)
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winnsTyped.putCount, 1, "capabilities proved the family is not generic here: the typed route serves it")
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty)
        XCTAssertEqual(w.winns.recorded.map(\.path), ["/api/v5/workspaces/\(Fixtures.workspaceId2)/apps/\(TestKeys.npub)/capabilities"])
    }

    func testATransientOrUnsafeCapabilityAnswerHoldsTheQueueAndNeverWritesTyped() async throws {
        for mode: FakeAppDataTower.CapabilityMode in [.transient("app_data_unavailable"), .neutral, .notReady, .unverifiedBinding, .manifestMismatch(String(repeating: "0", count: 64))] {
            let w = try await AppDataWorld.make(mode: mode)
            try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
            let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
            try await w.winnsSender.drain(w.winnsConnection)
            let held = try await w.winnsStore.reader.writeItem(id: item.id)
            XCTAssertEqual(held?.state, .retrying, "\(mode)")
            XCTAssertEqual(held?.lastCode, "app_data_suspended", "\(mode)")
            XCTAssertEqual(w.winnsTyped.putCount, 0, "\(mode): no typed fallback")
            XCTAssertTrue(w.winnsTypedPaths().isEmpty, "\(mode)")
            XCTAssertEqual(w.winnsWrites(), 0, "\(mode): and no generic write either")
            XCTAssertTrue(w.homePaths().isEmpty)
        }
    }

    func testAHeldWriteIsDeliveredGenericallyOnceCapabilitiesRecover() async throws {
        let now = LockedClock()
        let w = try await AppDataWorld.make(mode: .transient("app_data_unavailable"))
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, now: { now.value })
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        let sender = w.sender(w.winnsStore, capabilities: caps)
        try await sender.drain(w.winnsConnection)
        let held = try await state(w.winnsStore, item.id)
        XCTAssertEqual(held, .retrying)
        w.winns.capabilityMode = .ready; now.advance(31)
        try await w.winnsStore.writer.retryWrite(id: item.id, force: true)
        try await sender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "12")
        XCTAssertEqual(w.winnsTyped.putCount, 0)
    }

    func testALostResponseReplaysTheReceiptAndAppliesOnce() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let first = try await state(w.winnsStore, item.id)
        XCTAssertEqual(first, .retrying, "the response was lost after the commit")
        try await w.winnsStore.writer.retryWrite(id: item.id, force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winns.rowsOf(table).first?["row_version"] as? String, "1", "applied once")
        XCTAssertEqual(w.winns.rowsOf(table).count, 1)
    }

    func testReadPositionsAreMonotonicAndABehindWatermarkSendsNothing() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        func mark(_ version: Int, id: String) async throws {
            try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: version, id: id)
            try await w.winnsSender.drain(w.winnsConnection)
        }
        try await mark(12, id: "v1")
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "12")
        try await mark(7, id: "v2")
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "12", "never backwards")
        XCTAssertEqual(w.winns.rowsOf(table).first?["row_version"] as? String, "1", "a behind watermark sends nothing")
        try await mark(20, id: "v3")
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "20")
        let stored = try await w.winnsStore.reader.viewStates(workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(stored.first?.viewedActivityVersion, 20)
        XCTAssertEqual(stored.first?.unread, false)
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testACASConflictReplansAgainstTheNewerRowAndNeverOverwritesIt() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let key = AppDataCodec.NewRowKey.resourceViewState(type: "task", resourceId: H.task)
        w.winns.external(table, id: key, data: H.viewData(H.task, viewed: "5"))
        let tower = w.winns
        // Another device reads further between this device's read and its write.
        let transport = w.transport
        let racing = StubTransport { request in
            if request.httpMethod == "PATCH", tower.rowsOf("resource_view_states").first?["row_version"] as? String == "1" { tower.external("resource_view_states", id: key, data: ["viewed_activity_version": "25"]) }
            return try transport.handlerResult(request)
        }
        try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 20, id: "lower")
        let lower = WriteSender(store: w.winnsStore, engine: SyncEngine(), identity: w.identity, transport: racing, staging: w.root.appendingPathComponent("Staging"), appData: w.capabilities)
        try await lower.drain(w.winnsConnection)
        let kept = try await state(w.winnsStore, "lower")
        XCTAssertNil(kept, "the other device is already ahead: this read is covered, done")
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "25", "the newer watermark stands")
        // A higher watermark than the newer row is applied on top of it with the fresh version.
        try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 40, id: "higher")
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winns.rowsOf(table).first?["viewed_activity_version"] as? String, "40")
        XCTAssertEqual(w.winns.rowsOf(table).first?["row_version"] as? String, "3")
    }

    func testAServerSideMonotonicRefusalMeansTheReadIsAlreadyCovered() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        w.winns.inject(.status(409, "monotonic_violation"), matching: "/rows/")
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertEqual(w.winnsTyped.putCount, 0)
    }

    func testATombstonedRowIsNotResurrectedOrWrittenTypedAndTheWriteIsKept() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let key = AppDataCodec.NewRowKey.resourceViewState(type: "task", resourceId: H.task)
        w.winns.external(table, id: key, data: H.viewData(H.task, viewed: "5"))
        w.winns.external(table, id: key, data: [:], deleted: true)
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        let held = try await w.winnsStore.reader.writeItem(id: item.id)
        XCTAssertEqual(held?.state, .retrying, "the tombstone keeps its key: the write is retried, not lost")
        XCTAssertEqual(held?.lastCode, "view_state_conflict")
        XCTAssertNil(w.winns.rowsOf(table).first { $0["deleted_at"] is NSNull })
        XCTAssertEqual(w.winnsTyped.putCount, 0)
    }

    func testHostingBlockIsPermanentAndRateLimitRetriesWithoutWriting() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        let blocked = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12, id: "blocked")
        w.winns.inject(.status(402, "hosting_exhausted"), matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let item = try await w.winnsStore.reader.writeItem(id: blocked.id)
        XCTAssertEqual(item?.state, .failed); XCTAssertEqual(item?.lastStatus, 402)
        XCTAssertEqual(item?.lastError, "This workspace's hosting is paused, so changes can't be saved right now.")
        try await w.winnsStore.writer.discardWrite(id: blocked.id)
        let limited = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12, id: "limited")
        w.winns.inject(.status(429, "rate_limited"), matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let retrying = try await state(w.winnsStore, limited.id)
        XCTAssertEqual(retrying, .retrying)
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty)
        XCTAssertEqual(w.winnsTyped.putCount, 0)
    }

    func testAResourceTheCacheDoesNotKnowIsSkippedNotGuessed() async throws {
        let w = try await AppDataWorld.make()
        let item = try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        let done = try await state(w.winnsStore, item.id)
        XCTAssertNil(done)
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty, "no scope or channel to send: nothing is invented")
    }

    func testReadsOverlayTheGenericWatermarkOnTheTypedCountersAndNeverMoveItBackwards() async throws {
        let w = try await AppDataWorld.make()
        w.winns.queryPageCap = 2
        for n in 0..<5 { w.winns.external(table, id: H.uuid(300 + n), data: H.viewData(H.uuid(500 + n), viewed: "20")) }
        w.winns.external(table, id: H.uuid(310), data: H.viewData(H.uuid(520), viewed: "20"), deleted: true)
        w.winnsTyped.states = [["workspace_id": Fixtures.workspaceId2, "resource_type": "task", "resource_id": H.uuid(500), "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1,
                                "activity_version": 20, "viewed_activity_version": 3, "row_version": 1, "updated_at": "2026-11-02T10:00:00.000Z"],
                               ["workspace_id": Fixtures.workspaceId2, "resource_type": "task", "resource_id": H.uuid(501), "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1,
                                "activity_version": 30, "viewed_activity_version": 28, "row_version": 1, "updated_at": "2026-11-02T10:00:00.000Z"]]
        let states = try await (try w.api(w.winnsConnection)).viewStates(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.first { $0.resourceId == H.uuid(500) }?.viewedActivityVersion, 20, "the generic watermark is applied")
        XCTAssertEqual(states.first { $0.resourceId == H.uuid(501) }?.viewedActivityVersion, 28, "a larger typed value is never lowered")
        XCTAssertEqual(states.first { $0.resourceId == H.uuid(500) }?.activityVersion, 20, "typed stays the source of activity counters")
        XCTAssertTrue(w.winns.recorded.filter { $0.path.hasSuffix("/query") }.count >= 3, "paged at two rows per page, nothing trimmed")
        let typed = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: H.task, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 20, viewedActivityVersion: 3, rowVersion: 1, updatedAt: "x")
        XCTAssertEqual(TowerAPI.overlay([typed], views: ["task:\(H.task)": .init(viewed: 1)], profile: .v52).first?.viewedActivityVersion, 3, "the larger watermark wins")
        XCTAssertTrue(w.homePaths().isEmpty)
    }

    func testGenericRowsOfATypeThisBuildDoesNotKnowAreIgnoredAndNeverFailTheRead() async throws {
        let w = try await AppDataWorld.make()
        w.winns.external(table, id: H.uuid(600), data: H.viewData(H.uuid(700), viewed: "9"))
        for (n, type) in ["file", "future_kind", "channel"].enumerated() {
            w.winns.external(table, id: H.uuid(610 + n), data: H.viewData(H.uuid(710 + n), viewed: "50", type: type))
        }
        w.winnsTyped.states = [["workspace_id": Fixtures.workspaceId2, "resource_type": "task", "resource_id": H.uuid(700), "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1,
                                "activity_version": 20, "viewed_activity_version": 1, "row_version": 1, "updated_at": "2026-11-02T10:00:00.000Z"],
                               ["workspace_id": Fixtures.workspaceId2, "resource_type": "future_kind", "resource_id": H.uuid(711), "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1,
                                "activity_version": 20, "viewed_activity_version": 1, "row_version": 1, "updated_at": "2026-11-02T10:00:00.000Z"]]
        let states = try await (try w.api(w.winnsConnection)).viewStates(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(states.map(\.resourceId), [H.uuid(700)], "an unknown typed type is skipped and the known card is unaffected")
        XCTAssertEqual(states.first?.viewedActivityVersion, 9)
    }

    func testASuspendedWorkspaceFailsItsReadWithoutTouchingTheCachedStatesOrTheTypedRoute() async throws {
        let w = try await AppDataWorld.make(mode: .transient("app_data_unavailable"))
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        do { _ = try await (try w.api(w.winnsConnection)).viewStates(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub); XCTFail("reads are suspended too") }
        catch TowerError.http(503, "app_data_suspended", _) {}
        let cached = try await w.winnsStore.reader.viewStates(workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(cached.count, 1, "cached rows stay readable")
        XCTAssertTrue(w.winnsTypedPaths().isEmpty)
    }

    func testAHomeWorkspaceOnATowerThatWasNeverOptedInStaysTypedWhateverWinnsDoes() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.homeStore, workspace: Fixtures.workspaceId)
        try await w.queueMark(w.homeStore, w.homeConnection, w.homeWorkspace, version: 12)
        let states = try await (try w.api(w.homeConnection)).viewStates(workspaceId: Fixtures.workspaceId, appNpub: TestKeys.npub)
        XCTAssertTrue(states.isEmpty)
        try await w.homeSender.drain(w.homeConnection)
        XCTAssertEqual(w.winns.requestCount(), 0)
        XCTAssertTrue(w.homePaths().allSatisfy { $0.hasPrefix("/api/v4/") })
        XCTAssertFalse(w.homePaths().isEmpty)
        XCTAssertEqual(w.hostsSeen(), ["tower.example"])
    }

    func testDeletingOrLeavingOneWorkspaceNeverTouchesTheOthersGenericState() async throws {
        let w = try await AppDataWorld.make()
        try await w.seedViewState(w.winnsStore, workspace: Fixtures.workspaceId2)
        try await w.queueMark(w.winnsStore, w.winnsConnection, w.winnsWorkspace, version: 12)
        try await w.winnsSender.drain(w.winnsConnection)
        _ = try await w.homeStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId, [], complete: true)
        let winnsStates = try await w.winnsStore.reader.viewStates(workspaceId: Fixtures.workspaceId2)
        XCTAssertEqual(winnsStates.first?.viewedActivityVersion, 12)
        // Losing access to Winns forgets its negotiated routes; the durable "was generic" memory stays with that boundary only.
        let boundary = try w.winnsBoundary
        XCTAssertEqual(w.memory.generic(boundary), [.resourceViewState])
        let homeBoundary = AppDataBoundary(origin: try TowerOrigin(H.homeOrigin), signerNpub: TestKeys.npub, appNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId)
        XCTAssertTrue(w.memory.generic(homeBoundary).isEmpty)
        await w.capabilities.forget(boundary)
        XCTAssertEqual(w.winns.rowsOf(table).count, 1, "forgetting a boundary deletes no server data")
    }
}
