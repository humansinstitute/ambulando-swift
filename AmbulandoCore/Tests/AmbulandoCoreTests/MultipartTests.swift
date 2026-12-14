import CryptoKit
import Foundation
import XCTest
@testable import AmbulandoCore

private actor PartLedger {
    var parts = [Int: CoreJSON]()
    var active = 0
    var peak = 0
    var completes = 0
    func put(_ n: Int, _ data: Data, _ hash: String, stop: Int?) async throws {
        if let stop, n >= stop { throw URLError(.networkConnectionLost) }
        XCTAssertNil(parts[n])
        XCTAssertLessThanOrEqual(data.count, Multipart.part)
        active += 1
        peak = max(active, peak)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(3))
        parts[n] = .object(["part_number": .integer(Int64(n)), "size_bytes": .integer(Int64(data.count)), "sha256_hex": .string(hash)])
    }
    func complete() { completes += 1 }
}

final class MultipartTests: XCTestCase {
    func test700MiBInterruptedResumeAndDuplicateFinalize() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("source")
        try Data().write(to: url)
        let size = 700 << 20
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        let hash = try SHA256Hex.ofFile(url)
        let ledger = PartLedger()
        @Sendable func status(_ state: String, _ parts: [CoreJSON]) -> CoreJSON {
            .object(["object_id": .string("fixture"), "part_bytes": .integer(Int64(Multipart.part)),
                     "size_bytes": .integer(Int64(size)), "sha256_hex": .string(hash),
                     "state": .string(state), "parts": .array(parts)])
        }
        func run(_ session: CoreJSON, stop: Int? = nil) async throws {
            try await Multipart.run(source: url, size: size, hash: hash, object: "fixture", session: session, put: { n, data, digest, _ in
                try await ledger.put(n, data, digest, stop: stop)
            }, complete: {
                await ledger.complete()
                return status("completed", [])
            }, progress: { XCTAssertLessThanOrEqual($0, size) })
        }
        do { try await run(status("uploading", []), stop: 12); XCTFail() } catch is URLError {}
        let saved = await ledger.parts
        XCTAssertGreaterThan(saved.count, 0)
        let restored = try CoreJSON.parse(status("uploading", Array(saved.values)).canonicalData())
        try await run(restored)
        try await run(status("completed", []))
        let count = await ledger.parts.count, completes = await ledger.completes, peak = await ledger.peak
        XCTAssertEqual(count, 88)
        XCTAssertEqual(completes, 1)
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertEqual(try SHA256Hex.ofFile(url), hash)
    }

    func testExpiredRevokedCorruptAndCancelledNeverFinalize() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("source")
        try Data([1]).write(to: url)
        for state in ["expired", "revoked", "corrupt", "cancelled"] {
            let session: CoreJSON = .object(["object_id": .string("id"), "state": .string(state == "expired" ? state : "uploading"),
                "part_bytes": .integer(Int64(Multipart.part)), "size_bytes": .integer(1), "sha256_hex": .string("hash"),
                "parts": .array(state == "corrupt" ? [.object(["part_number": .integer(1), "size_bytes": .integer(1), "sha256_hex": .string("bad")])] : [])])
            do {
                try await Multipart.run(source: url, size: 1, hash: "hash", object: "id", session: session, put: { _, _, _, _ in
                    if state == "cancelled" { throw CancellationError() }
                    throw FreshCoreError("denied", status: 403)
                }, complete: { XCTFail(); return .null }, progress: { _ in })
                XCTFail()
            } catch is CancellationError { XCTAssertEqual(state, "cancelled") }
            catch let error as FreshCoreError { XCTAssertEqual(error.status, ["corrupt":422,"revoked":403,"expired":410][state]) }
        }
    }

    func testUnavailableEncryptedAndProviderLimitFailClosed() {
        XCTAssertThrowsError(try Multipart.check(nil, size: 1))
        for ready in [false,true] {
            let feature: CoreJSON = .object(["id": .string("app-resource-multipart.v1"), "version": .integer(1),
                "part_bytes": .integer(Int64(Multipart.part)), "max_bytes": .integer(100), "ready": .bool(ready)])
            XCTAssertThrowsError(try Multipart.check(feature, size: 101))
            if ready { XCTAssertNoThrow(try Multipart.check(feature, size: 100)) }
            else { XCTAssertThrowsError(try Multipart.check(feature, size: 100)) }
        }
    }
}

