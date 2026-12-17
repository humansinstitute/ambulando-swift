#if os(macOS)
import Foundation
import XCTest
@testable import AmbulandoCore

final class StreamPlaybackTests: XCTestCase {
    func testPrivateRevisionFallbackAndRetry() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = try TowerOrigin("https://typed.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil,
                                        towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let object = UUID().uuidString.lowercased()
        let version = UUID().uuidString.lowercased()
        let bytes = Data("private movie".utf8)
        let file = FileRecord(workspaceId: workspace.id, id: UUID().uuidString.lowercased(), scopeId: nil,
                              channelId: Fixtures.channel1, folderId: nil, storageObjectId: object, displayName: "movie.mp4",
                              contentType: "video/mp4", sizeBytes: bytes.count, sha256: SHA256Hex.of(bytes),
                              createdAt: "", updatedAt: "", raw: try JSONSerialization.data(withJSONObject: ["current_version_id": version]))
        let transport = StubTransport { _ in (403, Data()) }
        let client = TowerClient(origin: origin, transport: transport, signer: try await makeIdentity(directory: dir))
        let endpoint = TransferEndpoint.channel(client, boundary)
        do {
            _ = try await TransferResource.playbackMedia(endpoint: endpoint, file: file)
            XCTFail("Denied range must fail")
        } catch let error as FreshCoreError { XCTAssertEqual(error.status, 403) }
        XCTAssertEqual(transport.recorded.count, 1)

        for payload in [Data(repeating: 0, count: bytes.count), bytes] {
            transport.setHandler { request in
                XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"), workspace.appNpub)
                if request.url!.path.hasSuffix("/objects/" + object) {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-0")
                    return (404, Data())
                }
                XCTAssertTrue(request.url!.path.hasSuffix("/files/\(file.id)/versions/\(version)/object"))
                return (200, payload)
            }
            do {
                let media = try await TransferResource.playbackMedia(endpoint: endpoint, file: file)
                XCTAssertEqual(payload, bytes)
                let part = try await media.read(2..<7)
                XCTAssertEqual(part, bytes.subdata(in: 2..<7))
            } catch FileTransferError.integrity { XCTAssertNotEqual(payload, bytes) }
        }
        XCTAssertEqual(transport.recorded.count, 5)

        func unversioned(size: Int) -> FileRecord {
            FileRecord(workspaceId: workspace.id, id: file.id, scopeId: nil, channelId: file.channelId,
                       folderId: nil, storageObjectId: object, displayName: file.displayName,
                       contentType: file.contentType, sizeBytes: size, sha256: file.sha256, createdAt: "", updatedAt: "")
        }
        transport.setHandler { request in
            XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
            if request.url!.path.hasSuffix("/objects/" + object) { return (404, Data()) }
            XCTAssertTrue(request.url!.path.hasSuffix("/files/\(file.id)/object"))
            return (200, ["file": ["workspace_id": workspace.id, "channel_id": file.channelId, "id": file.id],
                          "object": ["encoding": "base64", "base64_data": bytes.base64EncodedString()]])
        }
        let current = try await TransferResource.playbackMedia(endpoint: endpoint, file: unversioned(size: bytes.count))
        let complete = try await current.read(0..<bytes.count)
        XCTAssertEqual(complete, bytes)
        do {
            _ = try await TransferResource.playbackMedia(endpoint: endpoint, file: unversioned(size: TowerAPI.maxDownloadBytes + 1))
            XCTFail("Large objects must remain range-only")
        } catch let error as FreshCoreError { XCTAssertEqual(error.status, 404) }
        XCTAssertEqual(transport.recorded.count, 8)
    }
}
#endif
