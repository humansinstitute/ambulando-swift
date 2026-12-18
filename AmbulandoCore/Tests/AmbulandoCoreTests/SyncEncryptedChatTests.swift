import XCTest
@testable import AmbulandoCore

/// A server that behaves like NStack `workspace-sync-encryption-v1` for chat: it keeps only ciphertext envelopes and
/// structure, rejects plaintext content and stale epochs, and records every request body and stored row so tests can
/// scan every surface for planted markers.
final class FakeEncryptedTower: @unchecked Sendable {
    let lock = NSLock()
    let workspaceId = Fixtures.workspaceId
    let channel = Fixtures.channel1
    var epoch = 1
    var keys: [Int: Data] = [1: Data(repeating: 0x42, count: 32)]
    var rows: [[String: Any]] = []
    var bodies: [Data] = []
    var paths: [String] = []
    var postCount = 0
    var staleOnce = false
    var seq = 0
    let aliceSecret = Data(hex: String(repeating: "11", count: 32))!
    let aliceNpub = "npub1fu64hh9hes90w2808n8tjc2ajp5yhddjef0ctx4s7zmsgp6cwx4qgy4eg9"

    var wire: String { lock.withLock { String(decoding: bodies.reduce(Data()) { $0 + $1 + Data("\n".utf8) }, as: UTF8.self) + paths.joined(separator: "\n") } }
    var stored: String { lock.withLock { String(decoding: (try? JSONSerialization.data(withJSONObject: rows)) ?? Data(), as: UTF8.self) } }

    func myKeys() throws -> [[String: Any]] {
        let me = NostrKeys.publicKeyHex(npub: TestKeys.npub)!
        let conversation = try NIP44.conversationKey(secret: aliceSecret, peer: me)
        return try keys.keys.sorted().map { e in
            ["epoch": e, "wrapper_npub": aliceNpub, "created_at": "2026-12-18T00:00:00Z",
             "wrapped_key": try NIP44.encrypt(Data(SyncCipher.wrapPlaintext(workspaceId: workspaceId, epoch: e, key: keys[e]!).utf8), key: conversation)]
        }
    }

    /// A record another key holder posted: sealed with the workspace key, as a real client would.
    func seedSealed(body: String, id: String = UUID().uuidString.lowercased(), epoch: Int = 1) throws {
        let ctx = SyncEncryptionContext.message(workspaceId: workspaceId, epoch: epoch, channelId: channel, messageId: id)
        let env = try SyncCipher.seal(try SyncPayload.message(body: body), key: keys[epoch]!, context: ctx)
        lock.withLock { rows.append(row(id: id, env: env, thread: UUID().uuidString.lowercased())) }
    }

    func row(id: String, env: SyncEnvelope, thread: String) -> [String: Any] {
        seq += 1
        return ["id": id, "workspace_id": workspaceId, "channel_id": channel, "thread_id": thread, "thread_source_message_id": id, "body": "[encrypted]",
                "metadata": ["sync_enc": env.object], "record_state": "active", "row_version": 1, "sender_npub": TestKeys.npub,
                "created_at": String(format: "2026-12-18T09:00:%02d.000Z", seq), "updated_at": "2026-12-18T09:00:00.000Z"]
    }

