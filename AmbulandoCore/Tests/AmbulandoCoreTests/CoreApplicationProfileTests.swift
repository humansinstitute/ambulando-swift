import Foundation
import XCTest
@testable import AmbulandoCore

/// Installation profiles of the bundled package against exact installed states and NStack's version rules
/// (android docs/app-schema-installation-profiles.md; same vectors as Android CoreAppProfileTest).
final class CoreApplicationProfileTests: XCTestCase {
    private let legacy60 = "3c4629a17273f92b199f5657d9b081dbd5bc59ecfc405093fab2daf2bbd01113"
    private let inboxV1 = "27e264507703e01a5496ea7b0ffa1c81e911d7a7ceda8b93f6d824ea10c46100"
    private let inboxV2 = "fedf80bf8452b7030cd300a6881eddba56baf7cbe73f23955b7a1dc22ff7238a"
    private let workspaceId = "00000000-0000-4000-8000-000000000001"
    private let serviceNpub = NostrKeys.npub(publicKeyHex: String(repeating: "22", count: 32))!

    private func status(_ version: Int64, _ sha: String?) -> CoreInstallationStatus { CoreInstallationStatus(version: version, sha256: sha) }
    private var artifact: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AmbulandoCore/FreshCore/Resources/ambulando-core-v1.json")
    }

    func testBundledArtifactIsTheFrozenProfiledFileAndDeclaresTheProfileChain() throws {
        // Ship-OK Inbox artifact only (never 6aec94a4, the 67-table v1 without profiles).
        XCTAssertEqual(SHA256Hex.of(try Data(contentsOf: artifact)), "db48820883d7ef8ed65ed80cdf16a049da5de63000625814be0326b4c497df65")
        let schema = try CoreApplicationSchema.bundled()
        XCTAssertEqual(schema.version, 1)
        XCTAssertEqual(schema.sha256, inboxV1)
        XCTAssertEqual(schema.profiles, [
            CoreApplicationProfile(version: 1, sha256: inboxV1, installFrom: [CoreInstallBase(version: 0, sha256: nil)]),
            CoreApplicationProfile(version: 2, sha256: inboxV2, installFrom: [CoreInstallBase(version: 1, sha256: legacy60)]),
        ])
    }

    func testExactInstalledStatesResolveToOneProfileAndUnknownStatesFailClosed() throws {
        let schema = try CoreApplicationSchema.bundled()
        guard case .install(let fresh, let freshBase) = schema.resolve(status(0, nil)) else { return XCTFail("fresh install") }
        XCTAssertEqual([fresh.version], [1]); XCTAssertEqual(fresh.sha256, inboxV1); XCTAssertEqual(freshBase, CoreInstallBase(version: 0, sha256: nil))
        guard case .install(let upgrade, let upgradeBase) = schema.resolve(status(1, legacy60)) else { return XCTFail("released 60-table base") }
        XCTAssertEqual(upgrade.version, 2); XCTAssertEqual(upgrade.sha256, inboxV2); XCTAssertEqual(upgradeBase, CoreInstallBase(version: 1, sha256: legacy60))
        guard case .current(let v1) = schema.resolve(status(1, inboxV1)) else { return XCTFail("installed v1") }
        XCTAssertEqual(v1, schema)
        guard case .current(let v2) = schema.resolve(status(2, inboxV2)) else { return XCTFail("installed v2") }
        XCTAssertEqual(v2.version, 2)
        XCTAssertEqual(schema.resolve(status(1, String(repeating: "a", count: 64))), .unsupported(newer: false))
        XCTAssertEqual(schema.resolve(status(2, String(repeating: "b", count: 64))), .unsupported(newer: true))
        XCTAssertEqual(schema.resolve(status(3, String(repeating: "c", count: 64))), .unsupported(newer: true))
        // A profile is never derived for an undeclared pair, even with a correct digest.
        var fields = try XCTUnwrap(schema.manifest.fields); fields["version"] = .integer(3)
        XCTAssertNil(schema.profile(version: 3, sha256: SHA256Hex.of(try CoreJSON.object(fields).manifestCanonicalData())))
        XCTAssertNil(schema.profile(version: 1, sha256: legacy60))
    }

    func testReopeningPreviouslyAttached60TableWorkspaceRetainsExactSchema() throws {
        let bundled = try CoreApplicationSchema.bundled()
        let restored = try XCTUnwrap(bundled.runtimeProfile(version: 1, sha256: legacy60),
                                    "startup must not throw application_update_required for the previously shipped workspace")
        XCTAssertEqual(restored.version, 1)
        XCTAssertEqual(restored.sha256, legacy60)
        XCTAssertEqual(restored.tables.count, 60)
        XCTAssertEqual(SHA256Hex.of(try restored.manifest.manifestCanonicalData()), legacy60)
        XCTAssertNil(restored.tables["inbox_bindings"])
        XCTAssertNil(bundled.runtimeProfile(version: 2, sha256: legacy60))
        XCTAssertNil(bundled.runtimeProfile(version: 1, sha256: String(repeating: "a", count: 64)))
        guard case .install(let upgrade, _) = bundled.resolve(status(1, legacy60)) else { return XCTFail("explicit reviewed upgrade remains available") }
        XCTAssertEqual(upgrade.version, 2)
    }

    func testDerivedProfileReplacesOnlyTheVersionAndDrivesEveryAppDataHeader() async throws {
        let schema = try CoreApplicationSchema.bundled()
        let v2 = try XCTUnwrap(schema.profile(version: 2, sha256: inboxV2))
        XCTAssertEqual(v2.manifest["version"]?.number, 2)
        XCTAssertEqual(v2.manifest["tables"], schema.manifest["tables"], "the reviewed tables are identical")
        XCTAssertEqual(SHA256Hex.of(try v2.manifest.manifestCanonicalData()), inboxV2)
        XCTAssertEqual(v2.tables.count, 67)

        // A client built for the resolved profile sends that version on App Data requests.
        let transport = HeaderRecorder()
        let identity = try await makeIdentity()
        let origin = try TowerOrigin("https://profile.example")
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: serviceNpub)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: identity), boundary: backendBoundary) { backendBoundary }
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: serviceNpub)
        let workspace = WorkspaceRecord(id: workspaceId, appNpub: schema.appNpub, label: "Upgrade", slug: nil, towerBaseURL: origin.description,
                                        role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: v2) { boundary }
        _ = try? await app.graph()
        XCTAssertEqual(transport.profiles, ["2"])
        XCTAssertEqual(CoreWorkspaceMode(app: app).manifestVersion, 2)
        XCTAssertEqual(CoreWorkspaceMode(app: app).manifestSha256, inboxV2)
    }

    func testInconsistentDeclaredProfilesAreRejected() throws {
        let root = try XCTUnwrap(try CoreJSON.parse(Data(contentsOf: artifact)).fields)
        func withProfiles(_ json: String) throws -> Data {
            var fields = root; fields["installation_profiles"] = try CoreJSON.parse(Data(json.utf8))
            return try CoreJSON.object(fields).canonicalData()
        }
        let missingFresh = #"[{"manifest_version":2,"manifest_sha256":"\#(inboxV2)","install_from":[{"manifest_version":1,"manifest_sha256":"\#(legacy60)"}]}]"#
        let wrongDigest = #"[{"manifest_version":1,"manifest_sha256":"\#(inboxV1)","install_from":[{"manifest_version":0,"manifest_sha256":null}]},{"manifest_version":2,"manifest_sha256":"\#(String(repeating: "d", count: 64))","install_from":[{"manifest_version":1,"manifest_sha256":"\#(legacy60)"}]}]"#
        let ambiguousBase = #"[{"manifest_version":1,"manifest_sha256":"\#(inboxV1)","install_from":[{"manifest_version":0,"manifest_sha256":null}]},{"manifest_version":2,"manifest_sha256":"\#(inboxV2)","install_from":[{"manifest_version":0,"manifest_sha256":null}]}]"#
        for invalid in [missingFresh, wrongDigest, ambiguousBase] {
            XCTAssertThrowsError(try CoreApplicationSchema(bundle: try withProfiles(invalid)))
        }
        // The never-ship artifact (67 tables at v1, no profiles) only accepts its own version over the preceding one.
        var unprofiled = root; unprofiled["installation_profiles"] = nil
        let original = try CoreApplicationSchema(bundle: try CoreJSON.object(unprofiled).canonicalData())
        XCTAssertEqual(original.profiles, [CoreApplicationProfile(version: 1, sha256: inboxV1, installFrom: nil)])
        XCTAssertEqual(original.resolve(status(1, legacy60)), .unsupported(newer: true), "it cannot upgrade an installed 60-table workspace")
    }

    // MARK: Connection flow against NStack's installation rules

    func testReviewPreparesTheResolvedProfileOverItsExactBaseAndNeverAnInstalledOrUnknownState() async throws {
        let schema = try CoreApplicationSchema.bundled()
        let backend = InstallationBackend(workspaceId: workspaceId, appNpub: schema.appNpub, serviceNpub: serviceNpub, ownerNpub: TestKeys.npub,
                                          required: schema.requiredFeatures, version: 1, sha: legacy60)
        let flow = try await makeFlow(backend, schema: schema)
        _ = try await flow.select(workspaceId)

        let review = try await flow.review()
        XCTAssertEqual(review.version, 2)
        XCTAssertEqual(review.sha256, inboxV2)
        XCTAssertEqual(review.expected, status(1, legacy60))
        XCTAssertEqual(backend.previewVersions, [2], "the next free version, never a reused one")
        try await flow.cancelReview()

        // The installed state changes between reading status and previewing: nothing is saved for approval.
        backend.changeBeforePreview = (1, String(repeating: "e", count: 64))
        do { _ = try await flow.review(); XCTFail("expected a base change") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "installation_base_changed") }
        let restored = try await flow.restoreReview()
        XCTAssertNil(restored)

        for (version, sha, code) in [(Int64(1), inboxV1, "application_already_installed"), (2, inboxV2, "application_already_installed"),
                                     (1, String(repeating: "a", count: 64), "application_upgrade_unavailable"), (3, String(repeating: "c", count: 64), "application_newer_installed")] {
            backend.version = version; backend.sha = sha
            do { _ = try await flow.review(); XCTFail("expected \(code)") }
            catch let error as FreshCoreError { XCTAssertEqual(error.code, code) }
        }
        XCTAssertEqual(backend.previewVersions, [2, 2], "no preview for installed, newer or unknown states")
    }

    private func makeFlow(_ backend: InstallationBackend, schema: CoreApplicationSchema) async throws -> CoreConnectionFlow {
        let identity = try await makeIdentity()
        let origin = try TowerOrigin("https://profile.example")
        let boundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: serviceNpub)
        let client = try CoreBackendClient(client: TowerClient(origin: origin, transport: backend, signer: identity), boundary: boundary) { boundary }
        return CoreConnectionFlow(backend: client, schema: schema, catalog: try LocalStore(directory: temporaryDirectory()))
    }
}

