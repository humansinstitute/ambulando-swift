import Foundation
import XCTest
@testable import AmbulandoCore

/// The reviewed Chief of Staff tables manifests (version 4 over Inbox version 3, version 5 over version 4): their bundle, the installer states, and the owner's
/// one-confirmation approval, against an in-process Tower that records every request.
final class TypedChiefOfStaffTests: XCTestCase {
    let ws = "00000000-0000-4000-8000-000000000001"
    let app = "npub1ta047h6lta047h6lta047h6lta047h6lta047h6lta047h6lta0s7dy9fj"
    let v3Sha = TypedInboxPackage.reviewedVersion3Sha256
    var package: TypedChiefOfStaffPackage { try! TypedChiefOfStaffPackage.bundled() }

    /// A typed Tower's installation: the installed manifest, a staged version, approval and capabilities.
    final class Tower: HTTPTransport, @unchecked Sendable {
        let lock = NSLock()
        let package: TypedChiefOfStaffPackage
        var installedVersion: Int64 = 3
        var installedSha = TypedInboxPackage.reviewedVersion3Sha256
        var staged: [Int64: String] = [:]
        var approvedVersion: Int64 = 4
        private(set) var calls: [String] = []
        var stageBodies: [CoreJSON] = []
        var stageStatus = 200
        var stageCode = "unavailable"
        var stageChecksumOverride: String?
        var approveStatus = 200
        var approveIsNoOp = false
        var tablesVerified = true
        var capabilitiesStatus = 200
        var notInstalled = false
        init(package: TypedChiefOfStaffPackage) { self.package = package }
        var callList: [String] { lock.withLock { calls } }