    func handler() -> StubTransport.Handler {
        { [self] request in
            let url = request.url!, base = "/api/v4/flightdeck-pg/workspaces/\(workspaceId)"
            lock.withLock { paths.append(request.httpMethod! + " " + url.absoluteString); if let b = request.httpBody { bodies.append(b) } }
            let rest = url.path.replacingOccurrences(of: base, with: "")
            if request.httpMethod == "GET", rest == "/sync-encryption" {
                return (200, ["enabled": true, "protocol": "nstack-sync-v1", "epoch": lock.withLock { epoch }, "rotation_required": false,
                              "members_missing_key": [], "my_keys": try myKeys()])
            }
            if request.httpMethod == "GET", rest == "/channels/\(channel)/messages" {
                return lock.withLock { (200, ["messages": rows, "next_cursor": NSNull() as Any]) }
            }
            guard request.httpMethod == "POST", rest == "/channels/\(channel)/messages" else { return (404, ["code": "not_found"]) }
            let object = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            lock.withLock { postCount += 1 }
            let forbidden = ["body", "metadata", "title", "thread_title"].filter { object[$0] != nil }
            if !forbidden.isEmpty { return (422, ["code": "plaintext_write_rejected"]) }
            guard let enc = object["enc"], let env = try? SyncEnvelope(json: enc), let id = object["id"] as? String else { return (422, ["code": "invalid_sync_envelope"]) }
            let (current, stale) = lock.withLock { () -> (Int, Bool) in let s = staleOnce; staleOnce = false; return (epoch, s) }
            if env.epoch != current || stale { return (409, ["code": "stale_encryption_epoch", "current_epoch": current]) }
            guard let wrapper = object["message_signature"] as? [String: Any], let eventObject = wrapper["nostr_event"],
                  let event = try? JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: eventObject)),
                  SignatureVerifier.verify(event), event.content == env.signedBody else { return (400, ["code": "validation_error"]) }
            let thread = UUID().uuidString.lowercased()
            let stored = lock.withLock { () -> [String: Any] in let r = row(id: id, env: env, thread: thread); rows.append(r); return r }
            return (201, ["message": stored, "thread": ["id": thread, "workspace_id": workspaceId, "channel_id": channel, "source_message_id": id,
                                                          "title": "[encrypted]", "record_state": "active", "row_version": 1, "updated_at": "2026-12-18T09:00:00.000Z"]])
        }
    }
}

final class SyncEncryptedChatTests: XCTestCase {
    /// `SyncEncryption.shared` is process-wide: every test leaves a fresh plaintext instance for the tests after it.
    override func tearDown() async throws {
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        try await super.tearDown()
    }