extension MultipartTests {
    private static func application(_ transport: HTTPTransport) async throws -> CoreApplicationClient {
        let schema = try CoreApplicationSchema.bundled()
        let origin = try TowerOrigin("https://fresh.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: backendBoundary) { backendBoundary }
        return try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
    }

    @MainActor func testTenFileRelaunchPauseCancelAndClean() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("original")
        let data = Data(repeating: 7, count: Multipart.part + 1)
        try data.write(to: file)
        let hash = SHA256Hex.of(data)
        let appID = try CoreApplicationSchema.bundled().appNpub
        let transport = StubTransport { request in
            let url = request.url!, path = url.path, last = url.lastPathComponent
            let w = Fixtures.workspaceId
            XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
            if last == "capabilities" {
                return (200, ["contract": "nstack-core-capabilities-v1", "workspace_id": w, "ready": true,
                              "features": [["id":"app-resource-multipart.v1","version":1,"ready":true,
                                            "part_bytes":Multipart.part,"max_bytes":Multipart.limit]]])
            }
            if last == "graph" { return (200, ["workspace_id": w,"app_npub":appID,"access_revision":"1","resources":[]]) }
            if last == "authority" { return (200, ["workspace_id": w,"members":[["npub":TestKeys.npub,"actor_id":Fixtures.channel1]]]) }
            if path.contains("/tables/files/rows/") {
                return (200, ["row":["id":last,"workspace_id":w,"row_version":"1","activity_version":"1","container_id":Fixtures.channel1]])
            }
            if request.httpMethod == "GET" || last == "complete" {
                return (200, ["object_id": last == "complete" ? url.deletingLastPathComponent().lastPathComponent : last,
                              "state":last == "complete" ? "completed" : "uploading", "size_bytes":data.count,
                              "sha256_hex":hash,"part_bytes":Multipart.part,"parts":[]])
            }
            let body = try CoreJSON.parse(request.httpBody!)
            if last == "transaction" { return (200, ["status":"committed","client_mutation_id":body["client_mutation_id"]!.text!]) }
            if last == "multipart" { return (200, ["object_id":body["client_mutation_id"]!.text!]) }
            if last == "parts" {
                let bytes = body["part_number"]?.number == 1 ? data.prefix(Multipart.part) : data.suffix(1)
                return (200, ["url":"https://bucket.example/blob?signature=private",
                              "headers":["x-amz-checksum-sha256":Data(SHA256.hash(data: bytes)).base64EncodedString()]])
            }
            throw URLError(.badURL)
        }
        let app = try await Self.application(transport)
        let store = try LocalStore(directory: dir)
        let gate = WorkspaceActivity(enabled: false)
        let backend = BackgroundTransferTests.ManualBackend()
        let background = BackgroundTransfers(directory: dir, backend: backend)
        await background.activate()
        func open() throws -> TransferQueue {
            try TransferQueue(app: app, store: store, background: background, staging: dir, gate: gate, refresh: {})
        }
        var queue = try open()
        for n in 0...10 { try await queue.enqueue(file, channel: Fixtures.channel1, name: "item-\(n)", type: "text/plain") }
        let ids = queue.items.map(\.id)
        queue.pause(ids[0])
        queue.cancel(ids[10])
        queue = try open()
        XCTAssertEqual(queue.items.first?.state, .paused)
        gate.resume()
        queue.start()
        queue.resume(ids[0])
        var peak = 0
        for _ in 0..<1200 {
            let active = await backend.activeDescriptions()
            peak = max(peak, active.count)
            for key in active { backend.complete(key, status: 200) }
            if queue.items.allSatisfy({ $0.state == .completed || $0.state == .failed }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertLessThanOrEqual(peak, 6)
        XCTAssertEqual(backend.startedCount, 20)
        XCTAssertEqual(queue.items.filter { $0.state == .completed }.count, 10)
        XCTAssertEqual(transport.recorded.filter { $0.url?.lastPathComponent == "complete" }.count, 10)
        XCTAssertTrue(backend.started.allSatisfy { $0.0.value(forHTTPHeaderField: "Authorization") == nil })
        XCTAssertFalse(try String(contentsOf: dir.appendingPathComponent("transfers.json"), encoding: .utf8).contains("signature"))
        queue.clearFinished()
        XCTAssertTrue(try open().items.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("multipart-" + app.boundary.id).path).allSatisfy { $0 == "queue.json" })
    }
}

private struct SeekFixture: HTTPTransport {
    let bytes: Data
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        XCTAssertTrue(SignatureVerifier.verify(try decodeAuthorization(request)))
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Range"))
        let range = header.dropFirst(6).split(separator: "-").compactMap { Int($0) }
        guard range.count == 2 else { throw Multipart.invalid }
        if range.first == 7 {
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        }
        let value = "bytes \(range[0])-\(range[1])/\(bytes.count)"
        return (bytes.subdata(in: range[0]..<(range[1] + 1)), HTTPURLResponse(url: request.url!, statusCode: 206,
                httpVersion: nil, headerFields: ["Content-Range":value])!)
    }
}