        private func reply(_ request: URLRequest, _ status: Int, _ object: [String: CoreJSON]) throws -> (Data, HTTPURLResponse) {
            (try CoreJSON.object(object).canonicalData(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try lock.withLock {
                let path = request.url!.path
                if path.hasSuffix("/sync-encryption") { return try reply(request, 200, ["enabled": .bool(false)]) }
                guard let route = path.range(of: "/apps/\(TypedWorld.app)/") else { return try reply(request, 404, [:]) }
                let relative = String(path[route.upperBound...])
                let header = request.value(forHTTPHeaderField: AppDataTransport.profileHeader)
                calls.append("\(request.httpMethod!) \(relative)" + (header.map { " [\($0)]" } ?? ""))
                switch (request.httpMethod!, relative) {
                case ("PUT", "manifest"):
                    if stageStatus != 200 { return try reply(request, stageStatus, ["code": .string(stageCode)]) }
                    let body = try CoreJSON.parse(request.httpBody!)
                    stageBodies.append(body)
                    // Tower stages only `expected_manifest_version + 1`.
                    guard body["expected_manifest_version"]?.number == installedVersion else { return try reply(request, 409, ["code": .string("manifest_conflict")]) }
                    let digest = SHA256Hex.of(try body["manifest"]!.manifestCanonicalData())
                    approvedVersion = installedVersion + 1
                    staged[approvedVersion] = digest
                    return try reply(request, 200, ["checksum": .string(stageChecksumOverride ?? digest), "manifest_version": .integer(approvedVersion), "approved": .bool(false)])
                case ("POST", "manifest/approve"):
                    let body = try CoreJSON.parse(request.httpBody!)
                    XCTAssertEqual(body["manifest_version"]?.number, approvedVersion)
                    if approveStatus != 200 { return try reply(request, approveStatus, ["code": .string("manifest_conflict")]) }
                    if !approveIsNoOp { installedVersion = approvedVersion; installedSha = staged[approvedVersion] ?? "" }
                    return try reply(request, 200, ["checksum": .string(staged[approvedVersion] ?? ""), "approved": .bool(true)])
                case ("GET", "capabilities"):
                    if notInstalled { return try reply(request, 404, ["code": .string("not_installed")]) }
                    if capabilitiesStatus != 200 { return try reply(request, capabilitiesStatus, ["code": .string("unavailable")]) }
                    var tables: [CoreJSON] = []
                    if header != nil {
                        tables = package.tables.map { .object(["name": .string($0), "binding": .object(["state": .string("active"), "verified": .bool(tablesVerified)])]) }
                    }
                    return try reply(request, 200, ["contract": .string("app-data-v5"), "app_slug": .string("ambulando"),
                                                    "manifest_version": .string(header ?? "2"), "manifest_sha256": .string(installedSha),
                                                    "read_profile": .object(["version": .string(header ?? "2"), "verified": .bool(true),
                                                                             "selection": .string("x-nstack-app-data-manifest-version")]), "storage_manifest_version": .string(String(installedVersion)),
                                                    "storage_manifest_sha256": .string(installedSha), "ready": .bool(header != nil && installedVersion >= 4), "tables": .array(tables)])
                default:
                    XCTFail("unexpected request \(request.httpMethod!) \(relative)"); return try reply(request, 500, [:])
                }
            }
        }
    }

    private func make(_ configure: (Tower) -> Void = { _ in }) async throws -> (Tower, TypedChiefOfStaffApproval, TypedChiefOfStaffInstaller) {
        let tower = Tower(package: package); configure(tower)
        let identity = try await makeIdentity()
        let origin = try TowerOrigin(TypedWorld.origin)
        let approval = TypedChiefOfStaffApproval(origin: origin, transport: tower, signer: identity, workspaceId: TypedWorld.ws, appNpub: TypedWorld.app, package: package)
        let installer = TypedChiefOfStaffInstaller(client: TowerClient(origin: origin, transport: tower, signer: identity), workspaceId: TypedWorld.ws, appNpub: TypedWorld.app, package: package)
        return (tower, approval, installer)
    }

    // MARK: Bundle

    func testTheBundledManifestIsByteIdenticalToAndroidsAndPinnedToTheReviewedDigest() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ambulando-typed-chief-of-staff-v1", withExtension: "json"))
        // sha256 of Android's core/src/main/resources/app-schema/ambulando-typed-chief-of-staff-v1.json at bc8b2e39 (version 5 final).
        XCTAssertEqual(SHA256Hex.of(try Data(contentsOf: url)), "5d4a3d599314e8f54920a4564674d2e44647098edde318088ca0d6ba0e6ee2ea")
        XCTAssertEqual(package.profiles.map(\.version), [4, 5])
        let v5 = package.profiles[1]
        XCTAssertEqual(v5.sha256, "088ba18c34087c594741212f2fc410a7da47decceb75d54f10b76b9ed7837abd")
        XCTAssertEqual(v5.sha256, TypedChiefOfStaffPackage.reviewedVersion5Sha256)
        XCTAssertEqual(v5.base, TypedInboxInstallBase(version: 4, sha256: "68a182d539eebf124b346edcf2c269afe5c083d63c6e982bd5ed6177f9809ea5"), "version 5 extends exactly version 4")
        XCTAssertEqual(SHA256Hex.of(try v5.manifestData), v5.sha256)
        let profile = package.profiles[0]
        XCTAssertEqual(profile.version, 4)
        XCTAssertEqual(profile.sha256, "68a182d539eebf124b346edcf2c269afe5c083d63c6e982bd5ed6177f9809ea5")
        XCTAssertEqual(profile.sha256, TypedChiefOfStaffPackage.reviewedVersion4Sha256)
        XCTAssertEqual(profile.base, TypedInboxInstallBase(version: 3, sha256: "45e24eefaab6f24fc589305d70531112219c2b22a18248d0bbec7d05f65900ab"))
        XCTAssertEqual(SHA256Hex.of(try profile.manifestData), profile.sha256)
        XCTAssertEqual(package.tables, ["cos_topics", "cos_evidence", "cos_corrections", "cos_job_status", "cos_coverage"])
        XCTAssertEqual(package.ownerPermissions, ["channel.read", "file.read", "file.write", "channel.manage", "channel.grants.manage"])
        XCTAssertEqual(package.chiefOfStaffPermissions, ["channel.read", "file.read", "file.write", "channel.grants.read"])
    }

