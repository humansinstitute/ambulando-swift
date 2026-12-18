#if os(macOS)
import XCTest
@testable import AmbulandoCore

final class NSiteTests: XCTestCase, @unchecked Sendable {
    func testLocalOnly() throws {
        for input in ["inventory%E3%80%82ambulando", "inventory.ambulando%EF%BC%8E", "inventory.ambulando%09", "Inventory.Ambulando", "inventory.ambulando.", "a..ambulando", "bad@inventory.ambulando",
                      "a%2Eambulando", "a.ambulando:123", "a.ambulando/flight-deck"] {
            let url = try XCTUnwrap(URL(string: "https://" + input))
            XCTAssertTrue(NSiteAddress.reserved(url), input)
            XCTAssertNil(BrowserURLPolicy.typedAddress(input))
            XCTAssertNil(BrowserURLPolicy.origin(of: url))
            XCTAssertEqual(BrowserURLPolicy.decide(url, mainFrame: false), .refuse(NSiteAddress.recovery))
        }
        XCTAssertEqual(NSiteAddress.alias(URL(string: "https://inventory.ambulando")!), "inventory")
        XCTAssertNil(NSiteAddress.alias(URL(string: "https://inventory.ambulando/other")!))
        XCTAssertNotNil(BrowserURLPolicy.typedAddress("example.com/inventory.ambulando"))
        XCTAssertNotNil(BrowserURLPolicy.typedAddress("https://news.ambulando.example/"))
    }

    func testRelaySample() throws {
        guard let path = ProcessInfo.processInfo.environment["NSITE_FIXTURE"] else { throw XCTSkip("Optional live sample") }
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let site = try PublicNSite(event: event, scope: "sample")
        XCTAssertNotNil(site.files["/index.html"])
    }

    func testVerificationAndAtomicReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let signer = IdentityService(vaultURL: dir.appendingPathComponent("vault.json"), secrets: MemorySecretStore())
        try await signer.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: Data(repeating: 0x31, count: 32)), pin: TestKeys.pin)
        let store = PublicSiteStore(root: dir)
        let first = Data("one".utf8), second = Data("two".utf8)
        let index = ["path", "/index.html", SHA256Hex.of(first)]
        let name = ["d", "inventory"]
        let now = Int(Date().timeIntervalSince1970)
        func signed(_ tags: [[String]], _ timestamp: Int = 100, kind: Int = 35128) async throws -> NostrEvent {
            try await signer.sign(.init(kind: kind, tags: tags, content: "", createdAt: now - 101 + timestamp))
        }
        for tags in [[index], [name,index,index], [name,index,["path","/../a.js",index[2]]],
                     [name,index,["path","/%2e/a.js",index[2]]], [name,index,["x","bad","aggregate"]]] {
            let invalid = try await signed(tags)
            XCTAssertThrowsError(try PublicNSite(event: invalid, scope: "a"))
        }
        let root = try await signed([index], kind: 15128)
        XCTAssertNil(try PublicNSite(event: root, scope: "a").site)
        let expired = try await signed([name,index,["expiration",String(now - 1)]], 90)
        XCTAssertThrowsError(try PublicNSite(event: expired, scope: "a"))
        let ancient = try await signed([name,index], 201 - now)
        do { try await store.install(PublicNSite(event: ancient, scope: "a")) { _ in first }; XCTFail() }
        catch NSiteFailure.stale {}
        // Seed the disk state as it would appear after passage of time.
        let historical = try PublicNSite(event: ancient, scope: "history")
        let saved = dir.appendingPathComponent(SHA256Hex.of("history"))
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        let pin = saved.appendingPathComponent(historical.id + ".json")
        try JSONEncoder().encode(ancient).write(to: pin)
        try await store.install(historical) { _ in first }
        try JSONEncoder().encode(expired).write(to: pin)
        let visible = await store.list(scope: "history")
        XCTAssertTrue(visible.isEmpty)
        let replacement = try await signed([name,index],101)
        try await store.install(PublicNSite(event: replacement, scope: "history")) { _ in first }
        let restored = await store.list(scope: "history")
        XCTAssertEqual(restored.first?.event.id, replacement.id)
        let event = try await signed([name,index])
        let forged = NostrEvent(id: event.id, pubkey: event.pubkey, created_at: event.created_at, kind: 35128, tags: event.tags, content: "changed", sig: event.sig)
        XCTAssertThrowsError(try PublicNSite(event: forged, scope: "a"))
        let old = try PublicNSite(event: event, scope: "a")
        XCTAssertNotEqual(old.id, try PublicNSite(event: event, scope: "b").id)
        try await store.install(old) { _ in first }
        try await store.install(old) { _ in XCTFail("unexpected download"); return first }
        let update = try await signed([name,index,["path","/a.css",SHA256Hex.of(second)]], 101)
        let next = try PublicNSite(event: update, scope: "a")
        XCTAssertEqual(old.id, next.id)
        do { try await store.install(next) { _ in first }; XCTFail() } catch NSiteFailure.invalid {}
        do {
            try await store.install(next, startup: { _ in throw NSiteFailure.unavailable }) { hash in
                XCTAssertEqual(hash, SHA256Hex.of(second))
                return second
            }
            XCTFail()
        } catch NSiteFailure.unavailable {}
        let big = Data(repeating: 1, count: 7 * 1024 * 1024)
        let hash = SHA256Hex.of(big)
        let repeated = try await signed([name, ["path","/index.html",hash]] + (1...4).map { ["path","/a\($0).css",hash] }, 101)
        do { try await store.install(PublicNSite(event: repeated, scope: "a")) { _ in big }; XCTFail() }
        catch NSiteFailure.invalid {}
        let original = try await store.assets(old)
        XCTAssertEqual(original["/index.html"], first)
        try await store.install(next) { _ in XCTFail("already staged"); return second }
        let activeOld = await store.active(old)
        XCTAssertFalse(activeOld)
        let other = IdentityService(vaultURL: dir.appendingPathComponent("other.json"), secrets: MemorySecretStore())
        try await other.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: NewIdentity.generateSecret()), pin: TestKeys.pin)
        let collision = try await other.sign(.init(kind: 35128, tags: [name,index], content: ""))
        let candidate = try PublicNSite(event: collision, scope: "a")
        XCTAssertEqual(candidate.alias, next.alias)
        XCTAssertNotEqual(candidate.id, next.id)
        try await store.install(candidate) { _ in first }
        do { try await store.install(old) { _ in first }; XCTFail() } catch NSiteFailure.stale {}
        let reopened = PublicSiteStore(root: dir)
        let a = await reopened.list(scope: "a"), b = await reopened.list(scope: "b")
        XCTAssertEqual(Set(a.map(\.event.id)), [update.id,collision.id])
        XCTAssertTrue(b.isEmpty)
        let bytes = try await reopened.assets(next)
        XCTAssertEqual(bytes["/a.css"], second)
    }
}
#endif
