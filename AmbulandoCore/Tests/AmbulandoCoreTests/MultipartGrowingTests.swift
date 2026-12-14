import AVFoundation
import CryptoKit
import XCTest
@testable import AmbulandoCore

final class MultipartGrowingTests: XCTestCase {
    func testRealEncoderPrefixDecodeAndCrashRecovery() throws {
        for rate in [44100.0, 48000.0] { try RecordingADTS.verify(rate: rate) }
        XCTAssertThrowsError(try RecordingADTS.verify(rate: 16000))
    }

    @MainActor func testPrivateCheckpointRestartAndConfirm() async throws { try await exercise(discard: false) }
    @MainActor func testPrivateCheckpointRestartAndDiscard() async throws { try await exercise(discard: true) }

    @MainActor private func exercise(discard: Bool) async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origin = try TowerOrigin("https://typed.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let w = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil,
                                towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: w)
        let target = ChatTarget(connectionId: connection.id, workspaceId: w.id, channelId: Fixtures.channel1)
        let object = UUID().uuidString.lowercased(), note = UUID().uuidString.lowercased()
        let transport = StubTransport { _ in XCTFail("Unexpected pre-send request"); throw TowerError.unsafePath }
        let client = TowerClient(origin: origin, transport: transport, signer: try await makeIdentity())
        let backend = BackgroundTransferTests.ManualBackend()
        let background = BackgroundTransfers(directory: dir, backend: backend)
        await background.activate()
        let store = try LocalStore(directory: dir)
        func makeQueue() throws -> TransferQueue {
            try TransferQueue(client: client, boundary: boundary, store: store, background: background,
                              staging: dir, gate: WorkspaceActivity(), refresh: { _ in XCTFail() })
        }
        func drain(_ queue: TransferQueue, until done: () -> Bool) async throws {
            for _ in 0..<500 {
                for key in await backend.activeDescriptions() { backend.complete(key, status: 200) }
                if done() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail(queue.items.first?.issue ?? "No progress")
        }
        let queue = try makeQueue()
        let url = try queue.beginBackup(target: target)
        let id = try XCTUnwrap(queue.activeRecording)
        var writer: AVAudioFile? = try RecordingADTS.writer(url, rate: 48000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer!.processingFormat, frameCapacity: 4096))
        buffer.frameLength = 4096
        for i in 0..<4096 { buffer.floatChannelData![0][i] = sin(Float(i) * 0.1) }
        for _ in 0..<64 { try writer!.write(from: buffer) }
        queue.checkpoint(id)
        XCTAssertTrue(transport.recorded.isEmpty)
        for _ in 0..<13000 { try writer!.write(from: buffer) }
        let first = try Data(contentsOf: url).prefix(Multipart.part)
        XCTAssertEqual(first.count, Multipart.part)
        let digest = Data(SHA256.hash(data: first))
        let session: CoreJSON = .object(["object_id": .string(object), "state": .string("uploading"),
            "size_bytes": .null, "sha256_hex": .null, "part_bytes": .integer(Int64(Multipart.part)),
            "max_bytes": .integer(Int64(Multipart.limit)), "parts": .array([])])
        transport.setHandler { request in
            switch request.url!.lastPathComponent {
            case "capabilities":
                return (200, ["features":[["id":"app-resource-multipart.v1","version":1,"ready":true,
                                          "part_bytes":Multipart.part,"max_bytes":Multipart.limit]]])
            case "multipart":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["size_bytes"], .null)
                XCTAssertEqual(input["sha256_hex"], .null)
                XCTAssertEqual(input["content_type"]?.text, "audio/aac")
                return (200, ["object_id": object])
            case object: return (200, try session.canonicalData())
            case "parts":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["part_number"]?.number, 1)
                XCTAssertEqual(input["sha256_hex"]?.text, digest.hex)
                return (200, ["url":"https://bucket.example/audio", "headers":["x-amz-checksum-sha256":digest.base64EncodedString()]])
            default: XCTFail("Private session was sealed or published"); throw TowerError.unsafePath
            }
        }
        queue.checkpoint(id)
        try await drain(queue) { queue.items.first?.state == .paused }
        XCTAssertEqual(queue.items.first?.confirmed, Multipart.part)
        for _ in 0..<24 { try writer!.write(from: buffer) }
        writer = nil
        let audio = try Data(contentsOf: url)
        XCTAssertTrue(audio.starts(with: first))
        XCTAssertGreaterThan(try AVAudioPlayer(contentsOf: url).duration, 600)
        let full = Data(SHA256.hash(data: audio))
        let tail = Data(SHA256.hash(data: audio.dropFirst(Multipart.part)))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0xff, 0xf9]))
        try handle.close()
        queue.endBackup(id)
        let restored = try makeQueue()
        restored.resume(id)
        restored.start()
        XCTAssertEqual(restored.items.first?.state, .paused)
        XCTAssertEqual(restored.liveDraft(for: target)?.id, id)
        let wrong = ChatTarget(connectionId: connection.id, workspaceId: w.id, channelId: Fixtures.channel1, threadId: note)
        XCTAssertNil(restored.liveDraft(for: wrong))
        do { try await restored.confirmBackup(id, target: wrong); XCTFail() } catch {}
        if discard {
            transport.setHandler { request in
                XCTAssertEqual(request.httpMethod, "DELETE")
                XCTAssertEqual(request.url!.lastPathComponent, object)
                return (200, ["state":"aborted"])
            }
            restored.cancel(id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            try await drain(restored) { restored.items.isEmpty }
            XCTAssertEqual(transport.recorded.last?.httpMethod, "DELETE")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            return
        }
        transport.setHandler { request in
            switch request.url!.lastPathComponent {
            case object:
                return (200, ["object_id":object, "state":"uploading", "max_bytes":Multipart.limit, "part_bytes":Multipart.part,
                    "parts":[["part_number":1,"size_bytes":Multipart.part,"sha256_hex":digest.hex]]])
            case "parts":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["part_number"]?.number, 2)
                XCTAssertEqual(input["sha256_hex"]?.text, tail.hex)
                return (200, ["url":"https://bucket.example/audio", "headers":["x-amz-checksum-sha256":tail.base64EncodedString()]])
            case "complete":
                let input = try CoreJSON.parse(request.httpBody!)
                XCTAssertEqual(input["sha256_hex"]?.text, full.hex)
                return (200, ["object_id":object, "state":"completed","size_bytes":audio.count,"sha256_hex":full.hex])
            case "audio-notes", note:
                return (200, ["audio_note":["workspace_id":w.id,"channel_id":target.channelId,
                                            "storage_object_id":object,"id":note,"transcript_status":"processing"]])
            case "capabilities":
                return (200, ["features":[["id":"app-resource-multipart.v1","version":1,"ready":true,
                                          "part_bytes":Multipart.part,"max_bytes":Multipart.limit]]])
            default: XCTFail("Unexpected request"); throw TowerError.unsafePath
            }
        }
        try await restored.confirmBackup(id, target: target)
        try await drain(restored) { restored.items.first?.transcription == "processing" }
        XCTAssertEqual(try SHA256Hex.ofFile(url), full.hex)
        XCTAssertEqual(backend.lock.withLock { backend.started.count }, 2)
        restored.removeRecordingCopy(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
