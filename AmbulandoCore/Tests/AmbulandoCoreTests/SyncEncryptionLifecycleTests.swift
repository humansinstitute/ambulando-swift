import XCTest
@testable import AmbulandoCore
@testable import AmbulandoSyncCrypto

/// Creation, key delivery, rotation and encrypted file upload against a fake NStack that stores only wraps, envelopes
/// and sealed blobs (protocol `workspace-sync-encryption-v1`).
final class SyncEncryptionLifecycleTests: XCTestCase {
    /// `SyncEncryption.shared` is process-wide: every test leaves a fresh plaintext instance for the tests after it.
    override func tearDown() async throws {
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        try await super.tearDown()
    }

    final class Server: @unchecked Sendable {
        let lock = NSLock()
        let workspaceId = Fixtures.workspaceId
        var bodies: [String] = []
        var created: [String: Any]?
        var invitation: [String: Any]?
        var keyPosts: [[String: Any]] = []
        var rotations: [[String: Any]] = []
        var rotationRequired = false
        var epoch = 1
        var missing: [String] = []
        var members: [(npub: String, kind: String)] = []
        var objects: [String: (blob: Data?, size: Int, sha: String?, completed: Bool)] = [:]
        var prepareBody: [String: Any]?
        let bobNpub = "npub1gekhljh9v0jukzdq6xrshdvqx3yqgctc0xs5jjw0yg597xaw8uns47vduw"

