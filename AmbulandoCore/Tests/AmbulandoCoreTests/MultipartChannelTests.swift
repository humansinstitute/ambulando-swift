import Foundation
import XCTest
@testable import AmbulandoCore

final class MultipartChannelTests: XCTestCase {
    func testPGOnlyChannelBindingAndLostFileResponse() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = try TowerOrigin("https://typed.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let object = UUID().uuidString.lowercased()
        let base = "/api/v4/flightdeck-pg/workspaces/\(workspace.id)/channels/\(Fixtures.channel1)"
        let source = dir.appendingPathComponent("test")
        let data = Data(repeating: 11, count: Multipart.part + 9)
        try data.write(to: source)
        let hash = SHA256Hex.of(data)
        let transport = StubTransport { request in
            XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"), workspace.appNpub)
            let path = request.url!.path
            switch path {
            case base + "/objects/capabilities":
                return (200, ["features":[["id":"app-resource-multipart.v1","version":1,"ready":true,
                                          "part_bytes":Multipart.part,"max_bytes":Multipart.limit]]])
            case base + "/objects/multipart":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["file_name"]?.text, "fixture.mp4")
                XCTAssertNil(input["table"])
                return (200, ["object_id":object])
            case base + "/objects/multipart/" + object:
                // Completed before a crash. No second PUT or finalize is allowed.
                return (200, ["state":"completed","object_id":object,"size_bytes":data.count,
                              "sha256_hex":hash,"part_bytes":Multipart.part])
            case base + "/files":
                if request.httpMethod == "POST" {
                    XCTAssertEqual(try CoreJSON.parse(request.httpBody!)["storage_object_id"]?.text, object)
                    throw URLError(.networkConnectionLost)
                }
                return (200, ["files":[["workspace_id":workspace.id, "channel_id":Fixtures.channel1,
                                        "id":Fixtures.channel1,"storage_object_id":object]]])
            default: XCTFail("Unexpected PG route"); throw TowerError.unsafePath
            }
        }
        let client = TowerClient(origin: origin, transport: transport, signer: try await makeIdentity())
        let service = MultipartService(endpoint: .channel(client, boundary), store: try LocalStore(directory: dir),
                                       background: BackgroundTransfers(directory: dir, backend: BackgroundTransferTests.ManualBackend()))
        var job = TransferItem(id: UUID().uuidString.lowercased(), boundary: boundary.id, channel: Fixtures.channel1,
                               name: "fixture.mp4", type: "video/mp4", hash: hash, size: data.count, chat: false)
        do {
            _ = try await service.send(job, source: source, wifi: false, opened: { XCTAssertEqual($0, object) },
                                       progress: { _ in }, publishing: {})
            XCTFail("Expected lost response")
        } catch is URLError {}
        job.object = object
        job.committed = true
        let recovered = try await service.send(job, source: source, wifi: false, opened: { _ in XCTFail() },
                                                progress: { _ in }, publishing: {})
        XCTAssertEqual(recovered, object)
        XCTAssertEqual(transport.recorded.filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/files") == true }.count, 1)
    }
}
