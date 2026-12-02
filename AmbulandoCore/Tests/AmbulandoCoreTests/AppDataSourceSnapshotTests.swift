import Foundation
import XCTest
@testable import AmbulandoCore

/// Source-revision snapshots (file activity token = parent revision + every retained child revision, tombstones included), against the committed
/// provider protocol and an injected, NOT production, alias. Nothing here enables an alias in production.
final class AppDataSourceSnapshotTests: XCTestCase {
    typealias S = AppDataSourceSnapshot
    let parent = "00000000-0000-4000-8000-000000000040"
    func uuid(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }
    override func setUp() { AppDataSourceAliases.reset() }
    override func tearDown() { AppDataSourceAliases.reset() }

    private func row(_ role: String, _ id: String, _ revision: String, deleted: Bool = false, parent: String? = nil) -> [String: Any] {
        ["source_role": role, "source_id": id, "parent_id": parent ?? self.parent, "revision": revision, "deleted": deleted]
    }

    private func page(head: String = "h1", rows: [[String: Any]], after: String? = nil, complete: Bool = true, completeness: String = "complete_retained", recovery: String = "full_recapture") -> Data {
        try! JSONSerialization.data(withJSONObject: ["head": head, "rows": rows, "after": after as Any? ?? NSNull(), "complete": complete, "completeness": completeness, "recovery": recovery])
    }

    func testTheTokenIsTheParentRevisionPlusEveryChildRevisionTombstonesIncluded() throws {
        var a = S.Accumulator(parentId: parent)
        XCTAssertFalse(try a.add(try S.parse(page(rows: [row("parent", parent, "7"), row("child", uuid(1), "3")], after: "p2", complete: false))))
        XCTAssertThrowsError(try a.token(), "nothing is readable before the last page")
        XCTAssertTrue(try a.add(try S.parse(page(rows: [row("child", uuid(2), "5", deleted: true), row("child", parent, "11")]))), "a child may reuse its parent's UUID")
        XCTAssertEqual(try a.token(), 7 + 3 + 5 + 11, "a deleted comment still counts: its revision moved when it was deleted")
    }

    func testDroppingATombstoneWouldLowerTheTokenWhichTheSnapshotNeverDoes() throws {
        func token(_ rows: [[String: Any]]) throws -> Int64? { var a = S.Accumulator(parentId: parent); _ = try a.add(try S.parse(page(rows: rows))); return try a.token() }
        let live = try token([row("parent", parent, "4"), row("child", uuid(1), "2")])
        let afterDelete = try token([row("parent", parent, "4"), row("child", uuid(1), "3", deleted: true)])
        XCTAssertEqual(live, 6); XCTAssertEqual(afterDelete, 7); XCTAssertGreaterThan(afterDelete!, live!, "monotonic across a delete")
    }

    func testExactSigned64ArithmeticAndOverflowIsRefusedNotWrapped() throws {
        var a = S.Accumulator(parentId: parent)
        _ = try a.add(try S.parse(page(rows: [row("parent", parent, "9007199254740993"), row("child", uuid(1), "9007199254740993")])))
        XCTAssertEqual(try a.token(), 18014398509481986, "beyond 2^53, exact")
        var big = S.Accumulator(parentId: parent)
        _ = try big.add(try S.parse(page(rows: [row("parent", parent, "9223372036854775807"), row("child", uuid(1), "1")])))
        XCTAssertThrowsError(try big.token()) { XCTAssertEqual($0 as? S.Failure, .overflow) }
    }

