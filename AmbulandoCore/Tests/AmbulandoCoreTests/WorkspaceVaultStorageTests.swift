#if os(macOS)
import Foundation
import Security
import XCTest
@testable import AmbulandoCore

final class WorkspaceVaultStorageTests: XCTestCase {
    func testMissingPreviouslyPopulatedFlagRejectsDisabledProbe() async throws {
        for imported in [false, true] {
            let dir = temporaryDirectory("missing-flag")
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("vault.json")
            let vault = MacIdentityVaultStore(vaultURL: url, bundleIdentifier: "fixture",
                vaultSecretService: "personal", sessionService: "session", backgroundReadService: "reader",
                wrappingKeys: SyntheticWrappingKeyStore(loginKey: Data(repeating: 2, count: 32),
                    status: .loginKeychainOnly(bundleIdentifier: "fixture", reason: "test"))).vault
            let reader = SyntheticLegacyKeychainReader()
            let flags = WorkspaceVaultStorage(service: WorkspaceVaultStorage.flags, vault: vault, reader: reader)
            let scope = WorkspaceKeyScope(origin: "https://example.test", signerNpub: "owner", workspaceId: "one")
            let account = scope.prefix + "|sync-encrypted"
            let value = Data("1".utf8)
            if imported {
                reader.set(flags.service, account, data: value)
                XCTAssertEqual(try flags.read(account: account), value)
            } else {
                try flags.write(value, account: account)
            }
            var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            doc["entries"] = [String: Any]()
            try JSONSerialization.data(withJSONObject: doc).write(to: url)
            let sync = SyncEncryption(keyring: WorkspaceKeyring(storage: MemoryWorkspaceKeyStorage()), flagStorage: flags)
            do {
                try await sync.record(.init(enabled: false, epoch: nil, rotationRequired: false,
                                            membersMissingKey: []), scope: scope)
                XCTFail("Damaged flag permitted plaintext")
            } catch LocalVaultError.corruptedVault { }
            let gated = await sync.isEncrypted(scope)
            XCTAssertTrue(gated)
        }
    }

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
    func testFailedCurrentRecoveryRejectsDisabledProbeAcrossRestart() async throws {
        let dir = temporaryDirectory("failed-current")
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = FakeEncryptedTower()
        server.epoch = 2 // Only the historical key is delivered.
        let (h, scope) = try await harness(server)
        let client = TowerClient(origin: try TowerOrigin(h.connection.origin), transport: h.transport, signer: h.identity)
        let wrapping = SyntheticWrappingKeyStore(loginKey: Data(repeating: 97, count: 32),
            status: .loginKeychainOnly(bundleIdentifier: "fixture", reason: "test"))
        func launch() -> SyncEncryption {
            let vault = MacIdentityVaultStore(vaultURL: dir.appendingPathComponent("vault.json"),
                bundleIdentifier: "fixture", vaultSecretService: "personal", sessionService: "session",
                backgroundReadService: "reader", wrappingKeys: wrapping).vault
            let reader = SyntheticLegacyKeychainReader()
            reader.setOverride(WorkspaceVaultStorage.keys, scope.prefix + "|current", result: .interactionDenied(errSecAuthFailed))
            let keys = WorkspaceVaultStorage(service: WorkspaceVaultStorage.keys, vault: vault, reader: reader)
            return SyncEncryption(keyring: WorkspaceKeyring(storage: keys),
                flagStorage: WorkspaceVaultStorage(service: WorkspaceVaultStorage.flags, vault: vault, reader: reader))
        }
        let sync = launch()
        do {
            _ = try await sync.refresh(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub,
                                       identity: h.identity, signerNpub: TestKeys.npub)
            XCTFail("Missing current delivery accepted")
        } catch is LegacyWorkspaceKeyDenied { }

        h.transport.setHandler { _ in (200, ["enabled": false]) }
        for restarted in [false, true] {
            let session = restarted ? launch() : sync
            do {
                _ = try await session.probe(client: client, workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub,
                                            identity: h.identity, signerNpub: TestKeys.npub)
                XCTFail("Disabled probe accepted, restarted=\(restarted)")
            } catch SyncEncryptionError.checking { }
            let gated = await session.isEncrypted(scope)
            XCTAssertTrue(gated, "restarted=\(restarted)")
        }
    }

