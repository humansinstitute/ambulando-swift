import Foundation
import XCTest
@testable import AmbulandoCore

/// The NStack Schema screen's model: where the installed manifest sits in this build's reviewed chain, what is pending, and when the
/// on-load notice asks again.
final class NStackSchemaTests: XCTestCase {
    let inbox = try! TypedInboxPackage.bundled()
    let cos = try! TypedChiefOfStaffPackage.bundled()
    let v2 = TypedInboxInstallBase(version: 2, sha256: TypedInboxPackage.reviewedVersion2BaseSha256)
    let v3 = TypedInboxInstallBase(version: 3, sha256: TypedInboxPackage.reviewedVersion3Sha256)
    let v4 = TypedInboxInstallBase(version: 4, sha256: TypedChiefOfStaffPackage.reviewedVersion4Sha256)
    let v5 = TypedInboxInstallBase(version: 5, sha256: TypedChiefOfStaffPackage.reviewedVersion5Sha256)

    func snapshot(_ installed: NStackSchemaInstalled, canApprove: Bool = true) -> NStackSchemaSnapshot {
        NStackSchemaCatalog.snapshot(installed: installed, inbox: inbox, chiefOfStaff: cos, canApprove: canApprove)
    }

    func testChainIsBaseThenInboxV3ThenChiefOfStaffV4ThenV5() {
        let s = snapshot(.installed(v2))
        XCTAssertEqual(s.entries.map(\.version), [2, 3, 4, 5])
        XCTAssertEqual(s.entries.map(\.kind), [.inbox, .inbox, .chiefOfStaff, .chiefOfStaff])
        XCTAssertEqual(s.entries[3].baseSha256, v4.sha256, "version 5 extends exactly version 4")
        XCTAssertEqual(s.entries[1].sha256, v3.sha256)
        XCTAssertEqual(s.entries[2].sha256, v4.sha256)
        XCTAssertEqual(s.entries[3].sha256, v5.sha256)
    }

    func testOnV2OnlyInboxV3IsPendingAndV4WaitsOnIt() {
        let s = snapshot(.installed(v2))
        XCTAssertNil(s.problem)
        XCTAssertEqual(s.entries.map(\.status), [.applied, .pending, .waiting(onVersion: 3), .waiting(onVersion: 3)])
        XCTAssertEqual(s.pending.map(\.version), [3])
        XCTAssertEqual(s.awaiting.map(\.version), [3, 4, 5])
    }

    func testOnV3ChiefOfStaffV4IsPendingWithItsReviewSummary() {
        let s = snapshot(.installed(v3))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .pending, .waiting(onVersion: 4)])
        let summary = try! XCTUnwrap(s.pending.first?.summary)
        XCTAssertEqual(summary.sha256, v4.sha256)
        XCTAssertEqual(summary.baseSha256, v3.sha256)
        XCTAssertFalse(summary.addedTables.isEmpty)
    }

    func testOnV4ChiefOfStaffV5IsPendingAndOwnerOnlyColumnsAreSummarised() {
        let s = snapshot(.installed(v4))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .applied, .pending])
        XCTAssertEqual(s.pending.map(\.version), [5])
        let summary = try! XCTUnwrap(s.pending.first?.summary)
        XCTAssertEqual(summary.sha256, v5.sha256)
        XCTAssertEqual(summary.baseSha256, v4.sha256)
        XCTAssertEqual(s.pending.first?.title, "Chief of Staff topic index tables (version 5)")
    }

    func testOnV5EverythingIsAppliedAndNothingIsPending() {
        let s = snapshot(.installed(v5))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .applied, .applied])
        XCTAssertTrue(s.pending.isEmpty)
        XCTAssertTrue(s.awaiting.isEmpty)
    }

    func testUnknownBaseFailsClosedAndNothingIsOfferedOrClaimedApplied() {
        // Right version number, wrong digest: not the reviewed base.
        let s = snapshot(.installed(TypedInboxInstallBase(version: 3, sha256: String(repeating: "0", count: 64))))
        XCTAssertEqual(s.problem, .unsupported(version: 3, sha256: String(repeating: "0", count: 64)))
        XCTAssertEqual(s.problem?.reasonCode, "unsupported_v3")
        XCTAssertTrue(s.entries.allSatisfy { $0.status == .unknown })
        XCTAssertTrue(s.pending.isEmpty)
        XCTAssertTrue(snapshot(.installed(TypedInboxInstallBase(version: 6, sha256: "ab"))).pending.isEmpty)
    }

    func testNotInstalledAndUnavailableAreVisibleWithReasonCodes() {
        XCTAssertEqual(snapshot(.notInstalled).problem?.reasonCode, "not_installed")
        let unavailable = snapshot(.unavailable("http_503"))
        XCTAssertEqual(unavailable.problem, .unavailable(code: "http_503"))
        XCTAssertEqual(unavailable.problem?.reasonCode, "http_503")
        XCTAssertTrue(unavailable.pending.isEmpty)
    }

    func testWithoutChiefOfStaffPackageOnlyTheInboxChainIsShown() {
        let s = NStackSchemaCatalog.snapshot(installed: .installed(v3), inbox: inbox, chiefOfStaff: nil, canApprove: false)
        XCTAssertEqual(s.entries.map(\.version), [2, 3])
        XCTAssertFalse(s.canApprove)
    }

    func testReminderPromptsOnceThenSnoozesAndAsksAgainForNewOrAgedSchemas() {
        let pendingV3 = snapshot(.installed(v2)).pending
        let pendingV4 = snapshot(.installed(v3)).pending
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(NStackSchemaReminder.shouldPrompt(pending: [], remembered: nil, now: now))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: nil, now: now))
        let remembered = NStackSchemaReminder.remember(pending: pendingV3, now: now)
        XCTAssertFalse(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(3600)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(NStackSchemaReminder.snooze + 1)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV4, remembered: remembered, now: now.addingTimeInterval(60)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: "garbage", now: now))
        // A clock set back after the answer must not silence the notice forever.
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(-3 * NStackSchemaReminder.snooze)))
    }
}
