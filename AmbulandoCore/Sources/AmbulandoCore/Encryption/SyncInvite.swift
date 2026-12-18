import Foundation
import P256K

/// Out-of-band invitations (contract section 4.10). The inviter's random 32-byte secret never reaches NStack: it is shared
/// privately, and both sides derive two independent secp256k1 key pairs from it. NStack stores only the public keys and
/// the wraps. Neither derived key is an account or workspace signer.
public enum SyncInvite {
    public static let proofKind = 33361
    public static let proofProtocol = "nstack-sync-v1-invite"

    public struct Keys: Sendable, Equatable {
        public let wrapSecret: Data
        public let wrapPubkey: String
        public let proofSecret: Data
        public let proofPubkey: String
    }

    public static func deriveKeys(secret: Data, workspaceId: String, inviteId: String) throws -> Keys {
        guard secret.count == 32, isLowerUUID(workspaceId), isLowerUUID(inviteId) else { throw SyncEncryptionError.invalidKey }
        func derive(_ label: String) throws -> (Data, String) {
            let key = NIP44.hmac(secret, Data("nstack-sync-v1-invite-\(label)\n\(workspaceId)\n\(inviteId)".utf8))
            let pub = try P256K.Schnorr.PrivateKey(dataRepresentation: key).xonly.bytes
            return (key, Data(pub).hex)
        }
        let wrap = try derive("wrap"), proof = try derive("proof")
        return Keys(wrapSecret: wrap.0, wrapPubkey: wrap.1, proofSecret: proof.0, proofPubkey: proof.1)
    }

    public static func proofTags(workspaceId: String, inviteId: String, actorNpub: String) -> [[String]] {
        [["protocol", proofProtocol], ["workspace_id", workspaceId], ["invite_id", inviteId], ["actor_npub", actorNpub]]
    }

    /// The redemption proof: a kind 33361 event with empty content signed by the invite's proof key for exactly this actor.
    public static func signProof(keys: Keys, workspaceId: String, inviteId: String, actorNpub: String, createdAt: Int = Int(Date().timeIntervalSince1970)) throws -> NostrEvent {
        let template = NostrEventTemplate(kind: proofKind, tags: proofTags(workspaceId: workspaceId, inviteId: inviteId, actorNpub: actorNpub), content: "", createdAt: createdAt)
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: keys.proofSecret)
        let id = NostrSerialization.eventId(pubkey: keys.proofPubkey, template: template)
        var digest = Array(Data(hex: id)!)
        var aux = Array(SyncCipher.randomKey())
        let signature = try key.signature(message: &digest, auxiliaryRand: &aux)
        return NostrEvent(id: id, pubkey: keys.proofPubkey, created_at: createdAt, kind: proofKind, tags: template.tags, content: "", sig: Data(signature.dataRepresentation).hex)
    }

    static func isLowerUUID(_ value: String) -> Bool { UUID(uuidString: value) != nil && value == value.lowercased() }
}

extension SyncInvite {
    /// Transfer privately. Never serialize this value into a request or a workspace record.
    public struct Invitation: Sendable {
        public let workspaceId: String
        public let inviteId: String
        public let secret: Data

        public init(workspaceId: String, inviteId: String, secret: Data) {
            self.workspaceId = workspaceId
            self.inviteId = inviteId
            self.secret = secret
        }
    }

