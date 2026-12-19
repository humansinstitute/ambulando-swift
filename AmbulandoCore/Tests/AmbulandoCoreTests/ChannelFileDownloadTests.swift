import XCTest
@testable import AmbulandoCore

private struct ChannelFileTransport: HTTPTransport {
    let file: FileRecord
    let bytes: Data
    let changed: Bool
    let corrupt: Bool

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        _ = try decodeAuthorization(request)
        if url.path.hasSuffix("/sync-encryption") {
            return (Fixtures.json(["enabled": false]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let hash = SHA256Hex.of(bytes)
        if url.path.hasSuffix("/files/" + file.id) {
            var row = try XCTUnwrap(JSONSerialization.jsonObject(with: file.raw) as? [String: Any])
            if changed { row["storage_object_id"] = UUID().uuidString }
            row["object"] = ["storage_object": ["size_bytes": bytes.count, "sha256_hex": hash]]
            return (Fixtures.json(["file": row]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertTrue(url.path.hasSuffix("/channels/\(file.channelId)/objects/\(file.storageObjectId!)"))
        let offset = request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=0-") == true ? 0 : Multipart.part
        let end = min(offset + Multipart.part, bytes.count)
        let interval = "\(offset)-\(end - 1)"
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=" + interval)
        var body = bytes.subdata(in: offset..<end)
        if corrupt { body[0] ^= 1 }
        return (body, HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: [
            "Content-Range": "bytes " + interval + "/\(bytes.count)", "X-Wingman-Sha256": hash
        ])!)
    }
}

final class ChannelFileDownloadTests: XCTestCase {
    func testLargeSparseExportUsesMultipleRangesAndOriginalCacheKey() async throws {
        let chat = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: chat.directory) }
        let boundary = try WorkspaceBoundary(connection: chat.connection, workspace: chat.workspace)
        let file = try FileRecord(raw: Fixtures.json([
            "workspace_id": boundary.workspaceId, "channel_id": Fixtures.channel1, "id": UUID().uuidString,
            "storage_object_id": UUID().uuidString, "current_version_id": UUID().uuidString,
            "current_version": NSNull(), "row_version": 2, "display_name": "large.mp4"
        ]))
        let bytes = Data(repeating: 0xff, count: Multipart.part) + Data([1, 2, 3])
        let transport = ChannelFileTransport(file: file, bytes: bytes, changed: false, corrupt: false)
        let sync = WorkspaceSync(store: chat.store, engine: chat.engine, identity: chat.identity,
                                 transport: transport, boundary: boundary)
        let cache = FileCache(root: chat.directory.appendingPathComponent("cache"))
        let result = try await sync.fileForExport(chat.connection, chat.workspace, file: file, cache: cache)
        XCTAssertEqual(cache.cached(file), result)
        XCTAssertEqual(try Data(contentsOf: result), bytes)
    }

    func testSparseListUsesSignedBinaryTransferAndRejectsReplacementAndCorruption() async throws {
        let chat = try await ChatHarness.make()
        defer { try? FileManager.default.removeItem(at: chat.directory) }
        let boundary = try WorkspaceBoundary(connection: chat.connection, workspace: chat.workspace)
        let file = try FileRecord(raw: Fixtures.json([
            "workspace_id": boundary.workspaceId, "channel_id": Fixtures.channel1, "id": UUID().uuidString,
            "storage_object_id": UUID().uuidString, "current_version_id": UUID().uuidString,
            "current_version": NSNull(), "row_version": 1, "display_name": "example.mp4"
        ]))
        let bytes = Data([0, 0, 0, 16, 102, 116, 121, 112, 255, 254])
        for (changed, corrupt) in [(false, false), (true, false), (false, true)] {
            let transport = ChannelFileTransport(file: file, bytes: bytes, changed: changed, corrupt: corrupt)
            let sync = WorkspaceSync(store: chat.store, engine: chat.engine, identity: chat.identity,
                                     transport: transport, boundary: boundary)
            let api = sync.api(origin: try TowerOrigin(boundary.origin))
            do {
                let result = try await sync.largeDownload(file, api: api)
                let url = try XCTUnwrap(result)
                defer { try? FileManager.default.removeItem(at: url) }
                XCTAssertFalse(changed || corrupt)
                XCTAssertEqual(try Data(contentsOf: url), bytes)
            } catch FileTransferError.integrity where changed {
                continue
            } catch where corrupt {
                XCTAssertEqual(error as? FreshCoreError, Multipart.invalid)
            }
        }
    }
}
