import Foundation
import XCTest
@testable import AmbulandoCore

/// Pete's live workspace on build 222: Tower's real `capabilities` answer (the version is a JSON string) over the real workspace and
/// application identifiers must resolve `needsApproval` through the same client and path allowlist the app uses.
final class TypedChiefOfStaffLiveShapeTests: XCTestCase {
    static let ws = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    static let app = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
    static let live = """
    {"contract":"app-data-v5","app_slug":"ambulando","storage_manifest_version":"3","storage_manifest_sha256":"45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab","ready":true,
     "tables":[{"name":"resource_view_states","binding":{"state":"active","verified":true}}]}
    """

    struct Replay: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            XCTAssertEqual(request.url?.path, "/api/v5/workspaces/\(TypedChiefOfStaffLiveShapeTests.ws)/apps/\(TypedChiefOfStaffLiveShapeTests.app)/capabilities")
            return (Data(TypedChiefOfStaffLiveShapeTests.live.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }

    func testLiveCapabilitiesResolveNeedsApprovalThroughTheRealClient() async throws {
        let package = try TypedChiefOfStaffPackage.bundled()
        let identity = try await makeIdentity()
        let client = TowerClient(origin: try TowerOrigin("https://nstack.example"), transport: Replay(), signer: identity)
        let state = try await TypedChiefOfStaffInstaller(client: client, workspaceId: Self.ws, appNpub: Self.app, package: package).state()
        XCTAssertEqual(state, .needsApproval(package.profiles[0]))
    }
}

/// The settings row always has a visible state, for the owner and for everyone else.
final class TypedChiefOfStaffRowTests: XCTestCase {
    private let package = try! TypedChiefOfStaffPackage.bundled()

    func testEveryStateRendersAMessageAndOnlyTheOwnerIsOfferedTheReview() {
        let sha = String(repeating: "c", count: 64)
        let states: [TypedChiefOfStaffState?] = [nil, .needsApproval(package.profiles[0]), .ready(profileVersion: 4), .notInstalled, .unsupported(version: 2, sha256: sha), .unavailable("http_503")]
        for owner in [true, false] {
            for typed in [true, false] {
                for state in states {
                    let row = TypedChiefOfStaffRow.make(typed: typed, state: state, viewerIsOwner: owner)
                    XCTAssertFalse(row.message.isEmpty, "\(typed) \(String(describing: state)) \(owner)")
                    let review = typed && owner && state == .needsApproval(package.profiles[0])
                    XCTAssertEqual(row.offersReview, review, "\(typed) \(String(describing: state)) \(owner)")
                }
            }
        }
    }

    func testFailuresShowTheirReasonAndRetryAndUnsupportedShowsVersionAndDigest() {
        let sha = String(repeating: "c", count: 64)
        let unavailable = TypedChiefOfStaffRow.make(typed: true, state: .unavailable("http_503"), viewerIsOwner: true)
        XCTAssertEqual(unavailable.kind, .unavailable); XCTAssertEqual(unavailable.reasonCode, "http_503"); XCTAssertTrue(unavailable.canRetry)
        let unsupported = TypedChiefOfStaffRow.make(typed: true, state: .unsupported(version: 2, sha256: sha), viewerIsOwner: false)
        XCTAssertTrue(unsupported.message.contains("v2") && unsupported.message.contains(sha)); XCTAssertTrue(unsupported.canRetry)
        let missing = TypedChiefOfStaffRow.make(typed: false, state: nil, viewerIsOwner: true)
        XCTAssertEqual(missing.reasonCode, "no_typed_runtime"); XCTAssertTrue(missing.canRetry)
        let failed = TypedChiefOfStaffRow.make(typed: false, typedFailure: "typed_chief_of_staff_unreviewed_bundle", state: nil, viewerIsOwner: true)
        XCTAssertEqual(failed.kind, .unavailable); XCTAssertEqual(failed.reasonCode, "typed_chief_of_staff_unreviewed_bundle")
        XCTAssertEqual(TypedChiefOfStaffRow.make(typed: true, state: nil, viewerIsOwner: true).kind, .checking)
    }
}
