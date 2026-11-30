import Foundation
import XCTest
@testable import AmbulandoCore

enum AppDataHarness {
    static let homeOrigin = "https://tower.example"
    static let winnsOrigin = "https://winns.example"
    static let task = "00000000-0000-4000-8000-000000000040"
    static func uuid(_ n: Int) -> String { "00000000-0000-4000-8000-\(String(format: "%012d", n))" }

    static func winns(served: Set<String>? = nil, workspace: String = Fixtures.workspaceId2) -> FakeAppDataTower {
        served.map { FakeAppDataTower(origin: winnsOrigin, workspaceId: workspace, appNpub: TestKeys.npub, served: $0) }
            ?? FakeAppDataTower(origin: winnsOrigin, workspaceId: workspace, appNpub: TestKeys.npub)
    }

    static func client(_ tower: FakeAppDataTower) async throws -> (client: AppDataClient, transport: StubTransport) {
        let transport = StubTransport(tower.handler())
        let tc = TowerClient(origin: try TowerOrigin(tower.origin), transport: transport, signer: try await makeIdentity())
        return (AppDataClient(client: tc, context: try AppDataContext(workspaceId: tower.workspaceId, appNpub: tower.appNpub)), transport)
    }

    static func pinData(_ resource: String, pinned: Bool = true, type: String = "task") -> [String: Any] {
        ["resource_type": type, "resource_id": resource, "thread_id": type == "thread" ? resource : NSNull(), "channel_id": NSNull(), "scope_id": NSNull(),
         "root_record_id": NSNull(), "pinned": pinned, "pinned_at": "2026-11-02T10:00:00+00:00", "order_position": NSNull()]
    }

    static func insert(_ resource: String, key: String, mutation: String = "m-insert") -> AppDataPlan {
        AppDataPlan(op: .insert, family: .personalPin, key: key, mutationId: mutation, expectedRowVersion: "0", data: pinData(resource))
    }
}

/// Generic transport semantics against a stateful fake of the v5 routes.
final class AppDataClientTests: XCTestCase {
    typealias H = AppDataHarness

