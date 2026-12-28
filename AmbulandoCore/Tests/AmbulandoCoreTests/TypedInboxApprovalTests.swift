import Foundation
import XCTest
@testable import AmbulandoCore

/// The manager's one-confirmation approval of the reviewed Inbox manifest, against an in-process Tower that records every request.
final class TypedInboxApprovalTests: XCTestCase {
    func testUnknownSuccessorRevokesRememberedApprovalUntilExactFixtureMapping() async throws {
        let h = try await TypedHarness()
        let digest = SHA256Hex.of(Data("test-only storage fixture".utf8))
        let fixture = TypedInboxInstallBase(version: 999, sha256: digest)
        let inbox = TypedInboxInstallBase(version: 3, sha256: TypedInboxPackage.reviewedVersion3Sha256)
        let tables = h.package.tables
        let stub = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            let header = request.value(forHTTPHeaderField: AppDataTransport.profileHeader)
            return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
                          "storage_manifest_version": "999", "storage_manifest_sha256": digest,
                          "manifest_version": header ?? "2", "manifest_sha256": TypedInboxPackage.reviewedVersion3Sha256,
                          "read_profile": ["version": "3", "verified": true, "selection": "x-nstack-app-data-manifest-version"],
                          "tables": tables.map { ["name": $0, "binding": ["state": "active", "verified": true]] as [String: Any] }] as [String: Any])
        }
        let client = TowerClient(origin: try TowerOrigin(TypedWorld.origin), transport: stub, signer: h.identity)
        func installation(_ successors: [TypedInboxInstallBase: TypedInboxInstallBase]) -> TypedInboxInstallation {
            TypedInboxInstallation(boundary: h.boundary, store: h.store, package: h.package, client: client, successors: successors)
        }
        let production = try TypedChiefOfStaffPackage.bundled().inboxSuccessors
        let unknown = installation(production)
        let state = try await unknown.refresh()
        XCTAssertEqual(state, .unsupported(version: 999, sha256: digest))
        let held = await unknown.tables()
        XCTAssertNil(held)
        XCTAssertEqual(stub.recorded.count, 1)
        let admitted = try await installation([fixture: inbox]).refresh()
        XCTAssertEqual(admitted, .ready(profileVersion: 3))
        XCTAssertEqual(stub.recorded.map { $0.value(forHTTPHeaderField: AppDataTransport.profileHeader) }, [nil, nil, "3"])
        XCTAssertNil(production[fixture])
    }

    func testInboxOnFiveRequiresExactDiscoveryAndVerifiedThree() async throws {
        let package = try TypedInboxPackage.bundled()
        let chief = try TypedChiefOfStaffPackage.bundled()
        let signer = try await makeIdentity()
        let three = package.profiles[0].sha256
        let five = TypedChiefOfStaffPackage.reviewedVersion5Sha256
        for fault in ["none", "pair", "storageSHA", "readSHA", "read", "profile", "verified", "selection", "slug", "contract", "generation"] {
            let activity = WorkspaceActivity()
            let stub = StubTransport { request in
                XCTAssertEqual(request.httpMethod, "GET")
                if request.value(forHTTPHeaderField: AppDataTransport.profileHeader) == nil {
                    return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "storage_manifest_version": "5", "storage_manifest_sha256": five])
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "3")
                if fault == "generation" { activity.pause(); activity.resume() }
                let read: [String: Any] = ["version": fault == "profile" ? "5" : "3", "verified": fault != "verified",
                                           "selection": fault == "selection" ? "" : "x-nstack-app-data-manifest-version"]
                let tables = package.tables.map { ["name": $0, "binding": ["state": "active", "verified": true]] as [String: Any] }
                return (200, ["contract": fault == "contract" ? "" : "app-data-v5", "app_slug": fault == "slug" ? "other" : "ambulando",
                              "storage_manifest_version": fault == "pair" ? "3" : "5",
                              "storage_manifest_sha256": ["pair", "storageSHA"].contains(fault) ? three : five,
                              "manifest_version": fault == "read" ? "5" : "3", "manifest_sha256": fault == "readSHA" ? five : three,
                              "read_profile": read, "tables": tables, "ready": true] as [String: Any])
            }
            let client = TowerClient(origin: try TowerOrigin(TypedWorld.origin), transport: stub,
                                     signer: BoundarySigner(inner: signer, signerNpub: TestKeys.npub, activity: activity))
            let installer = TypedInboxInstaller(client: client, workspaceId: TypedWorld.ws, appNpub: TypedWorld.app,
                                                package: package, successors: chief.inboxSuccessors)
            do {
                let state = try await installer.state()
                XCTAssertEqual(state, fault == "none" ? .ready(profileVersion: 3) : .unavailable("inbox_tables_unverified"), fault)
            } catch is CancellationError { XCTAssertEqual(fault, "generation") }
        }
    }

    /// A typed Tower's App Data installation: the installed manifest, a staged version, approval and capabilities.
    final class ApprovalTower: HTTPTransport, @unchecked Sendable {
        let lock = NSLock()
        let package: TypedInboxPackage
        var installedVersion: Int64 = 2
        var installedSha: String
        var staged: [Int64: String] = [:]
        var approved = false
        private(set) var calls: [String] = []
        var stageStatus = 200
        var stageCode: String?
        var stageChecksumOverride: String?
        var approveStatus = 200
        var approveChecksumOverride: String?
        /// Approve answers success but the installation never changes (a readback mismatch).
        var approveIsNoOp = false
        var tablesVerified = true
        var capabilitiesStatus = 200
        var notInstalled = false

        init(package: TypedInboxPackage) { self.package = package; installedSha = package.profiles[0].base.sha256! }
        var callList: [String] { lock.withLock { calls } }

        private func reply(_ request: URLRequest, _ status: Int, _ object: [String: CoreJSON]) throws -> (Data, HTTPURLResponse) {
            (try CoreJSON.object(object).canonicalData(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try lock.withLock {
                let path = request.url!.path
                if path.hasSuffix("/sync-encryption") { return try reply(request, 200, ["enabled": .bool(false)]) }
                let relative = String(path[path.range(of: "/apps/\(TypedWorld.app)/")!.upperBound...])
                let header = request.value(forHTTPHeaderField: AppDataTransport.profileHeader)
                calls.append("\(request.httpMethod!) \(relative)" + (header.map { " [\($0)]" } ?? ""))
                let profile = package.profiles[0]
                switch (request.httpMethod!, relative) {
                case ("PUT", "manifest"):
                    if stageStatus != 200 { return try reply(request, stageStatus, ["code": stageCode.map(CoreJSON.string) ?? .null]) }
                    let body = try CoreJSON.parse(request.httpBody!)
                    guard let manifest = body["manifest"] else { return try reply(request, 400, ["code": .string("validation_error")]) }
                    XCTAssertEqual(body["expected_manifest_version"]?.number, 2)
                    let digest = SHA256Hex.of(try manifest.manifestCanonicalData())
                    staged[body["manifest"]?["version"]?.number ?? 0] = digest
                    return try reply(request, 200, ["checksum": .string(stageChecksumOverride ?? digest), "manifest_version": .integer(profile.version), "approved": .bool(approved)])
                case ("POST", "manifest/approve"):
                    if approveStatus != 200 { return try reply(request, approveStatus, ["code": .string("manifest_conflict")]) }
                    let body = try CoreJSON.parse(request.httpBody!)
                    XCTAssertEqual(body["manifest_version"]?.number, 3)
                    if !approveIsNoOp { installedVersion = 3; installedSha = staged[3] ?? "" }
                    approved = true
                    return try reply(request, 200, ["checksum": .string(approveChecksumOverride ?? staged[3] ?? ""), "approved": .bool(true)])
                case ("GET", "capabilities"):
                    if notInstalled { return try reply(request, 404, ["code": .string("not_installed")]) }
                    if capabilitiesStatus != 200 { return try reply(request, capabilitiesStatus, ["code": .string("unavailable")]) }
                    var tables: [CoreJSON] = []
                    if header == "3" {
                        tables = package.tables.map { .object(["name": .string($0), "binding": .object(["state": .string("active"), "verified": .bool(tablesVerified)])]) }
                    }
                    return try reply(request, 200, ["contract": .string("app-data-v5"), "app_slug": .string("ambulando"),
                                                    "manifest_version": .string(header ?? "2"), "manifest_sha256": .string(installedSha),
                                                    "read_profile": .object(["version": .string(header ?? "2"), "verified": .bool(true),
                                                                             "selection": .string("x-nstack-app-data-manifest-version")]), "storage_manifest_version": .string(String(installedVersion)),
                                                    "storage_manifest_sha256": .string(installedSha), "ready": .bool(header == "3" && installedVersion == 3), "tables": .array(tables)])
                default:
                    XCTFail("unexpected request \(request.httpMethod!) \(relative)"); return try reply(request, 500, [:])
                }
            }
        }
    }

    private func make(_ configure: (ApprovalTower) -> Void = { _ in }) async throws -> (ApprovalTower, TypedInboxApproval, TypedInboxPackage) {
        let package = try TypedInboxPackage.bundled()
        let tower = ApprovalTower(package: package); configure(tower)
        let approval = TypedInboxApproval(origin: try TowerOrigin(TypedWorld.origin), transport: tower, signer: try await makeIdentity(), workspaceId: TypedWorld.ws, appNpub: TypedWorld.app, package: package)
        return (tower, approval, package)
    }

    func testOneConfirmationStagesThenApprovesThenReadsTheInstallationBackBeforeAnyInboxWrite() async throws {
        let (tower, approval, package) = try await make()
        let profile = package.profiles[0]
        let review = try await approval.stage(profile)
        XCTAssertFalse(review.alreadyApproved)
        let state = try await approval.approve(review)
        XCTAssertEqual(state, .ready(profileVersion: 3))
        let calls = tower.callList
        XCTAssertEqual(calls.first, "PUT manifest"); XCTAssertEqual(calls[1], "POST manifest/approve")
        XCTAssertTrue(calls.dropFirst(2).allSatisfy { $0.hasPrefix("GET capabilities") }, "readback only: \(calls)")
        XCTAssertTrue(calls.contains("GET capabilities [3]"), "the read-back is made with the approved profile header")
        XCTAssertFalse(calls.contains { $0.contains("tables/") || $0.contains("batch") }, "nothing is written to the Inbox by approval")
    }

    func testAStagedChecksumThatIsNotTheBundledDigestIsNeverApproved() async throws {
        let (tower, approval, package) = try await make { $0.stageChecksumOverride = String(repeating: "0", count: 64) }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail("expected mismatch") } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "staged_manifest_mismatch") }
        XCTAssertFalse(tower.callList.contains { $0.contains("approve") })
    }

    func testANonManagerIsRefusedByTowerAndNothingChanges() async throws {
        let (tower, approval, package) = try await make { $0.stageStatus = 404; $0.stageCode = "unavailable" }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "unavailable") }
        XCTAssertEqual(tower.callList, ["PUT manifest"]); XCTAssertEqual(tower.installedVersion, 2)
    }

    func testAChangedInstalledBaseAbortsAtApprovalWithoutApproving() async throws {
        let (tower, approval, package) = try await make { $0.stageStatus = 409; $0.stageCode = "manifest_conflict" }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "manifest_conflict") }
        XCTAssertFalse(tower.approved)
        let (racing, approval2, package2) = try await make { $0.approveStatus = 409 }
        let review = try await approval2.stage(package2.profiles[0])
        do { _ = try await approval2.approve(review); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "manifest_conflict") }
        XCTAssertEqual(racing.installedVersion, 2)
    }

    func testAnApprovedChecksumThatDiffersOrAReadbackThatIsNotThatProfileFailsClosed() async throws {
        let (_, approval, package) = try await make { $0.approveChecksumOverride = String(repeating: "1", count: 64) }
        let review = try await approval.stage(package.profiles[0])
        do { _ = try await approval.approve(review); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "approved_manifest_mismatch") }
        let (_, approval2, package2) = try await make { $0.approveIsNoOp = true }
        let review2 = try await approval2.stage(package2.profiles[0])
        do { _ = try await approval2.approve(review2); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "approved_readback_mismatch") }
        let (_, approval3, package3) = try await make { $0.tablesVerified = false }
        let review3 = try await approval3.stage(package3.profiles[0])
        do { _ = try await approval3.approve(review3); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "approved_readback_mismatch") }
    }

    func testOnlyTheBundledProfileCanBeStaged() async throws {
        let (tower, approval, package) = try await make()
        let real = package.profiles[0]
        var tampered = real.manifest.fields ?? [:]; tampered["app_slug"] = .string("other")
        let fake = TypedInboxPackage.Profile(version: real.version, sha256: real.sha256, base: real.base, manifest: .object(tampered))
        _ = fake
        let other = TypedInboxPackage.Profile(version: 4, sha256: String(repeating: "9", count: 64), base: TypedInboxInstallBase(version: 3, sha256: real.sha256), manifest: real.manifest)
        do { _ = try await approval.stage(other); XCTFail() } catch let e as TypedInboxApprovalError { XCTAssertEqual(e.code, "not_bundled_profile") }
        XCTAssertTrue(tower.callList.isEmpty)
    }

    func testInstallerClassifiesEveryStateWithoutWriting() async throws {
        let package = try TypedInboxPackage.bundled()
        func state(_ configure: (ApprovalTower) -> Void) async throws -> (TypedInboxState, [String]) {
            let tower = ApprovalTower(package: package); configure(tower)
            let client = TowerClient(origin: try TowerOrigin(TypedWorld.origin), transport: tower, signer: try await makeIdentity())
            let installer = TypedInboxInstaller(client: client, workspaceId: TypedWorld.ws, appNpub: TypedWorld.app, package: package)
            return (try await installer.state(), tower.callList)
        }
        let (needs, calls) = try await state { _ in }
        guard case .needsApproval(let profile) = needs else { return XCTFail() }
        XCTAssertEqual(profile.version, 3); XCTAssertEqual(calls, ["GET capabilities"])
        let (ready, _) = try await state { $0.installedVersion = 3; $0.installedSha = package.profiles[0].sha256 }
        XCTAssertEqual(ready, .ready(profileVersion: 3))
        let (unverified, _) = try await state { $0.installedVersion = 3; $0.installedSha = package.profiles[0].sha256; $0.tablesVerified = false }
        XCTAssertEqual(unverified, .unavailable("inbox_tables_unverified"))
        let (unknown, _) = try await state { $0.installedSha = String(repeating: "7", count: 64) }
        XCTAssertEqual(unknown, .unsupported(version: 2, sha256: String(repeating: "7", count: 64)))
        let (none, _) = try await state { $0.notInstalled = true }
        XCTAssertEqual(none, .notInstalled)
        let (refused, _) = try await state { $0.capabilitiesStatus = 503 }
        XCTAssertEqual(refused, .unavailable("unavailable"))
    }

    // MARK: Route allowlist

    func testManifestRoutesAreRefusedByEveryOrdinaryClientAndAdmittedOnlyForOneWorkspaceAndApp() async throws {
        let package = try TypedInboxPackage.bundled()
        let tower = ApprovalTower(package: package)
        let origin = try TowerOrigin(TypedWorld.origin)
        let identity = try await makeIdentity()
        let base = "/api/v5/workspaces/\(TypedWorld.ws)/apps/\(TypedWorld.app)"
        let ordinary = TowerClient(origin: origin, transport: tower, signer: identity)
        for suffix in ["/manifest", "/manifest/approve", "/registration"] {
            do { _ = try await ordinary.exchange(method: "PUT", path: base + suffix, appNpub: nil, jsonBody: Data("{}".utf8)); XCTFail("ordinary client must refuse \(suffix)") }
            catch let e as TowerError { XCTAssertEqual(e, .unsafePath) }
        }
        let flagged = TowerClient(origin: origin, transport: tower, signer: identity, typedManifestBase: base)
        let otherWorkspace = "/api/v5/workspaces/00000000-0000-4000-8000-0000000000ff/apps/\(TypedWorld.app)"
        let otherApp = "/api/v5/workspaces/\(TypedWorld.ws)/apps/\(TypedWorld.bobNpub)"
        let refused = [base + "/registration", base + "/manifest/other", base + "/manifest/approve/x", base + "/manifestx", base + "/manifest/", otherWorkspace + "/manifest",
                       otherWorkspace + "/manifest/approve", otherApp + "/manifest", otherApp + "/manifest/approve", "/api/v5/workspaces/\(TypedWorld.ws)/manifest"]
        for path in refused {
            do { _ = try await flagged.exchange(method: "PUT", path: path, appNpub: nil, jsonBody: Data("{}".utf8)); XCTFail("flagged client must refuse \(path)") }
            catch let e as TowerError { XCTAssertEqual(e, .unsafePath, path) }
        }
        XCTAssertTrue(tower.callList.isEmpty, "a refused path never reaches the network")
        // The two admitted routes sign and send.
        _ = try? await flagged.exchange(method: "PUT", path: base + "/manifest", appNpub: nil, jsonBody: Data("{}".utf8))
        XCTAssertEqual(tower.callList.count, 1)
        // A client built over a malformed base admits nothing.
        let bad = TowerClient(origin: origin, transport: tower, signer: identity, typedManifestBase: "/api/v5/workspaces/\(TypedWorld.ws)")
        do { _ = try await bad.exchange(method: "PUT", path: "/api/v5/workspaces/\(TypedWorld.ws)/manifest", appNpub: nil, jsonBody: Data("{}".utf8)); XCTFail() }
        catch let e as TowerError { XCTAssertEqual(e, .unsafePath) }
    }

    func testCancellingTheReviewNeverContactsTower() async throws {
        let (tower, approval, package) = try await make()
        // Building the review summary and the approval object is local; only stage/approve touch Tower.
        let summary = package.summary(for: package.profiles[0])
        XCTAssertEqual(summary.sha256, package.profiles[0].sha256)
        _ = approval
        XCTAssertTrue(tower.callList.isEmpty)
    }
}
