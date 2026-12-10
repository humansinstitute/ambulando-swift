import Foundation
import XCTest
@testable import AmbulandoCore

final class AddWorkspaceTests: XCTestCase {
    private func problem(_ error: Error, _ stage: AddWorkspaceStage, workspace: String? = "Acme") -> AddWorkspaceProblem {
        AddWorkspaceErrors.problem(for: error, stage: stage, server: "acme.example", workspace: workspace, account: "…ab12")
    }

    func testAccessErrorsAreOperationSpecific() {
        let forbidden = FreshCoreError("forbidden", status: 403)
        let create = problem(forbidden, .create)
        XCTAssertEqual(create.kind, .createRefused)
        XCTAssertEqual(create.title, "Only this NStack's admin can create workspaces")
        XCTAssertEqual(problem(forbidden, .review).kind, .notOwner)
        XCTAssertEqual(problem(forbidden, .approve).kind, .notOwner)
        XCTAssertTrue(problem(forbidden, .approve).detail.contains("…ab12"))
        // The same 403 while listing or opening is an access problem, never "only the owner can approve".
        let list = problem(forbidden, .list)
        XCTAssertEqual(list.kind, .noAccess)
        XCTAssertFalse(list.title.contains("create"))
        XCTAssertFalse(list.title.lowercased().contains("owner"))
        XCTAssertEqual(problem(forbidden, .open).kind, .noAccess)
        XCTAssertEqual(problem(TowerError.http(status: 403, code: nil, stage: nil), .select).kind, .noAccess)
        XCTAssertEqual(problem(FreshCoreError("gone", status: 404), .select).kind, .notAvailable)
    }

    func testIdentityInterruptionAndCapabilityErrors() {
        XCTAssertEqual(problem(AddWorkspaceError.serverIdentityDiffers("acme.example"), .reach).kind, .serverIdentityDiffers)
        XCTAssertTrue(problem(AddWorkspaceError.serverIdentityDiffers("acme.example"), .reach).detail.contains("Don't continue unless you expected"))
        XCTAssertEqual(problem(IdentityError.locked, .list).kind, .interrupted)
        XCTAssertEqual(problem(FreshCoreError("identity_changed"), .select).kind, .interrupted)
        XCTAssertEqual(problem(FreshCoreError("required_core_capability_unavailable"), .review).kind, .unsupportedServer)
        XCTAssertEqual(problem(FreshCoreError("application_update_required"), .select).kind, .needsNewerApp)
        XCTAssertEqual(problem(AddWorkspaceError.noSupportedRoute, .code).kind, .noRoute)
        XCTAssertEqual(problem(URLError(.cannotConnectToHost), .reach).kind, .unreachable)
        let other = problem(FreshCoreError("some_new_code"), .approve)
        XCTAssertEqual(other.kind, .other)
        XCTAssertEqual(other.title, "Setup didn't finish")
        XCTAssertTrue(other.technical.contains("some_new_code"))
        XCTAssertFalse(other.title.contains("some_new_code"))
    }

    func testVocabularyAvoidsRetiredTerms() {
        let samples: [Error] = [FreshCoreError("forbidden", status: 403), IdentityError.locked, AddWorkspaceError.unsupportedServer,
                                URLError(.timedOut), FreshCoreError("zzz"), TowerError.descriptor("x"), AddWorkspaceError.serverIdentityDiffers("acme.example")]
        for stage in [AddWorkspaceStage.reach, .list, .select, .review, .approve, .open, .create] {
            for error in samples {
                let value = problem(error, stage)
                for text in [value.title, value.detail] {
                    for retired in ["Tower", "backend", "instance", "app workspace", "Fresh-core", "schema"] {
                        XCTAssertFalse(text.contains(retired), "\(retired) in \(text)")
                    }
                }
            }
        }
    }

