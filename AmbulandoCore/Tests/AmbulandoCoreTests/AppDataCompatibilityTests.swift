import Foundation
import XCTest
@testable import AmbulandoCore

/// The explicit (read profile, storage manifest) matrix. Draft pairs exist only as injected fixtures; nothing here activates a workspace.
final class AppDataCompatibilityTests: XCTestCase {
    typealias H = AppDataHarness
    override func setUp() { AppDataCompatibility.resetInjected() }
    override func tearDown() { AppDataCompatibility.resetInjected() }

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
}
