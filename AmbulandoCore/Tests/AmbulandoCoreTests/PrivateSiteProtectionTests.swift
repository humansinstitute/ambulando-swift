import XCTest
@testable import AmbulandoCore

final class PrivateSiteProtectionTests: XCTestCase {
    func testBothOperationsRecheckProtectionAndRecover() async throws {
        let h = try await ChatHarness.make()
        let boundary = try WorkspaceBoundary(connection: h.connection, workspace: h.workspace)
        let workspace = boundary.workspaceId
        let client = TowerClient(origin: try TowerOrigin(boundary.origin), transport: h.transport, signer: h.identity)
        let directory = try PrivateSiteDirectory(boundary: boundary, client: client)
        let link = PrivateSiteLink(workspace: workspace, file: Fixtures.scopeA, channel: Fixtures.channel1,
                                   title: "Tracker", alias: "tracker.ambulando", sha256: String(repeating: "a", count: 64),
                                   revision: 1, version: nil)
        for fault in ["ok", "e1", "wrongState", "missingState", "enabled", "wrongSync",
                      "missingSync", "numeric", "offline", "ok"] {
            h.transport.setHandler { request in
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"), boundary.appNpub)
                let path = request.url!.path
                if path.hasSuffix("/encryption/state") {
                    XCTAssertEqual(request.httpMethod, "GET")
                    if fault == "missingState" { return (200, ["mode": "standard"]) }
                    return (200, ["workspace_id": fault == "wrongState" ? Fixtures.scopeB : workspace,
                                  "mode": fault == "e1" ? "e1" : "standard"])
                }
                if path.hasSuffix("/sync-encryption") {
                    XCTAssertEqual(request.httpMethod, "GET")
                    if fault == "missingSync" { return (200, ["enabled": false]) }
                    if fault == "numeric" { return (200, ["workspace_id": workspace, "enabled": 0]) }
                    return (fault == "offline" ? 503 : 200,
                            ["workspace_id": fault == "wrongSync" ? Fixtures.scopeB : workspace, "enabled": fault == "enabled"])
                }
                XCTAssertEqual(fault, "ok")
                XCTAssertEqual(path, directory.path)
                return (200, ["workspace_id": workspace, "app_npub": boundary.appNpub,
                              "collection": PrivateSiteDirectory.collection, "rows": []])
            }
            for create in [false, true] {
                let start = h.transport.recorded.count
                do {
                    if create { try await directory.create(link) } else { _ = try await directory.list() }
                    XCTAssertEqual(fault, "ok")
                } catch {
                    XCTAssertEqual(error as? FreshCoreError, FreshCoreError("standard_workspace_required"))
                }
                let calls = h.transport.recorded.dropFirst(start)
                let base = try TowerAPI.base(workspace)
                XCTAssertEqual(calls.first?.url?.path, base + "/encryption/state")
                if !["e1", "wrongState", "missingState"].contains(fault) {
                    XCTAssertEqual(calls.dropFirst().first?.url?.path, base + "/sync-encryption")
                }
                XCTAssertEqual(calls.filter { $0.url?.path == directory.path }.map(\.httpMethod),
                               fault == "ok" ? [create ? "POST" : "GET"] : [])
            }
        }
    }
}
