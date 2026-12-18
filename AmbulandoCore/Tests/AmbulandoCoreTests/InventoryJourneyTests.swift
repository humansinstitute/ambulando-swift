#if os(macOS)
import XCTest
@testable import AmbulandoCore

/// In-process test double only. No deployed event type, session protocol or NStack interface is implied.
private struct InventoryFixture {
    let owner: String
    let workspace = "warehouse"
    let installation = UUID()
    let namespace = UUID()
    let publisher = UUID()
    var release = 1
    var allowed = true
    private(set) var count = 7
    private(set) var revision = 3
    private var sessions: [UUID: UUID] = [:]
    private var pending: [UUID: Change] = [:]

    init(owner: String) { self.owner = owner }

    struct Change: Codable, Equatable {
        let workspace: String
        let installation: UUID
        let session: UUID
        let sku: String
        var delta: Int
        let expectedRevision: Int
        let challenge: UUID
        func commitment() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return SHA256Hex.of(try encoder.encode(self))
        }
    }

    mutating func launch(tab: UUID, account: String, scope: String, consent: Bool) -> UUID? {
        sessions[tab] = nil
        guard consent, allowed, account == owner, scope == workspace else { return nil }
        let session = UUID()
        sessions[tab] = session
        return session
    }

    func read(tab: UUID, session: UUID) -> Int? {
        allowed && sessions[tab] == session ? count : nil
    }

    mutating func request(tab: UUID, session: UUID) throws -> Change {
        guard read(tab: tab, session: session) != nil else { throw NSiteFailure.unavailable }
        let change = Change(workspace: workspace, installation: installation, session: session,
                            sku: "TEST", delta: 2, expectedRevision: revision, challenge: UUID())
        pending[change.challenge] = change
        return change
    }

    mutating func apply(tab: UUID, request: Change, approval: NostrEvent?) throws -> Bool {
        guard read(tab: tab, session: request.session) != nil, pending[request.challenge] == request,
              let approval, approval.pubkey == owner, approval.kind == 1, approval.tags.isEmpty,
              SignatureVerifier.verify(approval), approval.content == (try request.commitment()),
              request.expectedRevision == revision else { return false }
        pending[request.challenge] = nil
        count += request.delta
        revision += 1
        return true
    }

    mutating func upgrade(from key: UUID) -> Bool {
        guard allowed, key == publisher else { return false }
        release += 1
        sessions.removeAll()
        pending.removeAll()
        return true
    }
}

final class InventoryJourneyTests: XCTestCase, @unchecked Sendable {
    func testIsolatedInventory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let signer = IdentityService(vaultURL: dir.appendingPathComponent("vault.json"), secrets: MemorySecretStore())
        try await signer.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: NewIdentity.generateSecret()), pin: TestKeys.pin)
        let key = try await signer.publicKeyHex()
        func confirm(_ change: InventoryFixture.Change, approved: Bool) async throws -> NostrEvent? {
            guard approved else { return nil }
            return try await signer.sign(.init(kind: 1, tags: [], content: change.commitment()))
        }
        var backend = InventoryFixture(owner: key)
        let first = UUID(), second = UUID()
        let installation = backend.installation, namespace = backend.namespace
        XCTAssertNil(backend.launch(tab: first, account: key, scope: "warehouse", consent: false))
        XCTAssertNil(backend.launch(tab: first, account: key, scope: "other", consent: true))
        XCTAssertNil(backend.launch(tab: first, account: "other", scope: "warehouse", consent: true))
        let session = try XCTUnwrap(backend.launch(tab: first, account: key, scope: "warehouse", consent: true))
        let observer = try XCTUnwrap(backend.launch(tab: second, account: key, scope: "warehouse", consent: true))
        XCTAssertNil(backend.read(tab: second, session: session))
        let change = try backend.request(tab: first, session: session)
        let stale = try backend.request(tab: second, session: observer)
        let cancelled = try await confirm(change, approved: false)
        XCTAssertFalse(try backend.apply(tab: first, request: change, approval: cancelled))
        XCTAssertEqual(backend.read(tab: second, session: observer), 7)
        let signed = try await confirm(change, approved: true)
        var tampered = change
        tampered.delta = 20
        XCTAssertFalse(try backend.apply(tab: first, request: tampered, approval: signed))
        XCTAssertFalse(try backend.apply(tab: second, request: change, approval: signed))
        XCTAssertTrue(try backend.apply(tab: first, request: change, approval: signed))
        XCTAssertFalse(try backend.apply(tab: first, request: change, approval: signed))
        let late = try await confirm(stale, approved: true)
        XCTAssertFalse(try backend.apply(tab: second, request: stale, approval: late))
        XCTAssertEqual(backend.read(tab: second, session: observer), 9)
        XCTAssertEqual(backend.revision, 4)
        XCTAssertFalse(backend.upgrade(from: UUID()))
        XCTAssertTrue(backend.upgrade(from: backend.publisher))
        XCTAssertNil(backend.read(tab: first, session: session))
        XCTAssertEqual(backend.installation, installation)
        XCTAssertEqual(backend.namespace, namespace)
        let fresh = try XCTUnwrap(backend.launch(tab: first, account: key, scope: "warehouse", consent: true))
        XCTAssertEqual(backend.read(tab: first, session: fresh), 9)
        XCTAssertEqual(backend.revision, 4)
        backend.allowed = false
        XCTAssertNil(backend.read(tab: first, session: fresh))
        XCTAssertFalse(backend.upgrade(from: backend.publisher))
    }
}
#endif
