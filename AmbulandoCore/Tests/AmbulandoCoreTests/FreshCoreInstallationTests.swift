import Foundation
import XCTest
@testable import AmbulandoCore

private actor FreshBoundarySlot {
    var value: WorkspaceBoundary?
    init(_ value: WorkspaceBoundary?) { self.value = value }
    func set(_ value: WorkspaceBoundary?) { self.value = value }
    func get() -> WorkspaceBoundary? { value }
}

final class FreshCoreInstallationTests: XCTestCase {
    var ownedDirectories: [URL] = []
    override func tearDownWithError() throws {
        for directory in ownedDirectories { try FileManager.default.removeItem(at: directory) }
    }
    let manifest: CoreJSON = .object(["version": .integer(1), "app_slug": .string("test"), "tables": .object([:])])
    func testCanonicalManifestUsesECMAScriptIndexOrderingAndSafeIntegers() throws {
        let value = try CoreJSON.parse(Data(#"{"z":true,"10":10,"2":2,"01":"a","a":[null,9007199254740991]}"#.utf8))
        XCTAssertEqual(String(decoding: try value.canonicalData(), as: UTF8.self), #"{"2":2,"10":10,"01":"a","a":[null,9007199254740991],"z":true}"#)
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"n":9007199254740992}"#.utf8)).manifestCanonicalData())
        XCTAssertEqual(try CoreJSON.parse(Data(#"{"n":0.1}"#.utf8))["n"], .decimal("0.1"))
        XCTAssertThrowsError(try CoreJSON.parse(Data(#"{"n":0.12345678}"#.utf8)).manifestCanonicalData())
        XCTAssertThrowsError(try CoreJSON.parse(Data((String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)).utf8)))
    }
    func testRouteGrammarRefusesEscapeAndUnknownAdminPaths() {
        let root = "/api/v5/workspaces/\(Fixtures.workspaceId)/apps/\(TestKeys.npub)"
        XCTAssertTrue(CoreBackendClient.allowedPath(root + "/installation/preview"))
        XCTAssertTrue(CoreBackendClient.allowedPath(root + "/tables/new_app_table/rows/key-1/history"))
        for path in [root + "/sql", root + "/tables/x/rows/..", root + "/tables/x/rows/%2f", root + "/installation/approve", "/api/owners/x", root + "/sync?other=x"] { XCTAssertFalse(CoreBackendClient.allowedPath(path), path) }
    }
    private func setup(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) async throws -> (CoreInstallationClient, StubTransport, FreshBoundarySlot, LocalStore) {
        let origin = try TowerOrigin("https://fresh.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Fresh", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let slot = FreshBoundarySlot(boundary)
        let transport = StubTransport(handler)
        let client = TowerClient(origin: origin, transport: transport, signer: try await makeIdentity())
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let backend = try CoreBackendClient(client: client, boundary: backendBoundary) { backendBoundary }
        let api = try CoreInstallationClient(backend: backend, boundary: boundary) { await slot.get() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-core-test-" + UUID().uuidString)
        ownedDirectories.append(directory)
        return (api, transport, slot, try LocalStore(directory: directory))
    }
    private func preview(_ manifest: CoreJSON) throws -> Data {
        try CoreJSON.object(["workspace_id": .string(Fixtures.workspaceId), "app_npub": .string(TestKeys.npub), "manifest": manifest,
                             "manifest_sha256": .string(SHA256Hex.of(manifest.canonicalData())), "expected_version": .integer(0), "expected_sha256": .null, "changes": .array([])]).canonicalData()
    }
    func testCancelRestoreAndBoundarySwitchNeverApprove() async throws {
        let preview = try preview(manifest), hash = try SHA256Hex.of(manifest.canonicalData())
        let (api, transport, slot, store) = try await setup { request in
            guard request.url!.path.hasSuffix("/preview") else { throw FreshCoreError("unexpected_approval") }
            return (200, preview)
        }
        let persistence = SQLiteCoreInstallationStore(store: store)
        let controller = CoreInstallationController(api: api, store: persistence)
        let review = try await controller.prepare(manifest: manifest, sha256: hash)
        let restored = CoreInstallationController(api: api, store: persistence)
        let state = try await restored.restore()
        XCTAssertEqual(state?.review, review)
        XCTAssertEqual(transport.recorded.count, 1)
        try await restored.cancel()
        let cleared = try await CoreInstallationController(api: api, store: persistence).restore()
        XCTAssertNil(cleared)
        await slot.set(nil)
        do { _ = try await controller.prepare(manifest: manifest, sha256: hash); XCTFail("boundary changed") } catch {}
        XCTAssertEqual(transport.recorded.count, 1)
    }
    func testLostApprovalReplySurvivesRestartAndReplaysExactBody() async throws {
        let preview = try preview(manifest), hash = try SHA256Hex.of(manifest.canonicalData())
        let count = LockedApprovalCounter()
        let (api, transport, _, store) = try await setup { request in
            if request.url!.path.hasSuffix("/preview") { return (200, preview) }
            if count.next() == 1 { throw URLError(.networkConnectionLost) }
            return (200, try CoreJSON.object(["approved": .bool(true), "manifest_version": .integer(1), "checksum": .string(hash), "replayed": .bool(true)]).canonicalData())
        }
        let persistence = SQLiteCoreInstallationStore(store: store)
        let first = CoreInstallationController(api: api, store: persistence)
        let review = try await first.prepare(manifest: manifest, sha256: hash)
        do { try await first.approve(reviewedApprovalSha256: review.approvalSha256); XCTFail("reply lost") } catch {}
        let second = CoreInstallationController(api: api, store: persistence)
        let state = try await second.restore()
        XCTAssertEqual(state?.phase, .submitted)
        do { try await second.cancel(); XCTFail("unknown outcome cannot be discarded") } catch {}
        XCTAssertEqual(transport.recorded.count, 2)
        try await second.retry(reviewedApprovalSha256: review.approvalSha256)
        XCTAssertEqual(transport.recorded[1].httpBody, transport.recorded[2].httpBody)
        XCTAssertEqual(transport.recorded[2].httpBody, review.approvalBody)
        let final = try await second.restore()
        XCTAssertEqual(final?.phase, .installed)
        for request in transport.recorded {
            let header = request.value(forHTTPHeaderField: "Authorization")!
            let event = try JSONDecoder().decode(NostrEvent.self, from: Data(base64Encoded: String(header.dropFirst(6)))!)
            XCTAssertTrue(SignatureVerifier.verify(event))
            XCTAssertEqual(event.tags.first { $0.first == "u" }?.last, request.url!.absoluteString)
            XCTAssertEqual(event.tags.first { $0.first == "payload" }?.last, request.httpBody.map(SHA256Hex.of))
        }
    }
}

private final class LockedApprovalCounter: @unchecked Sendable {
    let lock = NSLock(); var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