private final class HeaderRecorder: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var profiles: [String] { lock.withLock { recorded } }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let value = request.value(forHTTPHeaderField: AppDataTransport.profileHeader) { lock.withLock { recorded.append(value) } }
        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
    }
}

/// Mirrors NStack: previews require exactly current+1 and report the exact current base.
private final class InstallationBackend: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    let workspaceId: String, appNpub: String, serviceNpub: String, ownerNpub: String, required: [String: Int64]
    private var state: (version: Int64, sha: String?)
    private var previews: [Int64] = []
    private var pendingChange: (Int64, String)?
    init(workspaceId: String, appNpub: String, serviceNpub: String, ownerNpub: String, required: [String: Int64], version: Int64, sha: String?) {
        self.workspaceId = workspaceId; self.appNpub = appNpub; self.serviceNpub = serviceNpub; self.ownerNpub = ownerNpub; self.required = required
        state = (version, sha)
    }
    var version: Int64 { get { lock.withLock { state.version } } set { lock.withLock { state.version = newValue } } }
    var sha: String? { get { lock.withLock { state.sha } } set { lock.withLock { state.sha = newValue } } }
    var previewVersions: [Int64] { lock.withLock { previews } }
    var changeBeforePreview: (Int64, String)? { get { lock.withLock { pendingChange } } set { lock.withLock { pendingChange = newValue } } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrapValue(request.url)
        func reply(_ status: Int, _ value: CoreJSON) throws -> (Data, HTTPURLResponse) {
            (try value.canonicalData(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let path = url.path
        if path.hasSuffix("/capabilities") {
            return try reply(200, .object(["contract": .string("nstack-core-capabilities-v1"), "workspace_id": .string(workspaceId), "ready": .bool(true),
                "features": .array(required.map { .object(["id": .string($0.key), "version": .integer($0.value), "ready": .bool(true)]) })]))
        }
        if path.hasSuffix("/installation/preview") {
            let manifest = try XCTUnwrapValue(try CoreJSON.parse(XCTUnwrapValue(request.httpBody))["manifest"])
            let target = manifest["version"]?.number ?? 0
            let current: (version: Int64, sha: String?) = lock.withLock {
                if let change = pendingChange { state = (change.0, change.1); pendingChange = nil }
                return state
            }
            guard target == current.version + 1 else { return try reply(409, .object(["code": .string("installation_conflict")])) }
            lock.withLock { previews.append(target) }
            return try reply(200, .object(["workspace_id": .string(workspaceId), "app_npub": .string(appNpub), "manifest": manifest,
                "manifest_sha256": .string(SHA256Hex.of(try manifest.manifestCanonicalData())), "expected_version": .integer(current.version),
                "expected_sha256": current.sha.map(CoreJSON.string) ?? .null, "changes": .array([])]))
        }
        if path.hasSuffix("/installation") {
            let current = lock.withLock { state }
            return try reply(200, .object(["workspace_id": .string(workspaceId), "app_npub": .string(appNpub), "installed": .bool(current.version > 0),
                "manifest_version": .integer(current.version), "manifest_sha256": current.sha.map(CoreJSON.string) ?? .null]))
        }
        let identity = CoreJSON.array(["nstack-workspace-v1", serviceNpub, ownerNpub, workspaceId].map(CoreJSON.string))
        let namespace = NostrKeys.npub(publicKeyHex: SHA256Hex.of(try identity.canonicalData()))!
        return try reply(200, .object(["workspace": .object(["workspace_id": .string(workspaceId), "workspace_owner_npub": .string(ownerNpub),
            "workspace_service_npub": .string(namespace), "service_npub": .string(serviceNpub), "name": .string("Upgrade"), "description": .string("")])]))
    }
}
