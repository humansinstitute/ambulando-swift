import XCTest
@testable import AmbulandoCore

private actor PrivateService: HTTPTransport {
    var items = [String: AgentMailbox.Item]()
    var offline = true
    var interrupt = true
    func reconnect() { offline = false }
    func misbindRecords() {
        for item in items.values {
            let snapshot = item.key.hasPrefix("s_")
            items[item.key] = .init(key: snapshot ? item.key : "e_" + String(repeating: "0", count: 60),
                                    revision: snapshot ? "2" : item.revision,
                                    ciphertext: item.ciphertext, updated_at: item.updated_at)
        }
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !offline else { throw URLError(.notConnectedToInternet) }
        let url = try XCTUnwrap(request.url)
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        let event = try JSONDecoder().decode(NostrEvent.self, from: XCTUnwrap(Data(base64Encoded: String(header.dropFirst(6)))))
        XCTAssertEqual(event.tags, NIP98.tags(url: url, method: request.httpMethod!, body: request.httpBody))
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        if let body = request.httpBody {
            let fields = try JSONDecoder().decode([String:String].self, from: body)
            let key = url.lastPathComponent
            XCTAssertEqual(fields["expected_revision"], items[key]?.revision ?? "0")
            let item = AgentMailbox.Item(key: key, revision: try AccountAgent.next(fields["expected_revision"]!),
                                         ciphertext: fields["ciphertext"]!, updated_at: "2026-12-01T00:00:00Z")
            items[key] = item
            if interrupt { interrupt = false; throw URLError(.timedOut) }
            return (try JSONEncoder().encode(item), response)
        }
        struct Page: Encodable { let items: [AgentMailbox.Item]; let next_after: String? }
        let sorted = items.values.sorted { $0.key < $1.key }
        let page = url.query == nil ? Page(items: Array(sorted.prefix(1)), next_after: sorted.count > 1 ? sorted.first?.key : nil)
            : Page(items: Array(sorted.dropFirst()), next_after: nil)
        return (try JSONEncoder().encode(page), response)
    }
}

final class AgentMailboxTests: XCTestCase {
    func testOfflineReconnectUncertainDeliveryAndIsolation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = try await makeIdentity()
        let owner = try await identity.publicKeyHex()
        let service = PrivateService()
        func box(_ origin: String, _ key: String) throws -> AgentMailbox {
            AgentMailbox(origin: try TowerOrigin(origin), owner: key, identity: identity, transport: service, root: root)
        }
        let url = "https://a.test"
        let mailbox = try box(url, owner)
        let snapshot = AccountAgent(owner: owner, host: SHA256Hex.of("host"), agent: SHA256Hex.of("agent"),
                                    machine: "Desk", name: "Agent", displayName: "", about: "", instructions: "Private instructions",
                                    base: SHA256Hex.of("base"), status: "online", request: "")
        let draft = try snapshot.pending(after: "0")
        var unsafe = draft
        unsafe.about = "nsec1" + String(repeating: "x", count: 58)
        do { try await mailbox.enqueue(unsafe); XCTFail("Credential accepted") } catch TowerError.malformed {}
        try await mailbox.enqueue(draft)
        do { _ = try await mailbox.refresh(); XCTFail() } catch is URLError {}
        let cached = try await box(url, owner).cached()
        XCTAssertEqual(cached.queued[draft.key]?.request, draft.request)
        for file in FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [] {
            if let bytes = try? Data(contentsOf: root.appendingPathComponent(file)) {
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Private instructions"))
            }
        }
        for other in try [box("https://b.test", owner), box(url, snapshot.agent)] {
            let state = try await other.cached()
            XCTAssertTrue(state.queued.isEmpty)
        }
        await service.reconnect()
        let uncertain = try await mailbox.refresh()
        XCTAssertTrue(uncertain.deliveryFailed)
        XCTAssertEqual(uncertain.queued[draft.key]?.request, draft.request)
        try await mailbox.put(snapshot)
        let recovered = try await mailbox.refresh()
        XCTAssertTrue(recovered.queued.isEmpty)
        XCTAssertEqual(recovered.records.count, 2)
        XCTAssertEqual(recovered.records[draft.key]?.request, draft.request)
        await service.misbindRecords()
        let tampered = try await mailbox.refresh()
        XCTAssertTrue(tampered.records.isEmpty)
        await identity.lock()
        let locked = try await mailbox.cached()
        XCTAssertTrue(locked.records.isEmpty)
    }
}