    public static func issue(client: TowerClient, workspaceId: String, appNpub: String,
                             identity: IdentityService, signerNpub: String) async throws -> Invitation {
        try await identity.requireSigner(npub: signerNpub)
        let sync = SyncEncryption.shared
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspaceId)
        let state = try await sync.refresh(client: client, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
        guard state.enabled, !state.rotationRequired, let current = state.epoch else { throw SyncEncryptionError.checking }
        let invite = Invitation(workspaceId: workspaceId, inviteId: UUID().uuidString.lowercased(), secret: SyncCipher.randomKey())
        let keys = try deriveKeys(secret: invite.secret, workspaceId: workspaceId, inviteId: invite.inviteId)
        guard let recipient = NostrKeys.npub(publicKeyHex: keys.wrapPubkey) else { throw SyncEncryptionError.invalidKey }
        var wraps: [[String: Any]] = []
        for epoch in 1...current {
            let key = try await sync.keyring.key(epoch: epoch, scope: scope)
            let wrapped = try await WorkspaceKeyWrap.wrap(key: key, epoch: epoch, workspaceId: workspaceId, to: recipient,
                                                          identity: identity, signerNpub: signerNpub)
            wraps.append(["epoch": epoch, "wrapped_key": wrapped])
        }
        let body = try JSONSerialization.data(withJSONObject: ["invite_id": invite.inviteId, "wrap_pubkey": keys.wrapPubkey,
                                                               "proof_pubkey": keys.proofPubkey, "wraps": wraps])
        let data = try await client.request(method: "POST", path: TowerAPI.base(workspaceId) + "/sync-encryption/invites",
                                            appNpub: appNpub, jsonBody: body)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (reply["invite"] as? [String: Any])?["invite_id"] as? String == invite.inviteId else {
            throw TowerError.malformed("encrypted invitation")
        }
        return invite
    }

    public static func redeem(_ invite: Invitation, client: TowerClient, appNpub: String,
                              identity: IdentityService, signerNpub: String) async throws {
        try await identity.requireSigner(npub: signerNpub)
        let workspace = invite.workspaceId
        let keys = try deriveKeys(secret: invite.secret, workspaceId: workspace, inviteId: invite.inviteId)
        let proof = try signProof(keys: keys, workspaceId: workspace, inviteId: invite.inviteId, actorNpub: signerNpub)
        let base = try TowerAPI.base(workspace) + "/sync-encryption"
        let data = try await client.request(method: "POST", path: base + "/invites/" + invite.inviteId + "/redeem",
                                            appNpub: appNpub, jsonBody: JSONSerialization.data(withJSONObject: ["proof": proof.jsonObject]))
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["workspace_id"] as? String == workspace, let result = reply["redemption"] as? [String: Any],
              result["invite_id"] as? String == invite.inviteId, result["wrap_pubkey"] as? String == keys.wrapPubkey,
              let wrapper = result["wrapper_npub"] as? String, let peer = NostrKeys.publicKeyHex(npub: wrapper),
              let wraps = result["wraps"] as? [[String: Any]], !wraps.isEmpty else { throw SyncEncryptionError.wrapFailed }
        let conversation = try NIP44.conversationKey(secret: keys.wrapSecret, peer: peer)
        let scope = WorkspaceKeyScope(origin: client.origin, signerNpub: signerNpub, workspaceId: workspace)
        let sync = SyncEncryption.shared
        await sync.rejectedPlaintext(scope)
        let opened = try wraps.map { row -> (Int, Data) in
            guard let epoch = row["epoch"] as? Int, let wrapped = row["wrapped_key"] as? String else { throw SyncEncryptionError.wrapFailed }
            let plain = try NIP44.decrypt(wrapped, key: conversation)
            return (epoch, try SyncCipher.parseWrapPlaintext(String(decoding: plain, as: UTF8.self), workspaceId: workspace, epoch: epoch))
        }
        guard opened.map({ $0.0 }).sorted() == Array(1...opened.count) else { throw SyncEncryptionError.wrapFailed }
        for (epoch, key) in opened {
            try await sync.keyring.install(key: key, epoch: epoch, scope: scope)
            let wrapped = try await WorkspaceKeyWrap.wrap(key: key, epoch: epoch, workspaceId: workspace, to: signerNpub,
                                                          identity: identity, signerNpub: signerNpub)
            let body = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "keys": [["npub": signerNpub, "wrapped_key": wrapped]]])
            _ = try await client.request(method: "POST", path: base + "/keys", appNpub: appNpub, jsonBody: body)
        }
        _ = try await sync.refresh(client: client, workspaceId: workspace, appNpub: appNpub, identity: identity, signerNpub: signerNpub)
    }
}