    func until(seconds: Double = 5, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try await Task.sleep(for: .milliseconds(50)) }
        XCTFail("condition not reached")
    }

    let marker = "SECRET-MARKER-c0ffee"

    func harness(_ server: FakeEncryptedTower, keysInstalled: Bool = true) async throws -> (ChatHarness, WorkspaceKeyScope) {
        let h = try await ChatHarness.make()
        h.transport.setHandler(server.handler())
        let sync = SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage())
        SyncEncryption.useForTesting(sync)
        return (h, WorkspaceKeyScope(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId))
    }

    func testSendIsSealedAndReadableLocally() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        _ = try await h.outbox.send(text: "hello \(marker)", mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(server.postCount, 1)
        XCTAssertFalse(server.wire.contains(marker), "no marker in any request body or URL")
        XCTAssertFalse(server.stored.contains(marker), "no marker in the server's rows")
        XCTAssertTrue(server.stored.contains("sync_enc"))
        let feed = try await h.store.reader.channelFeed(workspaceId: Fixtures.workspaceId, channelId: Fixtures.channel1, limit: 50)
        XCTAssertEqual(feed.map(\.message.body), ["hello \(marker)"], "decrypted before the local database")
        let leftover = try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub)
        XCTAssertTrue(leftover.isEmpty)
    }

    func testPullDecryptsOtherMembersMessages() async throws {
        let server = FakeEncryptedTower()
        try server.seedSealed(body: "from a teammate \(marker)")
        let (h, _) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        try await SyncEncryption.shared.probe(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        let page = try await TowerAPI(client: client).messagesPage(workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, channelId: Fixtures.channel1, cursor: nil)
        XCTAssertEqual(page.messages.map(\.body), ["from a teammate \(marker)"])
        XCTAssertFalse(String(decoding: page.messages[0].raw, as: UTF8.self).contains("sync_enc"))
    }

    func testFirstSealedReadProbesByItselfAndLegacyReadsDoNot() async throws {
        let server = FakeEncryptedTower()
        try server.seedSealed(body: "unprobed \(marker)")
        let (h, _) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        let page = try await TowerAPI(client: client).messagesPage(workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, channelId: Fixtures.channel1, cursor: nil)
        XCTAssertEqual(page.messages.map(\.body), ["unprobed \(marker)"], "a sealed record in an unknown workspace is probed, never stored as a placeholder")
        // A legacy workspace's reads make no extra request.
        let legacy = try await ChatHarness.make()
        legacy.tower.seed(channel: Fixtures.channel1, body: "plain")
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        let legacyClient = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: legacy.transport, signer: legacy.identity)
        _ = try await TowerAPI(client: legacyClient).messagesPage(workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, channelId: Fixtures.channel1, cursor: nil)
        XCTAssertFalse(legacy.transport.recorded.contains { $0.url!.path.hasSuffix("/sync-encryption") })
    }

    func testMissingKeyWaitsAndNeverSendsPlaintext() async throws {
        let server = FakeEncryptedTower()
        server.keys = [:]            // this member has no key yet
        server.epoch = 1
        let (h, _) = try await harness(server)
        _ = try await h.outbox.send(text: "waiting \(marker)", mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        try await until { (try? await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub).first?.state) == .retrying }
        await h.engine.cancelAll()
        XCTAssertEqual(server.postCount, 0, "nothing is posted without a key")
        XCTAssertFalse(server.wire.contains(marker))
        let queued = try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub)
        XCTAssertEqual(queued.count, 1)
        XCTAssertNotEqual(queued.first?.state, .failed)
        XCTAssertNil(queued.first?.request, "nothing is frozen without a key")
    }

    func testStaleEpochIsResealedAtCurrentEpoch() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        // The server rotated while this client still believed epoch 1; the client's first send is refused as stale.
        server.keys[2] = Data(repeating: 0x43, count: 32)
        server.epoch = 2
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        try await SyncEncryption.shared.probe(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        server.staleOnce = true
        _ = try await h.outbox.send(text: "rotate \(marker)", mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        try await until(seconds: 20) { server.lock.withLock { server.rows.count } == 1 }
        await h.engine.cancelAll()
        XCTAssertGreaterThanOrEqual(server.postCount, 1)
        XCTAssertFalse(server.wire.contains(marker))
        let epochs = server.lock.withLock { server.rows.compactMap { (($0["metadata"] as? [String: Any])?["sync_enc"] as? [String: Any])?["epoch"] as? Int } }
        XCTAssertEqual(epochs, [2], "history stays readable and new writes use the current epoch")
    }

    func testGateRefusesPlaintextContentWritesInEncryptedWorkspace() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        let base = "/api/v4/flightdeck-pg/workspaces/\(Fixtures.workspaceId)"
        let plain = try JSONSerialization.data(withJSONObject: ["body": marker])
        for (method, path) in [("POST", "/storage/prepare"), ("POST", "/notifications/mark"), ("POST", "/resource-view-states/mark-viewed"), ("POST", "/channels/\(Fixtures.channel1)/messages"), ("POST", "/channels/\(Fixtures.channel1)/tasks"), ("POST", "/comments"), ("PATCH", "/threads/\(Fixtures.channel2)")] {
            do { _ = try await client.exchange(method: method, path: base + path, appNpub: Fixtures.appNpub, jsonBody: plain); XCTFail("sent \(path)") }
            catch let error as SyncEncryptionError { XCTAssertEqual(error, .unsupported) }
        }
        XCTAssertFalse(server.wire.contains(marker))
    }

    func testQueuedTaskFirstWriteAndRetryStayLocal() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        let sender = WriteSender(store: h.store, engine: h.engine, identity: h.identity, transport: h.transport, staging: h.directory)
        let intent = WriteIntent(kind: .taskCreate, targetId: nil, payload: ["channel_id": Fixtures.channel1, "title": marker])
        let item = try await h.store.writer.enqueueWrite(id: UUID().uuidString.lowercased(), connection: h.connection, workspace: h.workspace, intent: intent)
        h.transport.setHandler { _ in (404, ["code": "not_found"]) }
        try await sender.drain(h.connection)
        await h.engine.cancelAll()
        let waiting = try await h.store.reader.writeItem(id: item.id)
        XCTAssertEqual(waiting?.state, .retrying)
        h.transport.setHandler(server.handler())
        try await sender.drain(h.connection)
        let unsupported = try await h.store.reader.writeItem(id: item.id)
        XCTAssertEqual(unsupported?.lastCode, "unsupported_crypto_capability")
        XCTAssertEqual(h.transport.recorded.map { $0.httpMethod }, ["GET", "GET"])
    }

    func testFrozenPlaintextEditIsResealedBeforeFirstPatch() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        let sender = WriteSender(store: h.store, engine: h.engine, identity: h.identity, transport: h.transport, staging: h.directory)
        let id = UUID().uuidString.lowercased()
        let intent = WriteIntent(kind: .messageEdit, targetId: id, payload: ["channel_id": Fixtures.channel1, "body": marker, "row_version": 3])
        let item = try await h.store.writer.enqueueWrite(connection: h.connection, workspace: h.workspace, intent: intent)
        try await h.store.writer.freezeWrite(id: item.id, request: JSONSerialization.data(withJSONObject: ["body": marker]))
        try await sender.drain(h.connection)
        let patch = try XCTUnwrap(h.transport.recorded.first { $0.httpMethod == "PATCH" })
        let body = try XCTUnwrap(patch.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["enc", "message_signature", "row_version"])
        XCTAssertEqual(fields["row_version"] as? Int, 3)
        XCTAssertFalse(server.wire.contains(marker))
    }

    func testKnownEncryptedScopeRefusesDisabledResponseAfterRestart() async throws {
        let server = FakeEncryptedTower()
        let (h, scope) = try await harness(server)
        let flags = MemoryWorkspaceKeyStorage()
        let ring = WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage())
        let client = TowerClient(origin: try TowerOrigin(h.connection.origin), transport: h.transport, signer: h.identity)
        SyncEncryption.useForTesting(SyncEncryption(keyring: ring, flagStorage: flags))
        let encrypted = try await client.encryptedScope(workspaceId: h.workspace.id, appNpub: h.workspace.appNpub)
        XCTAssertEqual(encrypted, scope)
        SyncEncryption.useForTesting(SyncEncryption(keyring: ring, flagStorage: flags))
        h.transport.setHandler { _ in (200, ["enabled": false]) }
        do {
            _ = try await client.request(method: "POST", path: TowerAPI.base(h.workspace.id) + "/tasks", appNpub: h.workspace.appNpub, jsonBody: Data(marker.utf8))
            XCTFail("downgraded")
        } catch let error as SyncEncryptionError { XCTAssertEqual(error, .checking) }
        XCTAssertTrue(h.transport.recorded.allSatisfy { $0.httpMethod == "GET" })
    }

    func testStoragePrepareRejectsNonNeutralMetadata() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin(h.connection.origin), transport: h.transport, signer: h.identity)
        for (name, type) in [(marker, "application/octet-stream"), ("nstack-sync.bin", marker)] {
            let body = try JSONSerialization.data(withJSONObject: ["file_name": name, "content_type": type, "size_bytes": 100])
            do {
                _ = try await client.request(method: "POST", path: TowerAPI.base(h.workspace.id) + "/storage/prepare", appNpub: h.workspace.appNpub, jsonBody: body)
                XCTFail("metadata escaped")
            } catch let error as SyncEncryptionError { XCTAssertEqual(error, .unsupported) }
        }
        XCTAssertFalse(server.wire.contains(marker))
    }

    func testProbeErrorsAndMalformedSuccessNeverPermitFirstWriteOrRetry() async throws {
        let (h, scope) = try await harness(FakeEncryptedTower())
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        let path = try TowerAPI.base(Fixtures.workspaceId) + "/channels/" + Fixtures.channel1 + "/tasks"
        for status in [400, 404, 405, 501, 503, 200] {
            h.transport.setHandler { _ in (status, ["code": "unknown"]) }
            do {
                _ = try await client.exchange(method: "POST", path: path, appNpub: Fixtures.appNpub, jsonBody: Data(marker.utf8))
                XCTFail("sent on uncertain mode")
            } catch let error as SyncEncryptionError { XCTAssertEqual(error, .checking) }
            let cached = await SyncEncryption.shared.isProbed(scope)
            XCTAssertFalse(cached)
        }
        XCTAssertEqual(h.transport.recorded.count, 6)
        XCTAssertTrue(h.transport.recorded.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
    }

    func testPlaintextRejectionDropsFrozenBodyAndReseals() async throws {
        let server = FakeEncryptedTower()
        let (h, _) = try await harness(server)
        let handler = server.handler()
        h.transport.setHandler { request in
            if request.url!.path.hasSuffix("/sync-encryption"), server.lock.withLock({ server.postCount == 0 }) {
                return (200, ["enabled": false])
            }
            return try handler(request)
        }
        _ = try await h.outbox.send(text: marker, mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        try await until(seconds: 20) { server.lock.withLock { server.rows.count == 1 } }
        await h.engine.cancelAll()
        let posts = h.transport.recorded.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(posts.count, 2)
        let retry = try XCTUnwrap(posts.last?.httpBody)
        XCTAssertNotNil(OutboxRequest.sealedEpoch(retry))
        XCTAssertNil(retry.range(of: Data(marker.utf8)))
        XCTAssertFalse(server.stored.contains(marker))
    }

    func testLegacyWorkspaceIsUnchanged() async throws {
        let h = try await ChatHarness.make()          // FakeChatTower explicitly confirms plaintext
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        _ = try await h.outbox.send(text: "plain \(marker)", mentions: [], target: h.target(), connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        let post = try XCTUnwrap(h.tower.recordedPosts.first)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: post.body) as? [String: Any])
        XCTAssertEqual(object["body"] as? String, "plain \(marker)")
        XCTAssertNil(object["enc"])
    }

    func testEditRequestIsSealedWithRevisionTagsAndNoPlaintext() async throws {
        let server = FakeEncryptedTower()
        let (h, scope) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: h.transport, signer: h.identity)
        try await SyncEncryption.shared.probe(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        let id = UUID().uuidString.lowercased()
        let sealed = try await SyncEncryption.shared.sealedMessageRequest(
            workspaceId: Fixtures.workspaceId, channelId: Fixtures.channel1, messageId: id, threadId: nil, createThread: false, clientRequestId: id,
            body: "edited \(marker)", metadata: [:], mentions: [], attachmentObjectIds: [], revision: (expectedRowVersion: 3, next: 4),
            scope: scope, signer: h.identity)
        let text = String(decoding: sealed.request, as: UTF8.self)
        XCTAssertFalse(text.contains(marker))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sealed.request) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["enc", "row_version", "message_signature"])
        XCTAssertEqual(object["row_version"] as? Int, 3)
        let env = try SyncEnvelope(json: object["enc"])
        let wrapper = try XCTUnwrap(object["message_signature"] as? [String: Any])
        let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(wrapper["nostr_event"])))
        XCTAssertEqual(event.content, env.signedBody, "the signature covers the envelope hash")
        XCTAssertTrue(event.tags.contains(["message_id", id]) && event.tags.contains(["revision", "4"]))
        let key = try await SyncEncryption.shared.keyring.key(epoch: env.epoch, scope: scope)
        let plain = try SyncCipher.open(env, key: key, context: .message(workspaceId: Fixtures.workspaceId, epoch: env.epoch, channelId: Fixtures.channel1, messageId: id))
        XCTAssertEqual(try SyncPayload.parseMessage(plain).body, "edited \(marker)")
    }
}
