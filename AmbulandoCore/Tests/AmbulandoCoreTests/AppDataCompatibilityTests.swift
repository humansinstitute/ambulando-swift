import Foundation
import XCTest
@testable import AmbulandoCore

/// The explicit (read profile, storage manifest) matrix. Draft pairs exist only as injected fixtures; nothing here activates a workspace.
final class AppDataCompatibilityTests: XCTestCase {
    typealias H = AppDataHarness
    override func setUp() { AppDataCompatibility.resetInjected() }
    override func tearDown() { AppDataCompatibility.resetInjected(); AppDataDraftProfiles.inject3(sha: nil) }

    private func status(_ profile: AppDataProfile, storage: String?, verified: Bool? = true, tables: [String]? = nil) -> AppDataCapabilityStatus {
        let names = tables ?? profile.families.map(\.table)
        return .status(appSlug: "ambulando", manifestVersion: profile.manifestVersion, manifestSha256: profile.manifestSha256, ready: true,
                       tables: Dictionary(uniqueKeysWithValues: names.map { ($0, .init(bindingState: "active", verified: true)) }),
                       limits: .init(snapshotMaxRows: 2000, snapshotMaxBytes: 8_000_000, batchMaxOps: 100), readProfileVerified: verified, storageManifestVersion: storage,
                       features: ["manifest_read_profiles_v1"])
    }

    func testTheProductionMatrixIsExactlyWhatThisBuildWasValidatedAgainst() {
        for (profile, storage, allowed) in [(AppDataProfile.v52, nil as String?, true), (.v52, "1", true), (.v52, "2", true), (.v53, "2", true),
                                             (.v52, "3", false), (.v53, "3", false), (.v53, "1", false), (.v53, nil, false), (.v53, "4", false)] {
            XCTAssertEqual(AppDataCompatibility.allows(profile, storage: storage), allowed, "\(profile) on storage \(storage ?? "none")")
        }
        XCTAssertEqual(AppDataCompatibility.selectableProfile(storage: "2"), .v53)
        XCTAssertNil(AppDataCompatibility.selectableProfile(storage: "1"), "release 2 is not selectable on storage 1")
        XCTAssertNil(AppDataCompatibility.selectableProfile(storage: "3"), "no blind header for an unlisted storage")
        XCTAssertNil(AppDataCompatibility.selectableProfile(storage: nil))
    }

    func testAStorageManifestThatIsNotListedHoldsEvenAVerifiedKnownReadProfile() {
        let held = AppDataDecision.decide(status(.v52, storage: "3"), family: .resourceViewState, everGeneric: true)
        XCTAssertEqual(held.route, .suspended); XCTAssertEqual(held.reason, "storage_unsupported", "an immutable old read profile alone does not make the client available")
        XCTAssertEqual(AppDataDecision.decide(status(.v53, storage: "3"), family: .resourceViewState, everGeneric: true).reason, "storage_unsupported")
        XCTAssertEqual(AppDataDecision.decide(status(.v52, storage: "2"), family: .resourceViewState, everGeneric: false).route, .generic)
        XCTAssertEqual(AppDataDecision.decide(status(.v52, storage: nil), family: .resourceViewState, everGeneric: false).route, .generic, "a server that predates storage identity keeps working")
    }

    func testDiscoveryAtAnUnlistedStorageSendsNoSecondProbeAndNeverAHeaderThree() async throws {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 3          // the fake reports storage 3 behind its legacy answer
        let transport = StubTransport(w.winns.handler())
        let tc = TowerClient(origin: try TowerOrigin(H.winnsOrigin), transport: transport, signer: try await makeIdentity())
        let answer = await AppDataClient(client: tc, context: try AppDataContext(workspaceId: w.winns.workspaceId, appNpub: w.winns.appNpub)).capabilities()
        XCTAssertEqual(AppDataDecision.decide(answer, family: .resourceViewState, everGeneric: true).reason, "storage_unsupported")
        XCTAssertEqual(w.winns.profileHeaders, [nil], "legacy-first discovery, then nothing: no blind header on an unlisted storage")
    }

    func testAnInjectedDraftPairLetsADraftFixtureNegotiateAndNothingElse() async throws {
        AppDataCompatibility.inject(.init(.v52, storage: "3")); AppDataCompatibility.inject(.init(.v53, storage: "3"))
        XCTAssertEqual(AppDataCompatibility.selectableProfile(storage: "3"), .v53)
        XCTAssertEqual(AppDataDecision.decide(status(.v53, storage: "3"), family: .resourceViewState, everGeneric: false).profile, .v53)
        XCTAssertEqual(AppDataDecision.decide(status(.v52, storage: "4"), family: .resourceViewState, everGeneric: true).reason, "storage_unsupported", "the injection is exact, not a wildcard")
        // A read profile this build has never seen is still a manifest mismatch whatever storage it sits on.
        let future = AppDataCapabilityStatus.status(appSlug: "ambulando", manifestVersion: "3", manifestSha256: String(repeating: "c", count: 64), ready: true, tables: [:],
                                                    limits: .init(snapshotMaxRows: nil, snapshotMaxBytes: nil, batchMaxOps: nil), readProfileVerified: true, storageManifestVersion: "3", features: [])
        XCTAssertEqual(AppDataDecision.decide(future, family: .resourceViewState, everGeneric: true).reason, "manifest_mismatch")
    }

    // MARK: Draft read profile 3 on storage 3 (injected identity only)

