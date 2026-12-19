#if os(macOS)
import Foundation
import Security
import XCTest
@testable import AmbulandoCore

final class WorkspaceVaultStorageTests: XCTestCase {
    func testSilentImportPreservesLegacyAndNeverReplacesMissingWrappingKey() throws {
        let dir = temporaryDirectory("workspace-recovery")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vault.json")
        let material = Data(repeating: 33, count: 32)
        let wrapping = SyntheticWrappingKeyStore(loginKey: material,
            status: .loginKeychainOnly(bundleIdentifier: "fixture", reason: "test"))
        let vault = MacIdentityVaultStore(vaultURL: url, bundleIdentifier: "fixture",
            vaultSecretService: "personal", sessionService: "session",
            backgroundReadService: "background", wrappingKeys: wrapping).vault
        let reader = SyntheticLegacyKeychainReader()
        let service = WorkspaceVaultStorage.keys
        let storage = WorkspaceVaultStorage(service: service, vault: vault, reader: reader)
        let account = "https://example.test|owner|one|epoch|1"
        let key = Data(repeating: 77, count: 32)
        reader.set(service, account, data: key)
        reader.setOverride(service, account, result: .interactionDenied(errSecAuthFailed))
        XCTAssertThrowsError(try storage.read(account: account))
        XCTAssertFalse(vault.hasEntry(service: service, account: account))
        reader.setOverride(service, account, result: .found(Data([1])))
        XCTAssertThrowsError(try storage.read(account: account))
        XCTAssertFalse(vault.hasEntry(service: service, account: account))
        reader.setOverride(service, account, result: nil)
        XCTAssertEqual(try storage.read(account: account), key)
        let snapshot = try Data(contentsOf: url)
        XCTAssertNil(snapshot.range(of: Data(key.base64EncodedString().utf8)))
        XCTAssertThrowsError(try storage.write(material, account: account))
        wrapping.setKey(nil, for: .loginKeychain)
        reader.clearReadLog()
        XCTAssertThrowsError(try storage.write(material, account: account + "2"))
        XCTAssertThrowsError(try storage.read(account: account))
        XCTAssertNil(wrapping.storedKey(for: .loginKeychain))
        XCTAssertEqual(try Data(contentsOf: url), snapshot)
        wrapping.setKey(material, for: .loginKeychain)
        XCTAssertEqual(try storage.read(account: account), key)
        try storage.delete(account: account)
        XCTAssertNil(try storage.read(account: account))
        XCTAssertTrue(reader.readLog.isEmpty)
        XCTAssertEqual(reader.readLegacySecret(service: service, account: account), .found(key))
    }
}
#endif

#if os(macOS)
extension SyncEncryptedChatTests {
    func testDeniedLegacyEpochQueuesUntilSilentRecovery() async throws {
        let dir = temporaryDirectory("workspace-outbox")
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = FakeEncryptedTower()
        let (h, scope) = try await harness(server)
        let wrapping = SyntheticWrappingKeyStore(loginKey: Data(repeating: 97, count: 32),
            status: .loginKeychainOnly(bundleIdentifier: "fixture", reason: "test"))
        let vault = MacIdentityVaultStore(vaultURL: dir.appendingPathComponent("vault.json"),
            bundleIdentifier: "fixture", vaultSecretService: "personal", sessionService: "session",
            backgroundReadService: "reader", wrappingKeys: wrapping).vault
        let reader = SyntheticLegacyKeychainReader()
        let keys = WorkspaceVaultStorage.keys
        let account = scope.prefix + "|epoch|1"
        reader.set(keys, account, data: try XCTUnwrap(server.keys[1]))
        reader.setOverride(keys, account, result: .interactionDenied(errSecInteractionNotAllowed))
        SyncEncryption.useForTesting(SyncEncryption(keyring: WorkspaceKeyring(storage:
            WorkspaceVaultStorage(service: keys, vault: vault, reader: reader)),
            flagStorage: WorkspaceVaultStorage(service: WorkspaceVaultStorage.flags, vault: vault, reader: reader)))
        _ = try await h.outbox.send(text: marker, mentions: [], target: h.target(),
                                    connection: h.connection, workspace: h.workspace)
        try await until {
            (try? await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub).first?.state) == .retrying
        }
        XCTAssertEqual(server.lock.withLock { server.postCount }, 0)
        XCTAssertFalse(server.wire.contains(marker))
        reader.setOverride(keys, account, result: nil)
        try await until(seconds: 20) { server.lock.withLock { server.rows.count == 1 } }
        await h.engine.waitUntilIdle()
        XCTAssertTrue(vault.hasEntry(service: keys, account: account))
        XCTAssertFalse(server.wire.contains(marker))
        XCTAssertTrue(server.stored.contains("sync_enc"))
        let feed = try await h.store.reader.channelFeed(workspaceId: Fixtures.workspaceId,
                                                        channelId: Fixtures.channel1, limit: 50)
        XCTAssertEqual(feed.map(\.message.body), [marker])
    }
}
#endif