    func testInsertUpdateAndTombstoneUseDecimalStringCASVersions() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        let key = H.uuid(1)
        guard case .committed(let created, false) = try await c.write(H.insert(H.task, key: key)) else { return XCTFail("insert") }
        XCTAssertEqual(created?.rowVersion, "1")
        XCTAssertEqual(created?.typedObject?["pinned"] as? Bool, true)
        let update = AppDataPlan(op: .update, family: .personalPin, key: key, mutationId: "m-unpin", expectedRowVersion: "1", data: ["pinned": false])
        guard case .committed(let updated, _) = try await c.write(update) else { return XCTFail("update") }
        XCTAssertEqual(updated?.rowVersion, "2")
        let delete = AppDataPlan(op: .delete, family: .personalPin, key: key, mutationId: "m-delete", expectedRowVersion: "2", data: nil)
        guard case .committed(let tombstone, _) = try await c.write(delete) else { return XCTFail("delete") }
        XCTAssertEqual(tombstone?.tombstone, true)
        XCTAssertNil(tombstone?.typed, "a tombstone has no typed projection")
        let gone = try await c.read(.personalPin, key: key)
        XCTAssertNil(gone, "a tombstone is neutral-404 to a plain read")
        let all = try await c.readAll(.personalPin)
        XCTAssertTrue(all.upserts.isEmpty)
        XCTAssertTrue(all.deletes.isEmpty, "queries exclude tombstones; deletes arrive through sync")
    }

    func testStaleUpdateConflictsWithTheCurrentRowAndWritesNothing() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        let key = H.uuid(2)
        _ = try await c.write(H.insert(H.task, key: key))
        tower.external("personal_pins", id: key, data: ["pinned": false])
        let stale = AppDataPlan(op: .update, family: .personalPin, key: key, mutationId: "m-stale", expectedRowVersion: "1", data: ["pinned": true, "order_position": 3])
        guard case .conflict(let version, let current) = try await c.write(stale) else { return XCTFail("expected a CAS conflict") }
        XCTAssertEqual(version, "2")
        XCTAssertEqual(current?.typedObject?["pinned"] as? Bool, false)
        XCTAssertEqual(tower.rowsOf("personal_pins").first?["pinned"] as? Bool, false)
        XCTAssertEqual(tower.rowsOf("personal_pins").first?["order_position"] as? NSNull, NSNull(), "the stale patch left no partial change")
        // Creating a row that already exists conflicts too and names the existing row.
        guard case .conflict(_, let existing) = try await c.write(H.insert(H.task, key: key, mutation: "m-dup")) else { return XCTFail("duplicate insert") }
        XCTAssertEqual(existing?.id, key)
    }

    func testReceiptReplayAppliesOnceAndReusedIdWithAnotherBodyIsRefused() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        let key = H.uuid(3)
        tower.inject(.dropResponseAfterCommit, matching: "/rows/\(key)")
        do { _ = try await c.write(H.insert(H.task, key: key)); XCTFail("the response was lost") } catch {}
        XCTAssertEqual(tower.rowsOf("personal_pins").count, 1, "the write committed before the response was lost")
        guard case .committed(let row, let replayed) = try await c.write(H.insert(H.task, key: key)) else { return XCTFail("replay") }
        XCTAssertTrue(replayed, "an identical resend answers from its receipt")
        XCTAssertEqual(row?.rowVersion, "1")
        XCTAssertEqual(tower.rowsOf("personal_pins").first?["row_version"] as? String, "1", "applied exactly once")
        let different = AppDataPlan(op: .insert, family: .personalPin, key: key, mutationId: "m-insert", expectedRowVersion: "0", data: H.pinData(H.uuid(99)))
        guard case .failed(409, "mutation_id_reused", false) = try await c.write(different) else { return XCTFail("reuse must be refused") }
    }

    func testUniqueNaturalKeyViolationIsReportedNotRetried() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        _ = try await c.write(H.insert(H.task, key: H.uuid(4), mutation: "a"))
        guard case .constraintViolation = try await c.write(H.insert(H.task, key: H.uuid(5), mutation: "b")) else { return XCTFail("second row for the same resource") }
        XCTAssertEqual(tower.rowsOf("personal_pins").count, 1)
    }

    func testKeysetPagingReadsEveryRowAcrossPagesAndNeverTrims() async throws {
        let tower = H.winns(), (c, transport) = try await H.client(tower)
        tower.queryPageCap = 50
        for n in 0..<205 { tower.external("personal_pins", id: H.uuid(1000 + n), data: H.pinData(H.uuid(5000 + n))) }
        let all = try await c.readAll(.personalPin)
        XCTAssertEqual(all.upserts.count, 205)
        XCTAssertEqual(Set(all.upserts.map(\.id)).count, 205)
        let queries = transport.recorded.filter { $0.url?.path.hasSuffix("/query") == true }
        XCTAssertEqual(queries.count, 5, "205 rows at 50 per page")
        XCTAssertTrue(queries.dropFirst().allSatisfy { (try? JSONSerialization.jsonObject(with: $0.httpBody!) as? [String: Any])?["after"] is String })
    }

    func testAStaleQueryCursorRestartsOnceThenGivesUp() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        tower.queryPageCap = 2
        for n in 0..<5 { tower.external("personal_pins", id: H.uuid(2000 + n), data: H.pinData(H.uuid(6000 + n))) }
        tower.inject(.status(409, "reset_required"), matching: "/query")
        let all = try await c.readAll(.personalPin)
        XCTAssertEqual(all.upserts.count, 5, "one restart recovers")
        tower.inject(.status(409, "reset_required"), matching: "/query"); tower.inject(.status(409, "reset_required"), matching: "/query")
        do { _ = try await c.readAll(.personalPin); XCTFail("two resets in a row must surface") } catch AppDataError.resetRequired {}
    }

    func testSnapshotThenDeltaCarriesUpsertsAndTombstones() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        for n in 0..<3 { tower.external("personal_pins", id: H.uuid(3000 + n), data: H.pinData(H.uuid(7000 + n))) }
        let snapshot = try await c.sync(cursor: nil)
        XCTAssertTrue(snapshot.snapshot)
        XCTAssertEqual(snapshot.upserts.count, 3)
        XCTAssertTrue(snapshot.cursor.hasPrefix("delta:"))
        tower.external("personal_pins", id: H.uuid(3001), data: ["pinned": false])
        tower.external("personal_pins", id: H.uuid(3002), data: [:], deleted: true)
        tower.external("scope_orders", id: H.uuid(9), data: ["scope_ids": [H.uuid(31)]])
        let delta = try await c.sync(cursor: snapshot.cursor)
        XCTAssertFalse(delta.snapshot)
        XCTAssertEqual(Set(delta.upserts.map(\.id)), [H.uuid(3001), H.uuid(9)])
        XCTAssertEqual(delta.deletes.map(\.id), [H.uuid(3002)])
        let quiet = try await c.sync(cursor: delta.cursor)
        XCTAssertEqual(quiet.upserts.count, 0, "nothing new")
    }

    func testMultiPageSnapshotIsReturnedOnlyOnceCompleteAndDeduplicatedByOwnerAndId() async throws {
        let tower = H.winns(), (c, transport) = try await H.client(tower)
        for n in 0..<250 { tower.external("personal_pins", id: H.uuid(4000 + n), data: H.pinData(H.uuid(8000 + n))) }
        let snapshot = try await c.sync(cursor: nil)
        XCTAssertEqual(snapshot.upserts.count, 250)
        XCTAssertGreaterThan(transport.recorded.filter { $0.url?.path.hasSuffix("/sync") == true }.count, 1)
        XCTAssertEqual(Set(snapshot.upserts.map(AppDataClient.identity)).count, 250)
    }

    func testSnapshotLimitIsSurfacedNeverTrimmedAndKeysetReadsStillComplete() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        tower.snapshotRowLimit = 10
        for n in 0..<30 { tower.external("personal_pins", id: H.uuid(5000 + n), data: H.pinData(H.uuid(9000 + n))) }
        do { _ = try await c.sync(cursor: nil); XCTFail("413 must be thrown, not worked around by trimming") } catch AppDataError.snapshotLimit {}
        let all = try await c.readAll(.personalPin)
        XCTAssertEqual(all.upserts.count, 30, "the bounded fallback reads everything through keyset pages")
    }

    func testAccessChangedAndEpochResetRequireDroppingTheGenericCache() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        tower.resetNextSync = true
        do { _ = try await c.sync(cursor: "delta:1"); XCTFail() } catch AppDataError.resetRequired {}
        tower.inject(.status(409, "reset_required"), matching: "/sync")
        do { _ = try await c.sync(cursor: "delta:1"); XCTFail() } catch AppDataError.resetRequired {}
    }

    func testStatusSemanticsAre402Hosting403And404Neutral409Conflict413Limit429RateAndRetryable5xx() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        func status(_ code: Int, _ body: String, matching: String = "/rows/") async throws -> AppDataWriteOutcome {
            tower.inject(.status(code, body), matching: matching)
            return try await c.write(H.insert(H.task, key: H.uuid(7), mutation: "m-\(code)"))
        }
        let r402 = try await status(402, "hosting_exhausted")
        XCTAssertEqual(r402, .failed(status: 402, code: "hosting_exhausted", retryable: false))
        let r403 = try await status(403, "forbidden")
        XCTAssertEqual(r403, .failed(status: 403, code: "forbidden", retryable: false))
        let r404 = try await status(404, "unavailable")
        XCTAssertEqual(r404, .failed(status: 404, code: "unavailable", retryable: false))
        let r413 = try await status(413, "row_too_large")
        XCTAssertEqual(r413, .failed(status: 413, code: "row_too_large", retryable: false))
        let r429 = try await status(429, "rate_limited")
        XCTAssertEqual(r429, .failed(status: 429, code: "rate_limited", retryable: true))
        let r503 = try await status(503, "app_data_unavailable")
        XCTAssertEqual(r503, .failed(status: 503, code: "app_data_unavailable", retryable: true))
        XCTAssertEqual(AppDataTransport.classify(402, Data()), .hostingBlocked)
        XCTAssertEqual(AppDataTransport.classify(429, Data()), .rateLimited)
        XCTAssertEqual(AppDataTransport.classify(413, Data(#"{"code":"snapshot_limit"}"#.utf8)), .snapshotLimit)
        XCTAssertEqual(tower.rowsOf("personal_pins").count, 0, "no failed attempt wrote a row")
    }

    func testBatchAppliesAllOrNoneAndNamesTheFailingOperation() async throws {
        let tower = H.winns(), (c, _) = try await H.client(tower)
        for n in 1...3 { _ = try await c.write(H.insert(H.uuid(100 + n), key: H.uuid(10 + n), mutation: "seed\(n)")) }
        func move(_ n: Int, to position: Int, version: String = "1") -> AppDataPlan {
            AppDataPlan(op: .update, family: .personalPin, key: H.uuid(10 + n), mutationId: "x", expectedRowVersion: version, data: ["order_position": position])
        }
        guard case .committed(let replayed, let rows) = try await c.batch(mutationId: "reorder-1", [move(1, to: 2), move(2, to: 0), move(3, to: 1)]) else { return XCTFail() }
        XCTAssertFalse(replayed); XCTAssertEqual(rows.compactMap { $0?.rowVersion }, ["2", "2", "2"])
        XCTAssertEqual(tower.rowsOf("personal_pins").map { $0["order_position"] as! Int }, [2, 0, 1])
        // Rows are now at version 2: a batch built on version 1 conflicts at its first stale op and rolls everything back.
        guard case .conflict(let index, let version, _) = try await c.batch(mutationId: "reorder-2", [move(1, to: 0, version: "2"), move(2, to: 1, version: "1")]) else { return XCTFail("stale op") }
        XCTAssertEqual(index, 1); XCTAssertEqual(version, "2")
        XCTAssertEqual(tower.rowsOf("personal_pins").map { $0["order_position"] as! Int }, [2, 0, 1], "the first op was rolled back too")
        guard case .committed(let again, _) = try await c.batch(mutationId: "reorder-1", [move(1, to: 2), move(2, to: 0), move(3, to: 1)]) else { return XCTFail() }
        XCTAssertTrue(again, "the identical batch replays its receipt")
    }

    func testOnlyTheDataRoutesAreSignableAndAdminRoutesAreRefused() throws {
        let origin = try TowerOrigin(AppDataHarness.winnsOrigin), ws = Fixtures.workspaceId2, app = TestKeys.npub
        for ok in ["sync", "batch", "tables/personal_pins/query", "tables/personal_pins/rows/\(AppDataHarness.uuid(1))"] {
            XCTAssertNoThrow(try origin.url(path: "/api/v5/workspaces/\(ws)/apps/\(app)/\(ok)"), ok)
        }
        for bad in ["manifest", "manifest/approve", "registration", "tables/unknown/query", "tables/personal_pins/rows", "tables/personal_pins/rows/a/b", "tables/personal_pins/rows/has space"] {
            XCTAssertThrowsError(try origin.url(path: "/api/v5/workspaces/\(ws)/apps/\(app)/\(bad)"), bad)
        }
        XCTAssertThrowsError(try origin.url(path: "/api/v5/workspaces/not-a-uuid/apps/\(app)/sync"))
        XCTAssertThrowsError(try origin.url(path: "/api/v5/workspaces/\(ws)/apps/npub1bad/sync"))
    }
}