        func handler() -> StubTransport.Handler {
            { [self] request in
                let path = request.url!.path
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
                lock.withLock { if let b = request.httpBody { bodies.append(String(decoding: b, as: UTF8.self)) } }
                let base = "/api/v4/flightdeck-pg/workspaces"
                switch (request.httpMethod!, path) {
                case ("POST", base + "/sync-encrypted"):
                    lock.withLock { created = body }
                    return (201, ["workspace_id": body?["workspace_id"] as Any, "encryption": ["enabled": true, "protocol": "nstack-sync-v1", "epoch": 1, "rotation_required": false],
                                  "initial_scope_id": UUID().uuidString.lowercased(), "initial_channel_id": UUID().uuidString.lowercased(), "created": true, "replayed": false])
                case ("GET", base + "/\(workspaceId)/me"):
                    return (200, ["membership": ["role": "owner"]])
                case ("POST", base + "/\(workspaceId)/members"):
                    guard let member = body?["member_npub"] as? String else { return (400, [:]) }
                    lock.withLock { missing = [member] }
                    return (201, ["actor": ["npub": member, "kind": "agent"]])
                case ("POST", base + "/\(workspaceId)/sync-encryption/invites"):
                    lock.withLock { invitation = body }
                    return (201, ["invite": ["invite_id": body?["invite_id"] as Any]])
                case ("POST", _) where path.hasSuffix("/redeem"):
                    guard let invitation, let proof = body?["proof"], body?.count == 1,
                          let event = try? JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: proof)),
                          event.pubkey == invitation["proof_pubkey"] as? String, SignatureVerifier.verify(event) else { return (404, [:]) }
                    return (200, ["workspace_id": workspaceId, "redemption": invitation.merging(["wrapper_npub": TestKeys.npub]) { $1 }])
                case ("GET", base + "/\(workspaceId)/sync-encryption"):
                    return lock.withLock { (200, ["enabled": true, "protocol": "nstack-sync-v1", "epoch": epoch, "rotation_required": rotationRequired,
                                                  "members_missing_key": missing, "my_keys": [] as [Any]]) }
                case ("POST", base + "/\(workspaceId)/sync-encryption/keys"):
                    lock.withLock { keyPosts.append(body ?? [:]); missing = [] }
                    return (200, ["epoch": body?["epoch"] as Any, "stored": []])
                case ("POST", base + "/\(workspaceId)/sync-encryption/rotate"):
                    lock.withLock { rotations.append(body ?? [:]); epoch = (body?["epoch"] as? Int) ?? epoch; rotationRequired = false }
                    return (200, ["epoch": epoch])
                case ("GET", base + "/\(workspaceId)/members"):
                    return lock.withLock { (200, ["members": members.map { ["actor": ["actor_id": UUID().uuidString.lowercased(), "npub": $0.npub, "kind": $0.kind, "display_name": "Member"]] }]) }
                case ("POST", base + "/\(workspaceId)/storage/prepare"):
                    let id = UUID().uuidString.lowercased()
                    lock.withLock { prepareBody = body; objects[id] = (nil, body?["size_bytes"] as? Int ?? 0, nil, false) }
                    return (200, ["object_id": id, "upload_url": "https://tower.example/api/v4/storage/\(id)", "is_public": false])
                default: break
                }
                if path.hasPrefix("/api/v4/storage/") {
                    let parts = path.split(separator: "/").map(String.init)
                    let id = parts[3]
                    if request.httpMethod == "PUT", let b64 = body?["base64_data"] as? String {
                        lock.withLock { objects[id]?.blob = Data(base64Encoded: b64) }
                        return (200, ["ok": true])
                    }
                    if request.httpMethod == "POST", parts.last == "complete" {
                        lock.withLock { objects[id]?.completed = true; objects[id]?.sha = body?["sha256_hex"] as? String }
                        return (200, ["completed_at": "2026-12-18T00:00:00Z"])
                    }
                    if request.httpMethod == "GET", parts.count == 4 {
                        return lock.withLock {
                            guard let o = objects[id] else { return (404, ["code": "not_found"]) }
                            var meta: [String: Any] = ["id": id, "size_bytes": o.blob?.count ?? o.size, "is_public": false]
                            if o.completed { meta["completed_at"] = "2026-12-18T00:00:00Z"; meta["sha256_hex"] = o.sha as Any }
                            return (200, meta)
                        }
                    }
                }
                return (404, ["code": "not_found"])
            }
        }
    }

    func setup() async throws -> (ChatHarness, Server, TowerClient, WorkspaceKeyScope) {
        let h = try await ChatHarness.make()
        let server = Server()
        h.transport.setHandler(server.handler())
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: MemoryWorkspaceKeyStorage()))
        let origin = try TowerOrigin("https://tower.example")
        return (h, server, TowerClient(origin: origin, transport: h.transport, signer: h.identity),
                WorkspaceKeyScope(origin: origin, signerNpub: TestKeys.npub, workspaceId: Fixtures.workspaceId))
    }

    func testCreateSendsOnlyANeutralRequestAndAWrapOfTheKey() async throws {
        let (h, server, client, _) = try await setup()
        let created = try await SyncEncryptionAdmin.createWorkspace(client: client, appNpub: nil, identity: h.identity, signerNpub: TestKeys.npub)
        let body = try XCTUnwrap(server.created)
        XCTAssertEqual(body["name"] as? String, "Workspace")
        XCTAssertEqual(body["initial_channel_name"] as? String, "general")
        let keys = try XCTUnwrap(body["keys"] as? [[String: String]])
        XCTAssertEqual(keys.map { $0["npub"] }, [TestKeys.npub])
        // The wrap opens to the key this device keeps, and the key itself never appears on the wire.
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: TestKeys.npub, workspaceId: created.workspaceId)
        let kept = try await SyncEncryption.shared.keyring.key(epoch: 1, scope: scope)
        let unwrapped = try await WorkspaceKeyWrap.unwrap(keys[0]["wrapped_key"]!, epoch: 1, workspaceId: created.workspaceId, wrapperNpub: TestKeys.npub, identity: h.identity, signerNpub: TestKeys.npub)
        XCTAssertEqual(unwrapped, kept)
        XCTAssertFalse(server.bodies.joined().contains(kept.hex))
        XCTAssertFalse(server.bodies.joined().contains(SyncCipher.base64url(kept)))
        let encrypted = await SyncEncryption.shared.isEncrypted(scope)
        XCTAssertTrue(encrypted)
    }

    func testPartialAgentEnrolmentRequiresConfirmedKeyDeliveryAndPreservesExistingWrap() async throws {
        let (h, server, _, scope) = try await setup()
        let agent = server.bobNpub
        server.members = [(agent, "agent")]
        server.missing = [agent, try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64)))]
        do {
            _ = try await h.sync.addLocalAgentMember(h.connection, h.workspace, agentNpub: agent)
            XCTFail("Owner does not have the workspace key yet")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Key delivery")) }
        try await SyncEncryption.shared.keyring.install(key: SyncCipher.randomKey(), epoch: 1, scope: scope)
        for _ in 0..<2 {
            _ = try await h.sync.addLocalAgentMember(h.connection, h.workspace, agentNpub: agent)
        }
        XCTAssertEqual(h.transport.recorded.filter { $0.httpMethod == "POST" }.map { $0.url!.lastPathComponent }, ["keys"])
        XCTAssertEqual((server.keyPosts.first?["keys"] as? [[String: String]])?.compactMap { $0["npub"] }, [agent])
    }

    func testAdministrationAddsAgentThenPublishesKeyImmediately() async throws {
        let (h, server, _, scope) = try await setup()
        try await SyncEncryption.shared.keyring.install(key: SyncCipher.randomKey(), epoch: 1, scope: scope)
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: h.transport)
        try await manager.administer(h.connection, h.workspace, command: .addMember(npub: server.bobNpub, kind: "agent"))
        let posts = h.transport.recorded.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(posts.map { $0.url!.lastPathComponent }, ["members", "keys"])
        XCTAssertEqual((server.keyPosts.first?["keys"] as? [[String: String]])?.first?["npub"], server.bobNpub)
    }

    func testInviteSecretNeverLeavesDeviceAndRedemptionPublishesSelfWrap() async throws {
        let (h, server, client, scope) = try await setup()
        let key = SyncCipher.randomKey()
        try await SyncEncryption.shared.keyring.install(key: key, epoch: 1, scope: scope)
        let invite = try await SyncInvite.issue(client: client, workspaceId: scope.workspaceId, appNpub: Fixtures.appNpub,
                                                identity: h.identity, signerNpub: TestKeys.npub)
        let derived = try SyncInvite.deriveKeys(secret: invite.secret, workspaceId: scope.workspaceId, inviteId: invite.inviteId)
        let ring = WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage())
        SyncEncryption.useForTesting(SyncEncryption(keyring: ring, flagStorage: MemoryWorkspaceKeyStorage()))
        try await SyncInvite.redeem(invite, client: client, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        let recovered = try await ring.key(epoch: 1, scope: scope)
        XCTAssertEqual(recovered, key)
        XCTAssertEqual(server.keyPosts.count, 1)
        let wire = server.bodies.joined() + h.transport.recorded.map { $0.url!.absoluteString }.joined()
        for privateBytes in [key, invite.secret, derived.proofSecret, derived.wrapSecret] {
            XCTAssertFalse(wire.contains(privateBytes.hex))
            XCTAssertFalse(wire.contains(SyncCipher.base64url(privateBytes)))
        }
    }

    func testNewMemberReceivesEveryRetainedEpoch() async throws {
        let (h, server, client, scope) = try await setup()
        let ring = SyncEncryption.shared.keyring
        try await ring.install(key: SyncCipher.randomKey(), epoch: 1, scope: scope)
        try await ring.install(key: SyncCipher.randomKey(), epoch: 2, scope: scope)
        server.epoch = 2; server.missing = [server.bobNpub]
        let served = try await SyncEncryptionAdmin.deliverKeys(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        XCTAssertEqual(served, [server.bobNpub])
        XCTAssertEqual(server.keyPosts.compactMap { $0["epoch"] as? Int }.sorted(), [1, 2])
        // Bob can open each wrap with his own secret and the wrapper's npub, and gets the same keys.
        let bobSecret = Data(hex: String(repeating: "22", count: 32))!
        let conversation = try NIP44.conversationKey(secret: bobSecret, peer: NostrKeys.publicKeyHex(npub: TestKeys.npub)!)
        for post in server.keyPosts {
            let epoch = post["epoch"] as! Int
            let wrapped = ((post["keys"] as! [[String: String]])[0])["wrapped_key"]!
            let text = String(decoding: try NIP44.decrypt(wrapped, key: conversation), as: UTF8.self)
            let expected = try await ring.key(epoch: epoch, scope: scope)
            XCTAssertEqual(try SyncCipher.parseWrapPlaintext(text, workspaceId: Fixtures.workspaceId, epoch: epoch), expected)
        }
    }

    func testRotationCoversExactlyTheRemainingMembersAndAgents() async throws {
        let (h, server, client, scope) = try await setup()
        let ring = SyncEncryption.shared.keyring
        let old = SyncCipher.randomKey()
        try await ring.install(key: old, epoch: 1, scope: scope)
        server.rotationRequired = true
        let agent = server.bobNpub
        server.members = [(TestKeys.npub, "person"), (agent, "agent")]
        let next = try await SyncEncryptionAdmin.rotateIfRequired(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, identity: h.identity, signerNpub: TestKeys.npub)
        XCTAssertEqual(next, 2)
        let post = try XCTUnwrap(server.rotations.first)
        XCTAssertEqual(post["expected_epoch"] as? Int, 1)
        XCTAssertEqual(Set((post["keys"] as! [[String: String]]).compactMap { $0["npub"] }), [TestKeys.npub, agent])
        let kept2 = try await ring.key(epoch: 2, scope: scope)
        XCTAssertNotEqual(kept2, old)
        let kept1 = try await ring.key(epoch: 1, scope: scope)
        XCTAssertEqual(kept1, old, "historical read keys are retained")
        let current = try await ring.currentEpoch(scope: scope)
        XCTAssertEqual(current, 2)
    }

    func testEncryptedUploadUsesNeutralPrepareAndSealedBlob() async throws {
        let (h, server, client, scope) = try await setup()
        try await SyncEncryption.shared.keyring.install(key: SyncCipher.randomKey(), epoch: 1, scope: scope)
        try await SyncEncryption.shared.record(.init(enabled: true, epoch: 1, rotationRequired: false, membersMissingKey: []), scope: scope)
        let marker = "FILE-MARKER-9d1e"
        let bytes = Data((marker + String(repeating: "x", count: 1000)).utf8)
        let id = try await TowerAPI(client: client).storeEncrypted(workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, bytes: bytes, scope: scope, prepared: nil) { _ in }
        XCTAssertEqual(server.prepareBody?.keys.sorted(), ["content_type", "file_name", "size_bytes"])
        XCTAssertEqual(server.prepareBody?["file_name"] as? String, "nstack-sync.bin")
        XCTAssertEqual(server.prepareBody?["content_type"] as? String, "application/octet-stream")
        let blob = try XCTUnwrap(server.objects[id]?.blob)
        XCTAssertNil(blob.range(of: Data(marker.utf8)))
        XCTAssertEqual(blob.count, bytes.count + 40)
        XCTAssertEqual(server.objects[id]?.sha, SHA256Hex.of(blob))
        let opened = try await SyncEncryption.shared.keyring.openBlob(blob, objectId: id, scope: scope)
        XCTAssertEqual(opened, bytes)
        _ = h
    }
}
