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
                      "missingSync", "numeric", "offline", "wrongNested", "wrongApp", "mixed", "epoch", "nested", "ok"] {
            let allowed = fault == "ok" || fault == "nested"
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
                    if ["nested", "mixed", "wrongNested", "wrongApp", "epoch"].contains(fault) {
                        var value: [String: Any] = ["identity": ["workspace_id": fault == "wrongNested" ? Fixtures.scopeB : workspace,
                            "app_npub": fault == "wrongApp" ? "other" : boundary.appNpub],
                            "enabled": false, "protocol": NSNull(), "epoch": NSNull()]
                        if fault == "mixed" { value["workspace_id"] = Fixtures.scopeB }
                        if fault == "epoch" { value["epoch"] = 1 }
                        return (200, value)
                    }
                    if fault == "numeric" { return (200, ["workspace_id": workspace, "enabled": 0]) }
                    return (fault == "offline" ? 503 : 200,
                            ["workspace_id": fault == "wrongSync" ? Fixtures.scopeB : workspace, "enabled": fault == "enabled"])
                }
                XCTAssertTrue(allowed)
                XCTAssertEqual(path, directory.path)
                return (200, ["workspace_id": workspace, "app_npub": boundary.appNpub,
                              "collection": PrivateSiteDirectory.collection, "rows": []])
            }
            for create in [false, true] {
                let start = h.transport.recorded.count
                do {
                    if create { try await directory.create(link) } else { _ = try await directory.list() }
                    XCTAssertTrue(allowed)
                } catch {
                    XCTAssertFalse(allowed)
                    XCTAssertEqual(error as? FreshCoreError, FreshCoreError("standard_workspace_required"))
                }
                let calls = h.transport.recorded.dropFirst(start)
                let base = try TowerAPI.base(workspace)
                XCTAssertEqual(calls.first?.url?.path, base + "/encryption/state")
                if !["e1", "wrongState", "missingState"].contains(fault) {
                    XCTAssertEqual(calls.dropFirst().first?.url?.path, base + "/sync-encryption")
                }
                XCTAssertEqual(calls.filter { $0.url?.path == directory.path }.map(\.httpMethod),
                               allowed ? [create ? "POST" : "GET"] : [])
            }
        }
    }
}
