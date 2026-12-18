import Foundation

/// A workspace epoch key wrapped for one member with NIP-44 v2. The server stores and returns the wrap and never the key.
public enum WorkspaceKeyWrap {
    public static func wrap(key: Data, epoch: Int, workspaceId: String, to recipientNpub: String, identity: IdentityService, signerNpub: String) async throws -> String {
        guard key.count == 32, let peer = NostrKeys.publicKeyHex(npub: recipientNpub), let me = NostrKeys.publicKeyHex(npub: signerNpub) else { throw SyncEncryptionError.wrapFailed }
        let plain = SyncCipher.wrapPlaintext(workspaceId: workspaceId, epoch: epoch, key: key)
        do { return try await identity.nip44(.encrypt(peer: peer, plaintext: plain), expectedPublicKey: me) } catch { throw SyncEncryptionError.wrapFailed }
    }

    /// `wrapperNpub` comes from the server's `my_keys` entry. Workspace id and epoch inside must match the request.
    public static func unwrap(_ wrapped: String, epoch: Int, workspaceId: String, wrapperNpub: String, identity: IdentityService, signerNpub: String) async throws -> Data {
        guard let peer = NostrKeys.publicKeyHex(npub: wrapperNpub), let me = NostrKeys.publicKeyHex(npub: signerNpub) else { throw SyncEncryptionError.wrapFailed }
        let text: String
        do { text = try await identity.nip44(.decrypt(peer: peer, payload: wrapped), expectedPublicKey: me) } catch { throw SyncEncryptionError.wrapFailed }
        return try SyncCipher.parseWrapPlaintext(text, workspaceId: workspaceId, epoch: epoch)
    }
}