    func testAChangedHeadARepeatedCursorDuplicatesAndForeignRowsInvalidateTheCapture() throws {
        var a = S.Accumulator(parentId: parent)
        _ = try a.add(try S.parse(page(head: "h1", rows: [row("parent", parent, "1")], after: "p2", complete: false)))
        XCTAssertThrowsError(try a.add(try S.parse(page(head: "h2", rows: [], after: "p3", complete: false)))) { XCTAssertEqual($0 as? S.Failure, .headChanged) }
        var b = S.Accumulator(parentId: parent)
        _ = try b.add(try S.parse(page(rows: [row("parent", parent, "1")], after: "p2", complete: false)))
        XCTAssertThrowsError(try b.add(try S.parse(page(rows: [], after: "p2", complete: false)))) { XCTAssertEqual($0 as? S.Failure, .repeatedCursor) }
        var c = S.Accumulator(parentId: parent)
        _ = try c.add(try S.parse(page(rows: [row("parent", parent, "1"), row("child", uuid(1), "2")], after: "p2", complete: false)))
        XCTAssertThrowsError(try c.add(try S.parse(page(rows: [row("child", uuid(1), "2")])))) { XCTAssertEqual($0 as? S.Failure, .duplicateRow("child:\(uuid(1))")) }
        var d = S.Accumulator(parentId: parent)
        XCTAssertThrowsError(try d.add(try S.parse(page(rows: [row("child", uuid(1), "2", parent: uuid(9))])))) { XCTAssertEqual($0 as? S.Failure, .wrongParent(uuid(1))) }
        var e = S.Accumulator(parentId: parent)
        _ = try e.add(try S.parse(page(rows: [row("child", uuid(1), "2")])))
        XCTAssertThrowsError(try e.token()) { XCTAssertEqual($0 as? S.Failure, .missingParent) }
        var f = S.Accumulator(parentId: parent)
        _ = try f.add(try S.parse(page(rows: [row("parent", parent, "4", deleted: true), row("child", uuid(1), "2")])))
        XCTAssertNil(try f.token(), "a deleted parent has no card")
    }

    func testTheParserIsStrict() {
        let good = row("parent", parent, "1")
        for (name, data) in [("zero revision", page(rows: [row("parent", parent, "0")])), ("negative", page(rows: [row("parent", parent, "-1")])), ("leading zero", page(rows: [row("parent", parent, "01")])),
                             ("beyond int64", page(rows: [row("parent", parent, "9223372036854775808")])), ("bad role", page(rows: [row("sibling", parent, "1")])),
                             ("number revision", try! JSONSerialization.data(withJSONObject: ["head": "h", "rows": [["source_role": "parent", "source_id": parent, "parent_id": parent, "revision": 1, "deleted": false]], "after": NSNull(), "complete": true, "completeness": "complete_retained", "recovery": "full_recapture"])),
                             ("wrong completeness", page(rows: [good], completeness: "best_effort")), ("wrong recovery", page(rows: [good], recovery: "journal_replay")),
                             ("complete with cursor", page(rows: [good], after: "x", complete: true)), ("incomplete without cursor", page(rows: [good], after: nil, complete: false)),
                             ("no head", try! JSONSerialization.data(withJSONObject: ["rows": [good], "after": NSNull(), "complete": true, "completeness": "complete_retained", "recovery": "full_recapture"]))] {
            XCTAssertThrowsError(try S.parse(data), name)
        }
        XCTAssertNoThrow(try S.parse(page(rows: [good])))
    }

    // MARK: Client

