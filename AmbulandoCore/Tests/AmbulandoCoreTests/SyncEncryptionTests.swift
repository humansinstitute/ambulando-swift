import Foundation
import Testing
@testable import AmbulandoCore
@testable import AmbulandoSyncCrypto

/// Vectors from NStack `workspace-sync-encryption-v1` (test-only keys; public values).
@Suite struct SyncEncryptionTests {
    static let workspace = "6f1f7c2e-3b4a-4c5d-8e9f-0a1b2c3d4e5f"
    static let channel = "11111111-2222-4333-8444-555555555555"
    static let message = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    static let object = "99999999-8888-4777-8666-555555555555"
    var key1: Data { vkey }
    let nonce = Data(repeating: 7, count: 12)
    let scope = WorkspaceKeyScope(origin: "https://nstack.example", signerNpub: "npub1x", workspaceId: SyncEncryptionTests.workspace)
    let marker = "SECRET-MARKER-7f3a"
    var ct1: String { (obj("message")["envelope"] as! [String: Any])["ct"] as! String }

    var ctx: SyncEncryptionContext { .message(workspaceId: Self.workspace, epoch: 1, channelId: Self.channel, messageId: Self.message) }

    func ring(epochs: [Int] = [1]) async throws -> WorkspaceKeyring {
        let ring = WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage())
        for e in epochs { try await ring.install(key: SyncCipher.randomKey(), epoch: e, scope: scope) }
        try await ring.noteCurrent(epoch: epochs.max()!, scope: scope)
        return ring
    }

    // MARK: shared vectors (verbatim NStack fixture, never hand-copied values)

    nonisolated(unsafe) static let vectors: [String: Any] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/workspace-sync-encryption-v1-vectors.json")
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }()
    func obj(_ key: String) -> [String: Any] { Self.vectors[key] as! [String: Any] }
    func str(_ o: [String: Any], _ k: String) -> String { o[k] as! String }
    var vkey: Data { Data(hex: Self.vectors["workspace_key_epoch_1_hex"] as! String)! }

    @Test func fixtureIsTheNStackContract() {
        #expect(Self.vectors["contract"] as? String == "workspace-sync-encryption-v1")
        #expect(Self.vectors["workspace_id"] as? String == Self.workspace)
    }

    @Test func messageVectorMatchesNStack() throws {
        let m = obj("message")
        let context = SyncEncryptionContext(workspaceId: str(Self.vectors, "workspace_id"), epoch: m["epoch"] as! Int, type: str(m, "type"), context: str(m, "context"))
        #expect(String(decoding: context.aad, as: UTF8.self) == str(m, "aad_utf8"))
        #expect(context.aad.hex == str(m, "aad_hex"))
        let plain = Data(str(m, "plaintext_utf8").utf8)
        #expect(try SyncPayload.message(body: "VECTOR-MARKER hello é 🙂") == plain)
        let expected = m["envelope"] as! [String: Any]
        let env = try SyncCipher.seal(plain, key: vkey, context: context, nonce: Data(hex: str(m, "nonce_hex")))
        #expect(env.object["nonce"] as? String == expected["nonce"] as? String && env.ct == expected["ct"] as? String)
        #expect(env.canonicalJSON == str(m, "canonical_envelope_json"))
        #expect(env.sha256Hex == str(m, "envelope_sha256"))
        #expect(env.signedBody == str(m, "signed_body"))
        #expect(try SyncCipher.open(try SyncEnvelope(json: expected), key: vkey, context: context) == plain)
    }

    @Test func negativeVectorsFailAuthentication() throws {
        let m = obj("message"), n = obj("negative")
        let env = try SyncEnvelope(json: m["envelope"])
        let nonce = SyncCipher.fromBase64url(env.nonce)!, ct = SyncCipher.fromBase64url(env.ct)!
        // The fixture's wrong AADs are checked as raw bytes against what our context produces, and must not open the ciphertext.
        let wrongEpoch = SyncEncryptionContext(workspaceId: Self.workspace, epoch: 2, type: "message", context: str(m, "context"))
        let wrongType = SyncEncryptionContext(workspaceId: Self.workspace, epoch: 1, type: "doc", context: str(m, "context"))
        #expect(wrongEpoch.aad.hex == str(n, "wrong_epoch_aad_hex"))
        #expect(wrongType.aad.hex == str(n, "wrong_type_aad_hex"))
        for bad in [wrongEpoch, wrongType] {
            #expect(throws: SyncEncryptionError.self) { try SyncCipher.openRaw(nonce: nonce, ciphertextAndTag: ct, key: vkey, context: bad) }
        }
    }

    @Test func everyRecordTypeVectorMatchesNStack() throws {
        let rows = Self.vectors["record_types"] as! [[String: Any]]
        #expect(Set(rows.map { $0["type"] as! String }) == ["task", "comment", "reaction", "profile", "filemeta", "thread", "folder", "doc"])
        for row in rows {
            let type = str(row, "type")
            let context = SyncEncryptionContext(workspaceId: Self.workspace, epoch: row["epoch"] as! Int, type: type, context: str(row, "context"))
            #expect(String(decoding: context.aad, as: UTF8.self) == str(row, "aad_utf8"), "aad \(type)")
            let plain = Data(str(row, "plaintext_utf8").utf8)
            let want = row["envelope"] as! [String: Any]
            let env = try SyncCipher.seal(plain, key: vkey, context: context, nonce: Data(repeating: 7, count: 12))
            #expect(env.ct == want["ct"] as? String && env.nonce == want["nonce"] as? String, "seal \(type)")
            #expect(try SyncCipher.open(try SyncEnvelope(json: want), key: vkey, context: context) == plain, "open \(type)")
            // The same envelope under another record type must not open.
            let other = SyncEncryptionContext(workspaceId: Self.workspace, epoch: 1, type: type == "task" ? "doc" : "task", context: str(row, "context"))
            #expect(throws: SyncEncryptionError.self) { try SyncCipher.open(try SyncEnvelope(json: want), key: vkey, context: other) }
        }
    }

    @Test func fileBlobVectorMatchesNStack() throws {
        let f = obj("file_blob")
        let plain = Data(str(f, "plaintext_utf8").utf8)
        let blob = try SyncCipher.sealBlob(plain, key: vkey, workspaceId: Self.workspace, epoch: 1, objectId: str(f, "context"), nonce: Data(repeating: 7, count: 12))
        #expect(blob.hex == str(f, "blob_hex"))
        #expect(try SyncCipher.blobEpoch(blob) == 1)
        #expect(try SyncCipher.openBlob(Data(hex: str(f, "blob_hex"))!, key: vkey, workspaceId: Self.workspace, objectId: str(f, "context")) == plain)
        #expect(throws: SyncEncryptionError.self) { try SyncCipher.openBlob(blob, key: vkey, workspaceId: Self.workspace, objectId: Self.channel) }
    }

    @Test func keyWrapVectorOpensAndSealsIdentically() throws {
        let w = obj("key_wrap"), alice = obj("alice"), bob = obj("bob")
        let aliceSecret = Data(hex: str(alice, "secret_key_hex"))!, bobSecret = Data(hex: str(bob, "secret_key_hex"))!
        let plain = SyncCipher.wrapPlaintext(workspaceId: Self.workspace, epoch: 1, key: vkey)
        #expect(plain == str(w, "plaintext_utf8"))
        let sealKey = try NIP44.conversationKey(secret: aliceSecret, peer: NostrKeys.publicKeyHex(npub: str(bob, "npub"))!)
        #expect(try NIP44.encrypt(Data(plain.utf8), key: sealKey, nonce: Data(hex: str(w, "nip44_nonce_hex"))) == str(w, "wrapped_key"))
        let openKey = try NIP44.conversationKey(secret: bobSecret, peer: NostrKeys.publicKeyHex(npub: str(alice, "npub"))!)
        let text = String(decoding: try NIP44.decrypt(str(w, "wrapped_key"), key: openKey), as: UTF8.self)
        #expect(try SyncCipher.parseWrapPlaintext(text, workspaceId: Self.workspace, epoch: 1) == vkey)
        #expect(throws: SyncEncryptionError.wrapFailed) { try SyncCipher.parseWrapPlaintext(text, workspaceId: Self.workspace, epoch: 2) }
        #expect(throws: SyncEncryptionError.wrapFailed) { try SyncCipher.parseWrapPlaintext(text, workspaceId: Self.object, epoch: 1) }
    }

    @Test func inviteVectorDerivesTheSameKeysAndProofTags() throws {
        let i = obj("invite")
        let keys = try SyncInvite.deriveKeys(secret: Data(hex: str(i, "secret_hex"))!, workspaceId: Self.workspace, inviteId: str(i, "invite_id"))
        #expect(keys.wrapPubkey == str(i, "wrap_pubkey") && keys.proofPubkey == str(i, "proof_pubkey"))
        #expect(keys.wrapSecret != keys.proofSecret)
        let tags = SyncInvite.proofTags(workspaceId: Self.workspace, inviteId: str(i, "invite_id"), actorNpub: str(i, "redeemer_npub"))
        #expect(tags == i["proof_event_tags"] as! [[String]])
        let event = try SyncInvite.signProof(keys: keys, workspaceId: Self.workspace, inviteId: str(i, "invite_id"), actorNpub: str(i, "redeemer_npub"))
        #expect(event.kind == i["proof_event_kind"] as! Int && event.content == "" && event.pubkey == keys.proofPubkey && SignatureVerifier.verify(event))
        #expect(throws: SyncEncryptionError.self) { try SyncInvite.deriveKeys(secret: Data(count: 31), workspaceId: Self.workspace, inviteId: str(i, "invite_id")) }
    }

    @Test func contextAndBase64urlAreStrictLikeNStack() throws {
        let key = SyncCipher.randomKey()
        for bad in [SyncEncryptionContext(workspaceId: "not-a-uuid", epoch: 1, type: "message", context: "c"),
                    SyncEncryptionContext(workspaceId: Self.workspace, epoch: 1, type: "bogus", context: "c"),
                    SyncEncryptionContext(workspaceId: Self.workspace, epoch: 1, type: "message", context: ""),
                    SyncEncryptionContext(workspaceId: Self.workspace, epoch: 1, type: "message", context: "a\nb")] {
            #expect(throws: SyncEncryptionError.self) { try SyncCipher.seal(Data("x".utf8), key: key, context: bad) }
        }
        #expect(SyncCipher.fromBase64url("AAAA=") == nil)          // padding
        #expect(SyncCipher.fromBase64url("A+A/") == nil)           // standard alphabet
        #expect(SyncCipher.fromBase64url("AAAAA") == nil)          // length % 4 == 1
        #expect(SyncCipher.fromBase64url("AB") == nil)             // non-zero trailing bits
        #expect(SyncCipher.fromBase64url("AA") == Data([0]))
    }

    // MARK: behaviour

    @Test func randomNonceDiffers() throws {
        let a = try SyncCipher.seal(Data("x".utf8), key: key1, context: ctx), b = try SyncCipher.seal(Data("x".utf8), key: key1, context: ctx)
        #expect(a.nonce != b.nonce && a.ct != b.ct)
    }

    @Test func tamperAndMalformedRejected() throws {
        var env = try SyncCipher.seal(Data("payload".utf8), key: key1, context: ctx)
        env = SyncEnvelope(epoch: 1, nonce: env.nonce, ct: String(env.ct.dropLast()) + (env.ct.hasSuffix("A") ? "B" : "A"))
        #expect(throws: SyncEncryptionError.self) { try SyncCipher.open(env, key: key1, context: ctx) }
        for bad: Any? in [nil, "x", ["v": 1], ["v": 1, "alg": "A256GCM", "epoch": 1, "nonce": "AAAA", "ct": "AAAA"],
                          ["v": 1, "alg": "A256GCM", "epoch": 1, "nonce": "BwcHBwcHBwcHBwcH", "ct": ct1, "extra": 1],
                          ["v": 1, "alg": "none", "epoch": 1, "nonce": "BwcHBwcHBwcHBwcH", "ct": ct1]] {
            #expect(throws: SyncEncryptionError.malformedEnvelope) { try SyncEnvelope(json: bad) }
        }
    }

    @Test func missingKeyWaitsAndNeverFallsBack() async throws {
        let ring = try await ring()
        let env = try await ring.seal(Data(marker.utf8), type: "message", context: "\(Self.channel):\(Self.message)", scope: scope)
        let empty = WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage())
        await #expect(throws: SyncEncryptionError.keyMissing(epoch: 1)) { _ = try await empty.open(env, type: "message", context: "\(Self.channel):\(Self.message)", scope: scope) }
        await #expect(throws: SyncEncryptionError.keyMissing(epoch: 0)) { _ = try await empty.seal(Data(marker.utf8), type: "message", context: "c", scope: scope) }
        #expect(!env.canonicalJSON.contains(marker))
    }

    @Test func rotationKeepsHistoryAndRejectsStaleWrites() async throws {
        let ring = try await ring()
        let c = "\(Self.channel):\(Self.message)"
        let old = try await ring.seal(Data(marker.utf8), type: "message", context: c, scope: scope)
        try await ring.install(key: SyncCipher.randomKey(), epoch: 2, scope: scope)
        try await ring.noteCurrent(epoch: 2, scope: scope)
        #expect(try await ring.open(old, type: "message", context: c, scope: scope) == Data(marker.utf8))
        await #expect(throws: SyncEncryptionError.staleEpoch(envelope: 1, current: 2)) { try await ring.requireCurrent(epoch: old.epoch, scope: scope) }
        #expect(try await ring.seal(Data(marker.utf8), type: "message", context: c, scope: scope).epoch == 2)
        #expect(try await ring.noteCurrent(epoch: 1, scope: scope) == 2)
    }

    @Test func installRefusesDifferentKeyForKnownEpoch() async throws {
        let ring = try await ring()
        await #expect(throws: SyncEncryptionError.invalidKey) { try await ring.install(key: SyncCipher.randomKey(), epoch: 1, scope: scope) }
    }

    @Test func scopesAreIsolated() async throws {
        let ring = try await ring()
        let other = WorkspaceKeyScope(origin: scope.origin, signerNpub: scope.signerNpub, workspaceId: UUID().uuidString)
        #expect(await !ring.hasKey(epoch: 1, scope: other))
        let otherOrigin = WorkspaceKeyScope(origin: "https://other.example", signerNpub: scope.signerNpub, workspaceId: scope.workspaceId)
        #expect(await !ring.hasKey(epoch: 1, scope: otherOrigin))
    }

    @Test func blobRingRoundTripLeavesNoMarker() async throws {
        let ring = try await ring()
        let bytes = Data((marker + String(repeating: "z", count: 5000)).utf8)
        let sealed = try await ring.sealBlob(bytes, objectId: Self.object, scope: scope)
        #expect(sealed.range(of: Data(marker.utf8)) == nil)
        #expect(try await ring.openBlob(sealed, objectId: Self.object, scope: scope) == bytes)
        await #expect(throws: SyncEncryptionError.self) { _ = try await ring.openBlob(sealed, objectId: Self.channel, scope: scope) }
    }
}