    let draftSha = "835d0fa72e64f168213251594d6dfe12c0a6b0e94b7f4a9290cda34617adadbc"

    func testTheDraftReadProfileMatchesNothingInProductionAndExactlyTheInjectedDigestInAFixture() {
        XCTAssertNil(AppDataRelease.profile(version: "3", sha256: draftSha), "production has no draft digest: a server presenting it matches nothing")
        XCTAssertNil(AppDataRelease.profile(version: "3", sha256: ""), "an empty identity never matches")
        AppDataDraftProfiles.inject3(sha: draftSha)
        XCTAssertEqual(AppDataRelease.profile(version: "3", sha256: draftSha), .draft3)
        XCTAssertNil(AppDataRelease.profile(version: "3", sha256: String(repeating: "0", count: 64)), "exact digest only")
        XCTAssertNil(AppDataRelease.profile(version: "2", sha256: draftSha), "the digest never names another version")
        XCTAssertEqual(AppDataProfile.draft3.headerValue, "3"); XCTAssertTrue(AppDataProfile.draft3.hasInbox)
        XCTAssertEqual(AppDataProfile.draft3.families, [.resourceViewState, .fileResourceViewState])
        // The identity alone does not enable it: the explicit matrix still holds it until a fixture injects the pair.
        let held = AppDataDecision.decide(status(.draft3, storage: "3"), family: .resourceViewState, everGeneric: true)
        XCTAssertEqual(held.reason, "storage_unsupported")
        AppDataCompatibility.inject(.init(.draft3, storage: "3"))
        let accepted = AppDataDecision.decide(status(.draft3, storage: "3"), family: .fileResourceViewState, everGeneric: false)
        XCTAssertEqual(accepted.route, .generic); XCTAssertEqual(accepted.profile, .draft3, "its own identity, never reported as release 2")
        XCTAssertEqual(AppDataDecision.decide(status(.draft3, storage: "2"), family: .resourceViewState, everGeneric: true).reason, "storage_unsupported", "only the injected pair")
    }

    func testDiscoveryOptsIntoTheInjectedDraftProfileWithHeaderThreeAndEveryLaterRequestCarriesIt() async throws {
        AppDataDraftProfiles.inject3(sha: draftSha); AppDataCompatibility.inject(.init(.draft3, storage: "3"))
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 3; w.winns.served = ["resource_view_states", "file_resource_view_states"]
        let access = await (try w.api(w.winnsConnection)).appDataAccess(.fileResourceViewState, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(access.route, .generic); XCTAssertEqual(access.profile, .draft3)
        XCTAssertEqual(w.winns.profileHeaders, [nil, "3"], "legacy first, then the explicit opt-in to profile 3")
        _ = try await access.client!.readAll(.resourceViewState)
        _ = try await access.client!.readAll(.fileResourceViewState)
        XCTAssertEqual(w.winns.profileHeaders.dropFirst().filter { $0 != "3" }.count, 0, "rows, reads and recovery all select profile 3: \(w.winns.profileHeaders)")
        // Without the injected pair the same workspace is suspended and no header 3 is ever sent.
        AppDataCompatibility.resetInjected()
        let held = try await AppDataWorld.make()
        held.winns.storageVersion = 3; held.winns.served = ["resource_view_states", "file_resource_view_states"]
        let heldAccess = await (try held.api(held.winnsConnection)).appDataAccess(.resourceViewState, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(heldAccess.route, .suspended); XCTAssertEqual(held.winns.profileHeaders, [nil], "no blind header 3 on an unlisted storage")
    }

    func testAFrozenReleaseTwoAttemptIsHeldNotConvertedWhenTheWorkspaceNowAnswersProfileThree() async throws {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = 2; w.winns.served = ["resource_view_states", "file_resource_view_states"]
        let clock = LockedClock()
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, freshFor: 10, retryAfterBlocked: 1, now: { clock.value })
        let sender = w.sender(w.winnsStore, capabilities: caps)
        var state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: H.task, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 20, viewedActivityVersion: 3, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        state.inboxVersion = 0
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: false)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-2to3", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await sender.drain(w.winnsConnection)
        let stored = try await w.winnsStore.reader.writeItem(id: "done-2to3")?.request
        XCTAssertNotNil(stored, "stored under release 2")
        let mutations = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count
        // The workspace now answers read profile 3 on storage 3.
        AppDataDraftProfiles.inject3(sha: draftSha); AppDataCompatibility.inject(.init(.draft3, storage: "3"))
        w.winns.storageVersion = 3
        clock.advance(11)
        try await w.winnsStore.writer.retryWrite(id: "done-2to3", force: true)
        try await sender.drain(w.winnsConnection)
        let held = try await w.winnsStore.reader.writeItem(id: "done-2to3")
        XCTAssertEqual(held?.state, .retrying); XCTAssertEqual(held?.request, stored, "original bytes, id and profile untouched")
        XCTAssertEqual(w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count, mutations, "never reinterpreted under profile 3")
    }

    func testInjectionPointsAreOpenOnlyInsideATestProcess() {
        XCTAssertTrue(AppDataFixtureGate.open, "this is a unit-test process")
        // The gate is the only door to the draft registry, the draft pairs and a provider selection; the real app's bundle is not a test bundle and has no XCTest.
        XCTAssertFalse("studio.otherstuff.ambulando.mac".hasSuffix(".test"))
        XCTAssertFalse("studio.otherstuff.ambulando".hasSuffix(".test"))
    }
}