    func testAPackageWithATamperedDigestOrTheWrongContractIsRefused() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ambulando-typed-chief-of-staff-v1", withExtension: "json"))
        let text = try String(contentsOf: url, encoding: .utf8)
        let tampered = text.replacingOccurrences(of: TypedChiefOfStaffPackage.reviewedVersion4Sha256, with: String(repeating: "0", count: 64))
        XCTAssertThrowsError(try TypedChiefOfStaffPackage.parse(Data(tampered.utf8))) { XCTAssertEqual(($0 as? FreshCoreError)?.code, "typed_inbox_digest_mismatch") }
        let wrong = text.replacingOccurrences(of: TypedChiefOfStaffPackage.contract, with: TypedInboxPackage.contract)
        XCTAssertThrowsError(try TypedChiefOfStaffPackage.parse(Data(wrong.utf8)))
        // The Inbox's own bundle is not a Chief of Staff package.
        let inboxURL = try XCTUnwrap(Bundle.module.url(forResource: "ambulando-typed-inbox-v1", withExtension: "json"))
        XCTAssertThrowsError(try TypedChiefOfStaffPackage.parse(Data(contentsOf: inboxURL)))
    }

    func testResolutionIsExactAndTheInboxStaysCurrentOverVersion4() throws {
        let profile = package.profiles[0]
        XCTAssertEqual(package.resolve(installedVersion: 4, installedSha256: profile.sha256), .current(profile))
        XCTAssertEqual(package.resolve(installedVersion: 3, installedSha256: v3Sha), .install(profile))
        XCTAssertEqual(package.resolve(installedVersion: 5, installedSha256: package.profiles[1].sha256), .current(package.profiles[1]))
        for (version, sha) in [(3 as Int64, String(repeating: "0", count: 64)), (2, v3Sha), (4, v3Sha), (4, String(repeating: "0", count: 64)), (5, profile.sha256), (5, String(repeating: "0", count: 64)), (6, package.profiles[1].sha256)] {
            XCTAssertEqual(package.resolve(installedVersion: version, installedSha256: sha), .unsupported, "v\(version) \(sha.prefix(8))")
        }
        let inbox = try TypedInboxPackage.bundled()
        let successors = package.inboxSuccessors
        let v5 = package.profiles[1]
        var expected = [TypedInboxInstallBase(version: 4, sha256: profile.sha256): TypedInboxInstallBase(version: 3, sha256: v3Sha),
                                    TypedInboxInstallBase(version: 5, sha256: v5.sha256): TypedInboxInstallBase(version: 3, sha256: v3Sha)]
        #if os(macOS)
        expected[RoutinesSchema.storage] = TypedInboxInstallBase(version: 3, sha256: v3Sha)
        expected[AgentsSchema.storage] = TypedInboxInstallBase(version: 3, sha256: v3Sha)
        #endif
        XCTAssertEqual(successors, expected, "All reviewed successors map to the Inbox root")
        guard case .current(let viaV5) = inbox.resolve(installedVersion: 5, installedSha256: v5.sha256, successors: successors) else { return XCTFail("Inbox not current over v5") }
        XCTAssertEqual(viaV5.version, 3)
        guard case .current(let v3) = inbox.resolve(installedVersion: 4, installedSha256: profile.sha256, successors: successors) else { return XCTFail("Inbox not current over v4") }
        XCTAssertEqual(v3.version, 3)
        XCTAssertEqual(inbox.resolve(installedVersion: 4, installedSha256: profile.sha256), .unsupported, "without the successor the Inbox would stop")
        XCTAssertEqual(inbox.resolve(installedVersion: 4, installedSha256: String(repeating: "0", count: 64), successors: successors), .unsupported)
    }