    func testChipFollowsVerifiedInstallationAndOwnership() throws {
        let schema = try CoreApplicationSchema.bundled()
        let none = CoreInstallationStatus(version: 0, sha256: nil)
        let ready = CoreInstallationStatus(version: schema.version, sha256: schema.sha256)
        // The released 60-table manifest is a declared base for the next profile; an unknown base is not.
        let old = CoreInstallationStatus(version: 1, sha256: "3c4629a17273f92b199f5657d9b081dbd5bc59ecfc405093fab2daf2bbd01113")
        let upgraded = CoreInstallationStatus(version: 2, sha256: "fedf80bf8452b7030cd300a6881eddba56baf7cbe73f23955b7a1dc22ff7238a")
        let unknown = CoreInstallationStatus(version: 1, sha256: String(repeating: "a", count: 64))
        let newer = CoreInstallationStatus(version: 3, sha256: String(repeating: "b", count: 64))
        XCTAssertEqual(AddWorkspaceChip.chip(status: none, schema: schema, isOwner: true), .needsSetup)
        XCTAssertEqual(AddWorkspaceChip.chip(status: none, schema: schema, isOwner: false), .ownerMustSetUp)
        XCTAssertEqual(AddWorkspaceChip.chip(status: ready, schema: schema, isOwner: false), .ready)
        XCTAssertEqual(AddWorkspaceChip.chip(status: old, schema: schema, isOwner: true), .updateNeeded)
        XCTAssertEqual(AddWorkspaceChip.chip(status: old, schema: schema, isOwner: false), .ownerMustUpdate)
        XCTAssertEqual(AddWorkspaceChip.chip(status: newer, schema: schema, isOwner: true), .needsNewerApp)
        XCTAssertEqual(AddWorkspaceChip.chip(status: upgraded, schema: schema, isOwner: false), .ready)
        XCTAssertEqual(AddWorkspaceChip.chip(status: unknown, schema: schema, isOwner: true), .needsNewerApp, "an unknown base is never offered for approval")
        XCTAssertTrue(newer.isNewer(than: schema)); XCTAssertFalse(unknown.isNewer(than: schema)); XCTAssertFalse(old.isNewer(than: schema))
        XCTAssertTrue(upgraded.isCurrent(for: schema)); XCTAssertTrue(ready.isCurrent(for: schema)); XCTAssertFalse(old.isCurrent(for: schema))
        XCTAssertEqual(AddWorkspaceChip.ready.label, "Ready")
    }