extension MultipartTests {
    func testAuthenticatedSeekDownloadAndRevocation() async throws {
        let bytes = Data("0123456789abcdefghijklmnopqrstuvwxyz".utf8)
        let app = try await Self.application(SeekFixture(bytes: bytes))
        let resource = try TransferResource(app: app, table: "files", key: Fixtures.channel1,
            object: Fixtures.workspaceId, hash: SHA256Hex.of(bytes), size: bytes.count)
        let later = try await resource.read(11..<16)
        let earlier = try await resource.read(1..<4)
        XCTAssertEqual(later, Data("bcdef".utf8))
        XCTAssertEqual(earlier, Data("123".utf8))
        let file = try await resource.download()
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        do { _ = try await resource.read(7..<9); XCTFail() }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 403) }
    }
}

extension MultipartTests {
    func testPartialDownloadResumesAndVerifiesBeforeCache() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(repeating: 9, count: Multipart.part + 81)
        let hash = SHA256Hex.of(bytes)
        let app = try await Self.application(SeekFixture(bytes: bytes))
        let store = try LocalStore(directory: dir)
        let service = MultipartService(endpoint: .application(app), store: store,
            background: BackgroundTransfers(directory: dir, backend: BackgroundTransferTests.ManualBackend()))
        let file = FileRecord(workspaceId: Fixtures.workspaceId, id: Fixtures.channel1, scopeId: nil, channelId: Fixtures.channel1,
                              folderId: nil, storageObjectId: Fixtures.workspaceId, displayName: "sample.mp4",
                              contentType: "video/mp4", sizeBytes: bytes.count, sha256: hash, createdAt: "", updatedAt: "")
        _ = try await store.writer.upsertFiles(workspaceId: Fixtures.workspaceId, [file])
        let job = TransferItem(id: UUID().uuidString.lowercased(), boundary: app.boundary.id, channel: file.channelId,
                               name: file.displayName, type: "video/mp4", hash: hash, size: bytes.count,
                               chat: false, object: file.storageObjectId, downloadId: file.id)
        let partial = dir.appendingPathComponent("partial")
        let cache = FileCache(root: dir.appendingPathComponent("cache"))
        try Data(repeating: 1, count: Multipart.part).write(to: partial)
        do { try await service.receive(job, partial: partial, cache: cache, progress: { _ in }); XCTFail() }
        catch let error as FreshCoreError { XCTAssertEqual(error.status, 422) }
        XCTAssertNil(cache.cached(file))
        try bytes.prefix(Multipart.part).write(to: partial)
        try await service.receive(job, partial: partial, cache: cache, progress: { XCTAssertEqual($0, bytes.count) })
        XCTAssertNotNil(cache.cached(file))
    }
}
