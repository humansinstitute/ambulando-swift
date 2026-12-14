import Foundation
import CryptoKit
import XCTest
@testable import AmbulandoCore

final class MultipartAudioTests: XCTestCase {
    @MainActor func testRecordedPGUploadAndTranscriptionReadback() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = try TowerOrigin("https://typed.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let w = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: w)
        let object = UUID().uuidString.lowercased(), note = UUID().uuidString.lowercased()
        let base = "/api/v4/flightdeck-pg/workspaces/" + w.id
        let channel = base + "/channels/" + Fixtures.channel1
        let source = dir.appendingPathComponent("test.m4a")
        let data = Data(repeating: 8, count: 40000)
        try data.write(to: source)
        let digest = Data(SHA256.hash(data: data))
        let transport = StubTransport { request in
            XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
            let path = request.url!.path
            switch path {
            case channel + "/objects/capabilities":
                return (200, ["features":[["id":"app-resource-multipart.v1","version":1,"ready":true,
                                          "part_bytes":Multipart.part,"max_bytes":Multipart.limit]]])
            case channel + "/objects/multipart":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["content_type"]?.text, "audio/mp4")
                return (200, ["object_id":object])
            case channel + "/objects/multipart/" + object, channel + "/objects/multipart/" + object + "/complete":
                return (200, ["state":path.hasSuffix("/complete") ? "completed" : "uploading","object_id":object,
                              "size_bytes":data.count,"sha256_hex":digest.hex,"part_bytes":Multipart.part,"parts":[]])
            case channel + "/objects/multipart/" + object + "/parts":
                return (200, ["url":"https://bucket.example/audio", "headers":["x-amz-checksum-sha256":digest.base64EncodedString()]])
            case channel + "/audio-notes", base + "/audio-notes/" + note:
                if request.httpMethod == "POST" {
                    let input = try CoreJSON.parse(request.httpBody!)
                    XCTAssertEqual(input["storage_object_id"]?.text, object)
                    XCTAssertEqual(input["size_bytes"]?.number, Int64(data.count))
                    XCTAssertEqual(input["thread_id"]?.text, Fixtures.channel1)
                    XCTAssertEqual(input["transcript_status"]?.text, "pending")
                    XCTAssertNil(input["media_encryption"])
                }
                return (200, ["audio_note":["workspace_id":w.id,"channel_id":Fixtures.channel1,"thread_id":Fixtures.channel1,
                                            "storage_object_id":object,"id":note,"transcript_status":"processing"]])
            default: XCTFail("Unexpected audio route"); throw TowerError.unsafePath
            }
        }
        let client = TowerClient(origin: origin, transport: transport, signer: try await makeIdentity())
        let backend = BackgroundTransferTests.ManualBackend()
        let background = BackgroundTransfers(directory: dir, backend: backend)
        await background.activate()
        let queue = try TransferQueue(client: client, boundary: boundary, store: LocalStore(directory: dir),
                                      background: background, staging: dir, gate: WorkspaceActivity(), refresh: { _ in XCTFail() })
        let target = ChatTarget(connectionId: connection.id, workspaceId: w.id, channelId: Fixtures.channel1, threadId: Fixtures.channel1)
        try await queue.publishRecording(source, target: target, duration: 4)
        for _ in 0..<300 {
            for key in await backend.activeDescriptions() { backend.complete(key, status: 200) }
            if queue.items.first?.transcription == "processing" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(item.transcription, "processing")
        let copy = try XCTUnwrap(queue.recordingCopy(item))
        XCTAssertEqual(try SHA256Hex.ofFile(copy), digest.hex)
        let request = try XCTUnwrap(backend.lock.withLock { backend.started.first?.0 })
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-amz-checksum-sha256"), digest.base64EncodedString())
        queue.removeRecordingCopy(item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