    func testDeniedLegacyEpochQueuesUntilVerifiedDelivery() async throws {
        let dir = temporaryDirectory("workspace-outbox")
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = FakeEncryptedTower()
        server.epoch = 2
        let delivered = Data(repeating: 7, count: 32)
        let (h, scope) = try await harness(server)
        let wrapping = SyntheticWrappingKeyStore(loginKey: Data(repeating: 97, count: 32),
            status: .loginKeychainOnly(bundleIdentifier: "fixture", reason: "test"))
        let vault = MacIdentityVaultStore(vaultURL: dir.appendingPathComponent("vault.json"),
            bundleIdentifier: "fixture", vaultSecretService: "personal", sessionService: "session",
            backgroundReadService: "reader", wrappingKeys: wrapping).vault
        let reader = SyntheticLegacyKeychainReader()
        let keys = WorkspaceVaultStorage.keys
        let account = scope.prefix + "|epoch|2"
        reader.set(keys, account, data: delivered)
        reader.setOverride(keys, account, result: .interactionDenied(errSecInteractionNotAllowed))
        reader.setOverride(keys, scope.prefix + "|current", result: .interactionDenied(errSecAuthFailed))
        let historical = scope.prefix + "|epoch|1"
        reader.set(keys, historical, data: Data(repeating: 0x42, count: 32))
        let ring = WorkspaceKeyring(storage: WorkspaceVaultStorage(service: keys, vault: vault, reader: reader))
        do {
            try await ring.install(key: delivered, epoch: 2, scope: scope)
            XCTFail("Ordinary installation bypassed legacy denial")
        } catch is LegacyWorkspaceKeyDenied { }
        SyncEncryption.useForTesting(SyncEncryption(keyring: ring,
            flagStorage: WorkspaceVaultStorage(service: WorkspaceVaultStorage.flags, vault: vault, reader: reader)))
        _ = try await h.outbox.send(text: marker, mentions: [], target: h.target(),
                                    connection: h.connection, workspace: h.workspace)
        try await until {
            (try? await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub).first?.state) == .retrying
        }
        XCTAssertEqual(server.lock.withLock { server.postCount }, 0)
        XCTAssertFalse(server.wire.contains(marker))
        XCTAssertFalse(vault.hasEntry(service: keys, account: account))
        XCTAssertFalse(vault.hasEntry(service: keys, account: scope.prefix + "|current"))
        server.lock.withLock { server.keys[2] = delivered }
        try await until(seconds: 20) { server.lock.withLock { server.rows.count == 1 } }
        await h.engine.waitUntilIdle()
        do {
            try await ring.installVerifiedDelivery(key: Data(repeating: 9, count: 32), epoch: 2, scope: scope)
            XCTFail("Conflicting delivery replaced an installed key")
        } catch SyncEncryptionError.invalidKey { }
        XCTAssertEqual(try vault.read(service: keys, account: account), delivered)
        XCTAssertEqual(try vault.read(service: keys, account: scope.prefix + "|current"), Data("2".utf8))
        XCTAssertEqual(try vault.read(service: keys, account: historical), Data(repeating: 0x42, count: 32))
        XCTAssertEqual(reader.readLegacySecret(service: keys, account: historical), .found(Data(repeating: 0x42, count: 32)))
        XCTAssertFalse(server.wire.contains(marker))
        XCTAssertTrue(server.stored.contains("sync_enc"))
        let feed = try await h.store.reader.channelFeed(workspaceId: Fixtures.workspaceId,
                                                        channelId: Fixtures.channel1, limit: 50)
        XCTAssertEqual(feed.map(\.message.body), [marker])
    }
}
#endif