extension AgentMailboxTests {
    /// Opt-in contract smoke test. Uses a disposable signer, never an installed account.
    func testSelectedService() async throws {
        guard let address = ProcessInfo.processInfo.environment["AMBULANDO_TEST_PRIVATE_ORIGIN"] else {
            throw XCTSkip("No test origin selected")
        }
        let root = temporaryDirectory()
        let identity = IdentityService(vaultURL: root.appendingPathComponent("vault"), secrets: MemorySecretStore())
        let bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        try await identity.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: bytes), pin: TestKeys.pin)
        let owner = try await identity.publicKeyHex()
        let service = try TowerOrigin(address)
        let host = AgentMailbox(origin: service, owner: owner, identity: identity, transport: URLSessionTransport(), root: root)
        let remote = AgentMailbox(origin: service, owner: owner, identity: identity, transport: URLSessionTransport(), root: temporaryDirectory())
        var snapshot = AccountAgent(owner: owner, host: SHA256Hex.of("test"), agent: SHA256Hex.of("synthetic"),
                                    machine: "Example", name: "Agent", displayName: "", about: "", instructions: "",
                                    base: SHA256Hex.of("base"), status: "online", request: "")
        try await host.put(snapshot)
        let initial = try await remote.refresh()
        XCTAssertNotNil(initial.seen[snapshot.id])
        var edit = try snapshot.pending(after: "0")
        edit.instructions = "Synthetic test"
        try await remote.enqueue(edit)
        _ = try await remote.refresh()
        let pending = try await host.refresh()
        XCTAssertEqual(pending.records[edit.key]?.instructions, edit.instructions)
        do { try await remote.put(edit); XCTFail("Stale write accepted") }
        catch TowerError.http(status: 409, code: _, stage: _) {}
        snapshot.revision = "2"
        snapshot.status = "applied"
        snapshot.instructions = edit.instructions
        snapshot.request = edit.request
        snapshot.base = SHA256Hex.of("changed")
        try await host.put(snapshot)
        let acknowledged = try await remote.refresh()
        XCTAssertTrue(acknowledged.queued.isEmpty)
        XCTAssertEqual(acknowledged.records[snapshot.id]?.request, edit.request)
    }
}

#if os(macOS)
extension AgentMailboxTests {
    func testRouterReconnectRotationAndRemoval() async throws {
        let identity = try await makeIdentity()
        let owner = try await identity.publicKeyHex()
        let service = PrivateService()
        func device(_ origin: String = "https://a.test") throws -> OpenRouterRecord {
            OpenRouterRecord(origin: try TowerOrigin(origin), owner: owner, identity: identity, transport: service)
        }
        let a = try device(), b = try device()
        do { _ = try await a.read(); XCTFail() } catch is URLError {}
        await service.reconnect()
        do { try await a.replace("synthetic-one", expected: 0); XCTFail() } catch is URLError {}
        let first = try await b.read()
        XCTAssertEqual(first.token, "synthetic-one")
        let wire = await service.items["key"]?.ciphertext
        XCTAssertFalse(try XCTUnwrap(wire).contains("synthetic-one"))
        do { _ = try await device("https://other.test").read(); XCTFail() } catch TowerError.malformed {}
        try await b.replace("synthetic-two", expected: first.revision)
        let second = try await a.read()
        XCTAssertEqual(second.token, "synthetic-two")
        do { try await a.replace(nil, expected: 1); XCTFail() } catch TowerError.malformed {}
        try await a.replace(nil, expected: second.revision)
        let removed = try await device().read()
        XCTAssertNil(removed.token)
        XCTAssertEqual(removed.revision, 3)
        await service.misbindRecords()
        do { _ = try await b.read(); XCTFail() } catch TowerError.malformed {}
    }
}
#endif