    func testReviewCopyIsPlainLanguageWithBoundedFacts() throws {
        let schema = try CoreApplicationSchema.bundled()
        let origin = try TowerOrigin("https://acme.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Acme", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let manifest: CoreJSON = .object(["version": .integer(1), "app_slug": .string("t"), "verbs": .object(["ambulando.read": .object([:]), "ambulando.write": .object([:])]), "tables": .object([:])])
        let expected = CoreInstallationStatus(version: 0, sha256: nil)
        let changes: CoreJSON = .array([.object(["table": .string("tasks")]), .object(["table": .string("docs")]), .object(["table": .string("channels")]), .object(["table": .string("weird")])])
        let review = CoreInstallationReview(boundary: boundary, serviceNpub: TestKeys.npub, manifest: manifest, sha256: "0", version: 1, expected: expected,
                                            changes: changes, approvalBody: Data())
        XCTAssertEqual(AddWorkspaceCopy.changes(review), "Adds: Channels, Tasks, Documents. Existing data stays in place.")
        XCTAssertEqual(AddWorkspaceCopy.permissions(review), "Ambulando will be able to read the content you can access and create and change content where you have permission.")
        let manage = CoreInstallationReview(boundary: boundary, serviceNpub: TestKeys.npub, manifest: .object(["version": .integer(1), "verbs": .object(["ambulando.read": .object([:]), "ambulando.manage": .object([:])])]),
                                            sha256: "0", version: 1, expected: expected, changes: .array([]), approvalBody: Data())
        XCTAssertTrue(AddWorkspaceCopy.permissions(manage).hasSuffix("Other permissions are listed in Technical details."))
        XCTAssertEqual(AddWorkspaceCopy.changes(manage), "No additional changes requested.")
        _ = schema
    }

    func testServerNamesAndShortIds() {
        XCTAssertEqual(AddWorkspaceCopy.serverName(origin: "https://acme.example"), "acme.example")
        let fips = "http://npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqsabcdef.fips:8080"
        let short = AddWorkspaceCopy.serverName(origin: fips)
        XCTAssertTrue(short.hasPrefix("npub1qqqqqqq…") && short.hasSuffix("abcdef.fips"), short)
        XCTAssertEqual(AddWorkspaceCopy.shortId("npub1abcdefghijklmnop"), "…klmnop")
    }

    func testPathIsChosenFromVerifiedCapabilities() {
        XCTAssertEqual(AddWorkspacePath.choose(capabilities: ["workspaces.core.v1"]), .core)
        XCTAssertEqual(AddWorkspacePath.choose(capabilities: ["workspaces.core.v1", "flightdeck.pg"]), .legacy)
        XCTAssertEqual(AddWorkspacePath.choose(capabilities: ["flightdeck.pg"]), .legacy)
        XCTAssertEqual(AddWorkspacePath.choose(capabilities: []), .legacy)
    }

    func testDraftIsAccountScopedAndRoundTrips() throws {
        let draft = AddWorkspaceDraft(account: "npub1a", code: "nstack:instance:v1:x", mode: "fips", workspaceId: "w", workspaceName: "Acme")
        let text = try draft.encoded()
        XCTAssertEqual(AddWorkspaceDraft.decode(text, account: "npub1a"), draft)
        XCTAssertNil(AddWorkspaceDraft.decode(text, account: "npub1b"))
        XCTAssertNotEqual(AddWorkspaceDraft.key(account: "npub1a"), AddWorkspaceDraft.key(account: "npub1b"))
        XCTAssertNil(AddWorkspaceDraft.decode("not json", account: "npub1a"))
    }

    func testRouteSupportIsHTTPSOnlyOffMac() {
        #if os(macOS) || os(iOS)
        XCTAssertEqual(AddWorkspaceRoutes.supported(["fips", "https"]), ["fips", "https"])
        #else
        XCTAssertEqual(AddWorkspaceRoutes.supported(["fips", "https"]), ["https"])
        #endif
        XCTAssertEqual(AddWorkspaceRoutes.label("fips"), "FIPS")
    }

    #if os(macOS)
    func testFipsReportUsesOnlyObservableFactsAndStatesTheGap() throws {
        let origin = try TowerOrigin("https://acme.example")
        let none = MacFipsReport.Interfaces(names: [], failure: nil)
        let text = MacFipsReport.make(origin: origin, approved: true, stage: "reaching the NStack", error: MacFipsError.interfaceUnavailable,
                                      build: "0.1.0 (204)", interfaces: none, now: Date(timeIntervalSince1970: 0), osVersion: "macOS test")
        XCTAssertTrue(text.contains("Installed build: 0.1.0 (204)"))
        XCTAssertTrue(text.contains("Endpoint approved for this unlocked session: yes"))
        XCTAssertTrue(text.contains("Mesh interface: none found"))
        XCTAssertTrue(text.contains("MacFipsError Start the installed FIPS daemon"))
        XCTAssertTrue(text.contains("Fallback: none"))
        XCTAssertTrue(text.contains("Not available to Ambulando: FIPS daemon status"))
        XCTAssertTrue(text.contains("1970-01-01T00:00:00Z"))
        let two = MacFipsReport.make(origin: origin, approved: false, stage: "x", error: nil, build: "b",
                                     interfaces: .init(names: ["utun4 (index 14)", "utun5 (index 15)"], failure: nil))
        XCTAssertTrue(two.contains("ambiguous, 2 candidates"))
        XCTAssertTrue(two.contains("approved for this unlocked session: no"))
        XCTAssertFalse(text.lowercased().contains("nsec"))
    }

    func testTransportReportsGrantStateAndLiveInterfaceProbeDoesNotThrow() throws {
        let transport = MacFipsTransport()
        let origin = try TowerOrigin("https://acme.example")
        XCTAssertFalse(transport.isApproved(origin))
        _ = MacFipsReport.interfaces()   // reads the real system interface list
    }
    #endif
}