    private func client(_ handler: @escaping StubTransport.Handler) async throws -> (AppDataClient, StubTransport) {
        let transport = StubTransport(handler)
        let tc = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: try await makeIdentity())
        return (AppDataClient(client: tc, context: try AppDataContext(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)), transport)
    }

    func testAnAliasThatIsNotAllowedIsNeverCalled() async throws {
        let (c, transport) = try await client { _ in (200, [:]) }
        let outcome = await c.sourceSnapshot(alias: "file_revisions", parentId: parent, profileHeader: "3")
        XCTAssertEqual(outcome, .withheld("not_enabled"))
        XCTAssertTrue(transport.recorded.isEmpty, "no request leaves the device while the production allowlist is empty")
    }

    func testAMultiPageCaptureUnderOneHeadIsReducedAtomicallyWithTheSelectionHeader() async throws {
        AppDataSourceAliases.allow("file_revisions")
        let p1 = page(rows: [row("parent", parent, "7")], after: "p2", complete: false), p2 = page(rows: [row("child", uuid(1), "5", deleted: true)])
        let (c, transport) = try await client { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            return (200, try JSONSerialization.jsonObject(with: body?["after"] as? String == "p2" ? p2 : p1))
        }
        let outcome = await c.sourceSnapshot(alias: "file_revisions", parentId: parent, profileHeader: "3")
        XCTAssertEqual(outcome, .token(12, head: "h1"))
        let sent = transport.recorded
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/sources/file_revisions/snapshot") && $0.value(forHTTPHeaderField: AppDataTransport.profileHeader) == "3" })
    }

    func testEveryRefusalWithholdsFreshnessAndNeverAPartialToken() async throws {
        AppDataSourceAliases.allow("file_revisions")
        for (status, code, expected) in [(404, "unavailable", "unavailable"), (409, "unsupported_read_profile", "unsupported_read_profile"), (409, "retention_incomplete", "retention_incomplete"),
                                         (413, "bounds", "bounds"), (429, "quota", "quota"), (503, "x", "http_503")] {
            let (c, _) = try await client { _ in (status, ["code": code]) }
            let outcome = await c.sourceSnapshot(alias: "file_revisions", parentId: parent, profileHeader: "3")
            XCTAssertEqual(outcome, .withheld(expected), "\(status)")
        }
        let (broken, _) = try await client { _ in (200, ["head": "h", "rows": [], "after": NSNull(), "complete": true, "completeness": "partial", "recovery": "full_recapture"]) }
        let outcome = await broken.sourceSnapshot(alias: "file_revisions", parentId: parent, profileHeader: "3")
        guard case .withheld = outcome else { return XCTFail("an unusable reply is withheld: \(outcome)") }
    }

    func testFreshnessIsInvalidatedByHintsAndReconnect() async {
        let tokens = AppDataSourceTokens()
        await tokens.store(parent, token: 12, head: "h1")
        let held = await tokens.fresh(parent)
        XCTAssertEqual(held, 12)
        await tokens.invalidate(parent)
        let afterHint = await tokens.fresh(parent)
        XCTAssertNil(afterHint)
        await tokens.store(parent, token: 13, head: "h2"); await tokens.invalidateAll()
        let afterReconnect = await tokens.fresh(parent)
        XCTAssertNil(afterReconnect)
    }

    func testAGenerationGuardRefusesADecisionMadeBeforeAnInvalidationEvenIfAFreshCaptureLandsLater() async {
        let tokens = AppDataSourceTokens()
        await tokens.store(parent, token: 12, head: "h1")
        let witness = await tokens.witness(parent)
        XCTAssertEqual(witness?.token, 12)
        let current = await tokens.stillCurrent(parent, generation: witness!.generation)
        XCTAssertTrue(current)
        await tokens.invalidate(parent)                        // a hint arrives while the command is still deciding
        await tokens.store(parent, token: 13, head: "h2")      // and a newer capture lands before the send
        let stale = await tokens.stillCurrent(parent, generation: witness!.generation)
        XCTAssertFalse(stale, "the decision was made under an older generation: hold and decide again")
        let again = await tokens.witness(parent)
        XCTAssertEqual(again?.token, 13); XCTAssertNotEqual(again?.generation, witness?.generation)
    }

    private final class Mono: @unchecked Sendable {
        private let lock = NSLock(); private var t: TimeInterval = 1000
        var value: TimeInterval { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    func testALeaseExpiresOnTheMonotonicClockAndAColdLaunchHasNoLease() async {
        let clock = Mono()
        let tokens = AppDataSourceTokens(ttl: 30, clock: { clock.value })
        await tokens.store(parent, token: 12, head: "h1")
        let witness = await tokens.witness(parent)
        XCTAssertEqual(witness?.token, 12)
        clock.advance(29)
        let early = await tokens.fresh(parent)
        XCTAssertEqual(early, 12, "inside the lease")
        clock.advance(2)
        let late = await tokens.fresh(parent), lateWitness = await tokens.witness(parent), lateCurrent = await tokens.stillCurrent(parent, generation: witness!.generation)
        XCTAssertNil(late); XCTAssertNil(lateWitness); XCTAssertFalse(lateCurrent, "an expired lease is never current, even with no invalidation")
        // A new process starts with nothing: process memory only, nothing derived before the launch is trusted.
        let cold = AppDataSourceTokens(ttl: 30, clock: { clock.value })
        let coldToken = await cold.fresh(parent)
        XCTAssertNil(coldToken)
        await cold.store(parent, token: 13, head: "h2")
        let renewed = await cold.fresh(parent)
        XCTAssertEqual(renewed, 13)
    }
}
