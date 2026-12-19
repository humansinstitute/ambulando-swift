import Foundation
import P256K
import Testing
@testable import AmbulandoSyncCrypto

@Suite struct AmbulandoSyncCryptoTests {
    @Test func nip44StrictRoundTripAndTypedErrorOnTamper() throws {
        let aliceSecret = Data(repeating: 0x11, count: 32)
        let bobSecret = Data(repeating: 0x22, count: 32)
        let alicePub = SyncCryptoHex.encode(Data(try P256K.Schnorr.PrivateKey(dataRepresentation: aliceSecret).xonly.bytes))
        let bobPub = SyncCryptoHex.encode(Data(try P256K.Schnorr.PrivateKey(dataRepresentation: bobSecret).xonly.bytes))

        let ab = try NIP44.conversationKey(secret: aliceSecret, peer: bobPub)
        let ba = try NIP44.conversationKey(secret: bobSecret, peer: alicePub)
        #expect(ab == ba)

        let payload = try NIP44.encryptStrict("shared target check", key: ab)
        #expect(try NIP44.decryptStrict(payload, key: ba) == "shared target check")

        #expect(throws: NIP44Error.self) { try NIP44.decryptStrict("#" + payload.dropFirst(), key: ba) }
        #expect(throws: NIP44Error.self) { try NIP44.conversationKey(secret: aliceSecret, peer: "not-hex") }
        #expect(throws: NIP44Error.self) { try NIP44.encryptStrict("", key: ab) }
    }

    @Test func syncCipherRoundTripAndAADBinding() throws {
        let workspace = "6f1f7c2e-3b4a-4c5d-8e9f-0a1b2c3d4e5f"
        let channel = "11111111-2222-4333-8444-555555555555"
        let message = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let key = SyncCipher.randomKey()
        let context = SyncEncryptionContext.message(workspaceId: workspace, epoch: 1, channelId: channel, messageId: message)
        let plain = try SyncPayload.message(body: "hello encrypted")
        let envelope = try SyncCipher.seal(plain, key: key, context: context)
        let opened = try SyncCipher.open(envelope, key: key, context: context)
        #expect(try SyncPayload.parseMessage(opened).body == "hello encrypted")

        let wrongContext = SyncEncryptionContext.message(workspaceId: workspace, epoch: 1, channelId: channel, messageId: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        #expect(throws: SyncEncryptionError.authenticationFailed) {
            try SyncCipher.open(envelope, key: key, context: wrongContext)
        }

        let wrapText = SyncCipher.wrapPlaintext(workspaceId: workspace, epoch: 2, key: key)
        #expect(try SyncCipher.parseWrapPlaintext(wrapText, workspaceId: workspace, epoch: 2) == key)
        #expect(throws: SyncEncryptionError.wrapFailed) {
            try SyncCipher.parseWrapPlaintext(wrapText, workspaceId: workspace, epoch: 1)
        }
    }
}