    func testTheDeckKeepsItsReadProfileBehindExactlyTheReviewedVersion4Digest() {
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "4", storageSha: TypedChiefOfStaffPackage.reviewedVersion4Sha256))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "4", storageSha: String(repeating: "0", count: 64)))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "4", storageSha: nil))
        XCTAssertFalse(AppDataCompatibility.allows(.v52, storage: "4", storageSha: TypedChiefOfStaffPackage.reviewedVersion4Sha256))
        XCTAssertEqual(AppDataCompatibility.selectableProfile(storage: "4", storageSha: TypedChiefOfStaffPackage.reviewedVersion4Sha256), .v53)
    }

    func testTheDeckKeepsItsReadProfileBehindExactlyTheReviewedVersion5Digest() {
        let v5 = TypedChiefOfStaffPackage.reviewedVersion5Sha256
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "5", storageSha: v5))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "5", storageSha: String(repeating: "0", count: 64)))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "5", storageSha: nil))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "5", storageSha: TypedChiefOfStaffPackage.reviewedVersion4Sha256))
        XCTAssertFalse(AppDataCompatibility.allows(.v52, storage: "5", storageSha: v5))
        XCTAssertEqual(AppDataCompatibility.selectableProfile(storage: "5", storageSha: v5), .v53)
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "6", storageSha: v5), "a later storage manifest is never accepted blind")
    }

    // MARK: Installer

    func testInstallerClassifiesEveryStateWithoutWriting() async throws {
        let profile = package.profiles[0]
        func state(_ configure: (Tower) -> Void) async throws -> (TypedChiefOfStaffState, Tower) {
            let (tower, _, installer) = try await make(configure); return (try await installer.state(), tower)
        }
        var (s, tower) = try await state { _ in }
        XCTAssertEqual(s, .needsApproval(profile))
        XCTAssertEqual(tower.callList, ["GET capabilities"])
        (s, tower) = try await state { $0.installedVersion = 4; $0.installedSha = profile.sha256 }
        XCTAssertEqual(s, .ready(profileVersion: 4))
        XCTAssertEqual(tower.callList, ["GET capabilities", "GET capabilities [4]"], "tables are verified with the approved profile header")
        (s, _) = try await state { $0.installedVersion = 4; $0.installedSha = profile.sha256; $0.tablesVerified = false }
        XCTAssertEqual(s, .unavailable("chief_of_staff_tables_unverified"))
        (s, _) = try await state { $0.notInstalled = true }
        XCTAssertEqual(s, .notInstalled)
        (s, _) = try await state { $0.capabilitiesStatus = 503 }
        XCTAssertEqual(s, .unavailable("unavailable"))
        (s, _) = try await state { $0.installedVersion = 2; $0.installedSha = String(repeating: "c", count: 64) }
        XCTAssertEqual(s, .unsupported(version: 2, sha256: String(repeating: "c", count: 64)))
        (s, _) = try await state { $0.installedVersion = 4; $0.installedSha = String(repeating: "d", count: 64) }
        XCTAssertEqual(s, .unsupported(version: 4, sha256: String(repeating: "d", count: 64)))
        XCTAssertFalse(tower.callList.contains { !$0.hasPrefix("GET") })
    }

    // MARK: Approval

    func testOneConfirmationStagesOverInboxV3ApprovesAndReadsTheInstallationBack() async throws {
        let (tower, approval, _) = try await make()
        let profile = package.profiles[0]
        let review = try await approval.stage(profile)
        XCTAssertFalse(review.alreadyApproved)
        let body = try XCTUnwrap(tower.stageBodies.first)
        XCTAssertEqual(body["expected_manifest_version"]?.number, 3, "staged over the reviewed Inbox version 3 only")
        XCTAssertEqual(SHA256Hex.of(try XCTUnwrap(body["manifest"]).manifestCanonicalDataForTest), profile.sha256)
        let state = try await approval.approve(review)
        XCTAssertEqual(state, .ready(profileVersion: 4))
        let calls = tower.callList
        XCTAssertEqual(calls.first, "PUT manifest"); XCTAssertEqual(calls[1], "POST manifest/approve")
        XCTAssertTrue(calls.dropFirst(2).allSatisfy { $0.hasPrefix("GET capabilities") }, "readback only: \(calls)")
        XCTAssertTrue(calls.contains("GET capabilities [4]"))
        XCTAssertFalse(calls.contains { $0.contains("tables/") || $0.contains("batch") }, "approval writes no rows")
    }

    func testVersion5StagesOverExactlyVersion4ApprovesAndReadsBack() async throws {
        let v4 = package.profiles[0], v5 = package.profiles[1]
        let (tower, approval, installer) = try await make { $0.installedVersion = 4; $0.installedSha = TypedChiefOfStaffPackage.reviewedVersion4Sha256 }
        let before = try await installer.state()
        XCTAssertEqual(before, .ready(profileVersion: 4), "version 4 keeps working while version 5 waits for approval")
        let review = try await approval.stage(v5)
        XCTAssertEqual(try XCTUnwrap(tower.stageBodies.first)["expected_manifest_version"]?.number, 4, "exact base: version 4")
        let approved = try await approval.approve(review)
        XCTAssertEqual(approved, .ready(profileVersion: 5))
        XCTAssertTrue(tower.callList.contains("GET capabilities [5]"), "tables read back with the version 5 header")
        let after = try await installer.state()
        XCTAssertEqual(after, .ready(profileVersion: 5))
        // Version 5 is never staged over Inbox version 3 (version 4 would be skipped) or over a different version 4.
        let (quiet, approval2, _) = try await make()
        let skipped = TypedChiefOfStaffPackage.Profile(version: 5, sha256: v5.sha256, base: v4.base, manifest: v5.manifest)
        do { _ = try await approval2.stage(skipped); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "unreviewed_base") }
        let other = TypedChiefOfStaffPackage.Profile(version: 5, sha256: v5.sha256, base: TypedInboxInstallBase(version: 4, sha256: String(repeating: "f", count: 64)), manifest: v5.manifest)
        do { _ = try await approval2.stage(other); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "unreviewed_base") }
        XCTAssertTrue(quiet.callList.isEmpty)
    }

    func testFailsClosedOnAnyBaseOtherThanInboxV3() async throws {
        // Tower holds v2 (Inbox not approved yet): the stage is refused as a conflict and nothing is approved.
        let (tower, approval, _) = try await make { $0.installedVersion = 2; $0.installedSha = String(repeating: "e", count: 64) }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "manifest_conflict") }
        XCTAssertEqual(tower.callList, ["PUT manifest"])
        XCTAssertEqual(tower.installedVersion, 2)
        // A profile whose declared base is not exactly the reviewed Inbox v3 is refused before any request, even if it is bundled.
        let real = package.profiles[0]
        let rebased = TypedChiefOfStaffPackage.Profile(version: real.version, sha256: real.sha256, base: TypedInboxInstallBase(version: 3, sha256: String(repeating: "f", count: 64)), manifest: real.manifest)
        let (quiet, approval2, _) = try await make()
        do { _ = try await approval2.stage(rebased); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "unreviewed_base") }
        XCTAssertTrue(quiet.callList.isEmpty)
        // The installer reports the unreviewed base as unsupported, so the owner is never even offered it.
        let (_, _, installer) = try await make { $0.installedSha = String(repeating: "f", count: 64) }
        let state = try await installer.state()
        XCTAssertEqual(state, .unsupported(version: 3, sha256: String(repeating: "f", count: 64)))
    }

    func testAStagedChecksumThatIsNotTheBundledDigestIsNeverApproved() async throws {
        let (tower, approval, _) = try await make { $0.stageChecksumOverride = String(repeating: "0", count: 64) }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "staged_manifest_mismatch") }
        XCTAssertFalse(tower.callList.contains { $0.contains("approve") })
    }

    func testANonOwnerIsRefusedByTowerAndNothingChanges() async throws {
        let (tower, approval, _) = try await make { $0.stageStatus = 404 }
        do { _ = try await approval.stage(package.profiles[0]); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "unavailable") }
        XCTAssertEqual(tower.callList, ["PUT manifest"]); XCTAssertEqual(tower.installedVersion, 3)
    }

    func testAReadbackThatIsNotVersion4OrATableThatIsUnverifiedFailsClosed() async throws {
        let (_, approval, _) = try await make { $0.approveIsNoOp = true }
        let review = try await approval.stage(package.profiles[0])
        do { _ = try await approval.approve(review); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "approved_readback_mismatch") }
        let (_, approval2, _) = try await make { $0.tablesVerified = false }
        let review2 = try await approval2.stage(package.profiles[0])
        do { _ = try await approval2.approve(review2); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "approved_readback_mismatch") }
        let (_, approval3, _) = try await make { $0.approveStatus = 409 }
        let review3 = try await approval3.stage(package.profiles[0])
        do { _ = try await approval3.approve(review3); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "manifest_conflict") }
    }

    func testOnlyTheBundledProfileCanBeStagedAndTheOrdinaryClientRefusesManifestRoutes() async throws {
        let (tower, approval, installer) = try await make()
        let real = package.profiles[0]
        let other = TypedChiefOfStaffPackage.Profile(version: 5, sha256: String(repeating: "9", count: 64), base: TypedInboxInstallBase(version: 4, sha256: real.sha256), manifest: real.manifest)
        do { _ = try await approval.stage(other); XCTFail() } catch let e as TypedChiefOfStaffApprovalError { XCTAssertEqual(e.code, "not_bundled_profile") }
        XCTAssertTrue(tower.callList.isEmpty)
        _ = installer
        let ordinary = TowerClient(origin: try TowerOrigin(TypedWorld.origin), transport: tower, signer: try await makeIdentity())
        do {
            _ = try await ordinary.exchange(method: "PUT", path: "/api/v5/workspaces/\(TypedWorld.ws)/apps/\(TypedWorld.app)/manifest", appNpub: nil, jsonBody: Data("{}".utf8))
            XCTFail("an ordinary client must not reach the manifest routes")
        } catch TowerError.unsafePath { }
        XCTAssertTrue(tower.callList.isEmpty)
    }

    func testTheReviewSummaryNamesWhatTheManifestAddsKeepsAndPermits() throws {
        let profile = package.profiles[0]
        let summary = package.summary(for: profile)
        XCTAssertEqual(summary.version, 4); XCTAssertEqual(summary.baseVersion, 3)
        XCTAssertEqual(summary.sha256, profile.sha256); XCTAssertEqual(summary.baseSha256, v3Sha)
        XCTAssertEqual(summary.addedTables, ["cos_corrections", "cos_coverage", "cos_evidence", "cos_job_status", "cos_topics"])
        XCTAssertTrue(summary.preservedTables.contains("inbox_bindings"), "the Inbox tables are kept")
        XCTAssertTrue(Set(summary.addedTables).isDisjoint(with: summary.preservedTables))
        XCTAssertEqual(summary.verbs["ambulando.cos_read"], "file.read")
        XCTAssertEqual(summary.verbs["ambulando.cos_write"], "file.write")
    }

    // MARK: Offer

    func testTheOfferIsTheReviewedUpdateOnlyOverInboxV3() async throws {
        for (version, sha, expect) in [(3 as Int64, v3Sha, "offer"), (2, String(repeating: "c", count: 64), "inbox-first"), (4, TypedChiefOfStaffPackage.reviewedVersion4Sha256, "approved"),
                                       (3, String(repeating: "c", count: 64), "unsupported")] {
            let (_, _, installer) = try await make { $0.installedVersion = version; $0.installedSha = sha }
            let offer = TypedChiefOfStaffOffer.make(state: try await installer.state(), package: package)
            switch (offer, expect) {
            case (.offer(let profile, let summary), "offer"): XCTAssertEqual(profile.version, 4); XCTAssertEqual(summary.sha256, profile.sha256)
            case (.nothing(let message), "inbox-first"): XCTAssertTrue(message.contains("Inbox update first"), message)
            case (.nothing(let message), "approved"): XCTAssertTrue(message.contains("already approved"), message)
            case (.nothing(let message), "unsupported"): XCTAssertTrue(message.contains("not one this app version can extend"), message)
            default: XCTFail("\(version): \(offer)")
            }
        }
        XCTAssertEqual(TypedChiefOfStaffOffer.make(state: nil, package: nil), .nothing("This version of Ambulando cannot verify the topic index update."))
    }
}

private extension Array { var single: Element? { count == 1 ? first : nil } }
private extension CoreJSON { var manifestCanonicalDataForTest: Data { (try? manifestCanonicalData()) ?? Data() } }
