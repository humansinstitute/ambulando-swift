import XCTest
@testable import AmbulandoCore

/// The owner-session pieces the Mac app runs (`MacAgentDefinitions`): persisted local decisions, the once-only consent
/// enable and the owner's offer of this machine. Everything is in memory or in a per-test defaults suite.
final class AgentOwnerSessionTests: XCTestCase {
    let c = RoutineTriggerConsentTests()
    var owner: String { c.owner }
    var delegate: String { c.delegate }
    let scope = "https://nstack.example.invalid|2e5caefd-dd65-45d2-b747-ee874e8e5fc9"

    func grant(_ grantee: String) -> AgentGrant {
        AgentGrant(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: owner, creatorActorId: owner, createdAt: "t"),
                   granteeId: grantee, canRead: true, canWrite: true)
    }

    final class Schedule: @unchecked Sendable {
        let lock = NSLock()
        var on = false, enables = 0, fail = false
        func candidate(_ assignment: RoutineTriggerConsent.Assignment) -> AgentConsentCandidate {
            AgentConsentCandidate(assignment: assignment, enabled: { self.lock.withLock { self.on } }, enable: {
                try self.lock.withLock {
                    if self.fail { throw FreshCoreError("schedule_unavailable") }
                    self.enables += 1
                    self.on = true
                }
            })
        }
    }

    /// Per-test defaults suite, removed at teardown: the app's own defaults are never read or written.
    func isolatedDefaults() -> UserDefaults {
        let name = "agents-owner-session-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    func testAVerifiedConsentEnablesTheAssignmentOnceAcrossRestarts() async throws {
        let defaults = isolatedDefaults()
        let consent = try c.consent(by: delegate)
        let assignment = RoutineTriggerConsent.Assignment(current: true, pins: c.pins, editionAuthorActorId: owner)
        let schedule = Schedule()
        var outcome = await AgentOwnerConsents.apply([consent, try c.consent(by: delegate, n: 2)], candidates: [schedule.candidate(assignment)],
                                                     ownerActorId: owner, grants: [grant(delegate)], members: [owner, delegate],
                                                     ledger: AgentDefaultsLedger(defaults), scope: scope)
        XCTAssertEqual(outcome[c.pins.decisionId], .enabled)
        XCTAssertEqual(schedule.enables, 1, "equal consents act once")
        // The owner stops it locally; a later pass (here after a restart, a fresh ledger over the same defaults) never re-enables it.
        schedule.on = false
        outcome = await AgentOwnerConsents.apply([consent], candidates: [schedule.candidate(assignment)], ownerActorId: owner,
                                                 grants: [grant(delegate)], members: [owner, delegate],
                                                 ledger: AgentDefaultsLedger(defaults), scope: scope)
        XCTAssertEqual(outcome[c.pins.decisionId], .alreadyActed)
        XCTAssertEqual(schedule.enables, 1)
        XCTAssertFalse(schedule.on)
    }

    func testConsentWithoutLiveAuthorityOrOnItsAuthorsOwnEditionDoesNothing() async throws {
        let consent = try c.consent(by: delegate)
        let mine = RoutineTriggerConsent.Assignment(current: true, pins: c.pins, editionAuthorActorId: delegate)
        let reviewed = RoutineTriggerConsent.Assignment(current: true, pins: c.pins, editionAuthorActorId: owner)
        let cases: [(RoutineTriggerConsent.Assignment, [AgentGrant], Set<String>?, String)] = [
            (mine, [grant(delegate)], [owner, delegate], "a delegate never activates its own edition"),
            (reviewed, [grant(delegate)], [owner], "a removed member keeps no delegation"),
            (reviewed, [grant(delegate)], nil, "no member list: fail closed"),
            (reviewed, [], [owner, delegate], "no owner grant"),
            (RoutineTriggerConsent.Assignment(current: false, pins: c.pins, editionAuthorActorId: owner), [grant(delegate)], [owner, delegate],
             "not the current assignment"),
        ]
        for (assignment, grants, members, name) in cases {
            let schedule = Schedule(), ledger = AgentMemoryLedger()
            let outcome = await AgentOwnerConsents.apply([consent], candidates: [schedule.candidate(assignment)], ownerActorId: owner,
                                                         grants: grants, members: members, ledger: ledger, scope: scope)
            XCTAssertEqual(outcome[c.pins.decisionId], .noConsent, name)
            XCTAssertEqual(schedule.enables, 0, name)
            XCTAssertFalse(ledger.acted(AgentOwnerConsents.key(scope: scope, decisionId: c.pins.decisionId)), name)
        }
    }

    func testAFailedEnableStaysPendingAndAnAlreadyRunningScheduleIsOnlyRecorded() async throws {
        let consent = try c.consent(by: owner)
        let assignment = RoutineTriggerConsent.Assignment(current: true, pins: c.pins, editionAuthorActorId: owner)
        let schedule = Schedule(), ledger = AgentMemoryLedger()
        schedule.fail = true
        var outcome = await AgentOwnerConsents.apply([consent], candidates: [schedule.candidate(assignment)], ownerActorId: owner,
                                                     grants: [], members: [owner], ledger: ledger, scope: scope)
        XCTAssertEqual(outcome[c.pins.decisionId], .failed)
        schedule.fail = false
        outcome = await AgentOwnerConsents.apply([consent], candidates: [schedule.candidate(assignment)], ownerActorId: owner,
                                                 grants: [], members: [owner], ledger: ledger, scope: scope)
        XCTAssertEqual(outcome[c.pins.decisionId], .enabled, "retried on the next pass")

        let running = Schedule(), fresh = AgentMemoryLedger()
        running.on = true
        outcome = await AgentOwnerConsents.apply([consent], candidates: [running.candidate(assignment)], ownerActorId: owner,
                                                 grants: [], members: [owner], ledger: fresh, scope: scope)
        XCTAssertEqual(outcome[c.pins.decisionId], .alreadyEnabled)
        XCTAssertEqual(running.enables, 0)
        XCTAssertTrue(fresh.acted(AgentOwnerConsents.key(scope: scope, decisionId: c.pins.decisionId)))
    }

    func testLocalDecisionsPersistPerScopeAndEdition() async throws {
        let defaults = isolatedDefaults()
        let edition = try AgentDefinitionsTests().row(1)
        final class Asked: @unchecked Sendable { var count = 0 }
        let asked = Asked()
        let approval = AgentLedgerApproval(ledger: AgentDefaultsLedger(defaults), scope: scope) { _, _ in asked.count += 1 }
        let first = await approval.decision(for: edition, current: nil)
        XCTAssertNil(first)
        XCTAssertEqual(asked.count, 1)
        AgentDefaultsLedger(defaults).setDecision(AgentLedgerApproval.key(scope: scope, editionId: edition.id), approve: false)
        let restarted = AgentLedgerApproval(ledger: AgentDefaultsLedger(defaults), scope: scope) { _, _ in asked.count += 1 }
        let second = await restarted.decision(for: edition, current: nil)
        XCTAssertEqual(second, false)
        XCTAssertEqual(asked.count, 1, "a decided edition is never offered again")
        let elsewhere = AgentLedgerApproval(ledger: AgentDefaultsLedger(defaults), scope: scope + "x") { _, _ in }
        let other = await elsewhere.decision(for: edition, current: nil)
        XCTAssertNil(other, "decisions are scoped to one workspace")
    }
}
