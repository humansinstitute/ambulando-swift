import Foundation
import XCTest
@testable import AmbulandoCore

// The in-app browser's address rules and the native side of `window.nostr`: per-origin permission, one approval per
// signature, document binding, cancellation and lock. Synthetic key only; no network, no web view.

final class BrowserURLPolicyTests: XCTestCase {
    func testPagesAreHTTPSOnlyAndOtherAppsNeedAHandOff() {
        func decide(_ s: String, main: Bool = true) -> BrowserURLPolicy.Decision { BrowserURLPolicy.decide(URL(string: s)!, mainFrame: main) }
        XCTAssertEqual(decide("https://example.com/a?b=1"), .load)
        XCTAssertEqual(decide("about:blank"), .load, "window.open() starts here")
        if case .refuse = decide("http://example.com") {} else { XCTFail("plain HTTP pages are refused") }
        if case .refuse = decide("https://user:pw@example.com") {} else { XCTFail("credentials in the URL are refused") }
        if case .refuse = decide("https://node.fips/") {} else { XCTFail(".fips is refused") }
        if case .refuse = decide("javascript:alert(1)") {} else { XCTFail("javascript: is refused") }
        if case .refuse = decide("file:///etc/hosts") {} else { XCTFail("file: is refused") }
        if case .refuse = decide("data:text/html,hi") {} else { XCTFail("data: is not a page") }
        XCTAssertEqual(decide("data:text/html,hi", main: false), .load, "frames may use data:")
        XCTAssertEqual(decide("blob:https://example.com/1", main: false), .load)
        XCTAssertEqual(decide("mailto:a@example.com"), .external(URL(string: "mailto:a@example.com")!))
        XCTAssertEqual(decide("lightning:lnbc1"), .external(URL(string: "lightning:lnbc1")!))
        XCTAssertEqual(decide("nostr:npub1abc"), .external(URL(string: "nostr:npub1abc")!))
    }

    func testOriginsAndTypedAddresses() {
        XCTAssertEqual(BrowserURLPolicy.origin(of: URL(string: "https://Example.com/x")), "https://example.com")
        XCTAssertEqual(BrowserURLPolicy.origin(of: URL(string: "https://example.com:8443/x")), "https://example.com:8443")
        XCTAssertEqual(BrowserURLPolicy.origin(of: URL(string: "https://example.com:443/x")), "https://example.com")
        XCTAssertNil(BrowserURLPolicy.origin(of: URL(string: "http://example.com")))
        XCTAssertEqual(BrowserURLPolicy.origin(scheme: "https", host: "Example.com", port: 0), "https://example.com")
        XCTAssertEqual(BrowserURLPolicy.typedAddress("example.com/path")?.absoluteString, "https://example.com/path")
        XCTAssertEqual(BrowserURLPolicy.typedAddress(" https://example.com ")?.absoluteString, "https://example.com")
        XCTAssertEqual(BrowserURLPolicy.typedAddress("example.com:8443/x")?.absoluteString, "https://example.com:8443/x")
        XCTAssertNil(BrowserURLPolicy.typedAddress("http://example.com"))
        XCTAssertNil(BrowserURLPolicy.typedAddress("javascript:alert(1)"))
        XCTAssertNil(BrowserURLPolicy.typedAddress("not an address"))
        XCTAssertNil(BrowserURLPolicy.typedAddress("localhost"))
    }
}

final class NIP07RequestTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testEventsAreParsedAndBounded() {
        guard case .success(.signEvent(let t, let pk)) = NIP07Method.parse(method: "signEvent", params: [
            "kind": 1, "content": "hi", "tags": [["t", "x"]], "created_at": 1_799_999_000] as [String: Any], now: now) else { return XCTFail() }
        XCTAssertEqual(t, NostrEventTemplate(kind: 1, tags: [["t", "x"]], content: "hi", createdAt: 1_799_999_000))
        XCTAssertNil(pk)
        guard case .success(.signEvent(let d, _)) = NIP07Method.parse(method: "signEvent", params: ["kind": 27235] as [String: Any], now: now)
        else { return XCTFail() }
        XCTAssertEqual(d.createdAt, 1_800_000_000, "created_at defaults to now")
        XCTAssertEqual(d.content, "")
        let bad: [[String: Any]] = [
            [:], ["kind": -1], ["kind": 70000], ["kind": true], ["kind": 1.5], ["kind": "1"],
            ["kind": 1, "content": 5], ["kind": 1, "tags": "x"], ["kind": 1, "tags": [[1]]],
            ["kind": 1, "content": String(repeating: "a", count: NIP07Method.maxContentBytes + 1)],
            ["kind": 1, "tags": Array(repeating: ["t"], count: NIP07Method.maxTags + 1)],
            ["kind": 1, "created_at": 9_999_999_999], ["kind": 1, "pubkey": 3],
        ]
        for params in bad {
            if case .success = NIP07Method.parse(method: "signEvent", params: params, now: now) { XCTFail("accepted \(params.keys.sorted())") }
        }
        if case .success = NIP07Method.parse(method: "signEvent", params: "x", now: now) { XCTFail() }
        XCTAssertEqual(try? NIP07Method.parse(method: "nip04.encrypt", params: nil, now: now).get(), .unsupported("nip04.encrypt"))
        XCTAssertEqual(try? NIP07Method.parse(method: "getRelays", params: nil, now: now).get(), .getRelays)
    }
}

@MainActor
final class NIP07BrokerTests: XCTestCase {
    var signer: IdentityService!
    var pubkey = ""
    var stored: [String: NIP07SitePermission] = [:]
    let origin = "https://app.example.com"
    let tab = UUID()

    override func setUp() async throws {
        let service = IdentityService(vaultURL: temporaryDirectory("nip07").appendingPathComponent("vault.json"), secrets: MemorySecretStore())
        try await service.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: Data(repeating: 0x31, count: 32)), pin: TestKeys.pin)
        signer = service
        pubkey = try await service.publicKeyHex()
    }

    func makeBroker(sites: [String: NIP07SitePermission] = [:]) -> NIP07Broker {
        let service = signer!
        return NIP07Broker(locked: false, sites: sites,
                           publicKey: { try await service.publicKeyHex() },
                           signer: { try await service.sign($0) },
                           persist: { [weak self] in self?.stored = $0 })
    }

    /// Starts a request and waits until it either finished or shows a prompt.
    func start(_ broker: NIP07Broker, _ method: String, _ params: Any? = nil, document: UInt64 = 1, origin: String? = nil,
               current: @escaping @MainActor () -> Bool = { true }) async -> Task<Result<NIP07Reply, NIP07Error>, Never> {
        let context = NIP07Context(tabId: tab, documentId: document, origin: origin ?? self.origin)
        let before = broker.prompts.count
        let task = Task { @MainActor in await broker.handle(method: method, params: params, context: context, isCurrent: current) }
        for _ in 0..<200 where broker.prompts.count == before { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
        return task
    }

    func testPublicKeyNeedsTheSitesPermissionAndRememberingIsPerOrigin() async throws {
        let broker = makeBroker()
        let first = await start(broker, "getPublicKey")
        let prompt = try XCTUnwrapValue(broker.current)
        XCTAssertEqual(prompt.kind, .connect)
        XCTAssertEqual(prompt.context.origin, origin)
        XCTAssertNotNil(prompt.npub)
        broker.resolve(prompt.id, .allow(remember: true))
        let awaited1 = try await first.value.get()
        XCTAssertEqual(awaited1, .publicKey(pubkey))
        XCTAssertEqual(stored[origin], .allowed)

        // Remembered: no prompt for the same origin; another origin asks again.
        let awaited2 = try await broker.handle(method: "getPublicKey", params: nil, context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { true }).get()
        XCTAssertEqual(awaited2,
                       .publicKey(pubkey))
        let other = await start(broker, "getPublicKey", origin: "https://other.example.com")
        let otherPrompt = try XCTUnwrapValue(broker.current)
        broker.resolve(otherPrompt.id, .deny(remember: true))
        let awaited3 = await other.value
        XCTAssertEqual(awaited3, .failure(.denied))
        XCTAssertEqual(stored["https://other.example.com"], .denied)
        // Legacy explicit site denial still blocks all operations.
        let deniedBroker = makeBroker(sites: ["https://other.example.com": .denied])
        let awaited4 = await deniedBroker.handle(method: "signEvent", params: ["kind": 1] as [String: Any],
                                           context: .init(tabId: tab, documentId: 1, origin: "https://other.example.com"), isCurrent: { true })
        XCTAssertEqual(awaited4, .failure(.denied))
        broker.forget("https://other.example.com")
        XCTAssertNil(stored["https://other.example.com"])
    }

    func testPrivateAgentControlKindIsNeverAvailableToSites() async {
        let broker = makeBroker(sites: [origin: .allowed])
        let params: [String: Any] = ["kind": SignedAgentProfile.kind, "content": "[]", "tags": SignedAgentProfile.tags, "created_at": 1_800_000_000]
        let task = await start(broker, "signEvent", params)
        XCTAssertNil(broker.current)
        guard case .failure = await task.value else { return XCTFail("Browser signed a private agent command") }
    }

    func testAgentControlProofKindIsNeverAvailableToSites() async {
        let broker = makeBroker(sites: [origin: .allowed])
        let params: [String: Any] = ["kind": 33362, "content": String(repeating: "a", count: 64), "tags": [["d", "nstack-agent-cp-v1"]], "created_at": 1_800_000_000]
        let task = await start(broker, "signEvent", params)
        XCTAssertNil(broker.current)
        guard case .failure(.denied) = await task.value else { return XCTFail("Browser signed an internal nstack-agent-cp-v1 kind 33362 proof") }
    }

    func testEverySignatureIsApprovedInASheetNamingTheSite() async throws {
        let broker = makeBroker(sites: [origin: .allowed])
        let params: [String: Any] = ["kind": 1, "content": "hello", "tags": [["t", "x"]], "created_at": 1_800_000_000]
        for _ in 0..<2 {
            let task = await start(broker, "signEvent", params)
            let prompt = try XCTUnwrapValue(broker.current)
            XCTAssertEqual(prompt.context.origin, origin)
            guard case .sign(let template) = prompt.kind else { return XCTFail() }
            XCTAssertEqual(template.content, "hello")
            broker.resolve(prompt.id, .allow(remember: false))
            guard case .event(let event) = try await task.value.get() else { return XCTFail() }
            XCTAssertEqual(event.pubkey, pubkey)
            XCTAssertEqual(event.kind, 1)
            XCTAssertEqual(event.tags, [["t", "x"]])
            XCTAssertTrue(SignatureVerifier.verify(event))
            let js = NIP07Reply.event(event).javaScriptValue as? [String: Any]
            XCTAssertEqual(js?["sig"] as? String, event.sig)
        }
        // Rejected: the page's promise fails.
        let rejected = await start(broker, "signEvent", params)
        broker.resolve(try XCTUnwrapValue(broker.current).id, .deny(remember: false))
        let awaited5 = await rejected.value
        XCTAssertEqual(awaited5, .failure(.denied))
        // An event claiming another author is refused without a prompt.
        let awaited6 = await broker.handle(method: "signEvent", params: ["kind": 1, "pubkey": String(repeating: "ab", count: 32)] as [String: Any],
                                           context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { true })
        XCTAssertEqual(awaited6,
                       .failure(.invalid("the event's pubkey is not this identity")))
        XCTAssertNil(broker.current)
    }

    func testAuthenticationKindGrantSurvivesLock() async throws {
        let broker = makeBroker()
        let auth: [String: Any] = ["kind": 27235, "tags": [["u", "https://app.example.com/api"], ["method", "GET"]]]
        let first = await start(broker, "signEvent", auth)
        let prompt = try XCTUnwrapValue(broker.current)
        broker.resolve(prompt.id, .allow(remember: true))
        guard case .event = try await first.value.get() else { return XCTFail() }
        // Same site and kind: signed without asking. Another site still asks.
        guard case .event = try await broker.handle(method: "signEvent", params: auth, context: .init(tabId: tab, documentId: 1, origin: origin),
                                                    isCurrent: { true }).get() else { return XCTFail() }
        let other = await start(broker, "signEvent", auth, origin: "https://other.example.com")
        XCTAssertNotNil(broker.current)
        broker.resolve(broker.current!.id, .deny(remember: false))
        _ = await other.value
        // Lock cancels pending work but durable approvals survive unlock.
        broker.setLocked(true)
        broker.setLocked(false)
        guard case .event = try await broker.handle(method: "signEvent", params: auth,
            context: .init(tabId: tab, documentId: 2, origin: origin), isCurrent: { true }).get() else { return XCTFail() }

    }

    func testLocalAppCanDenyPeer() async throws {
        let broker = makeBroker()
        let request = await start(broker, "nip44.encrypt", ["pubkey": String(repeating: "11", count: 32),
                                  "plaintext": "synthetic"], origin: "local://tracker.ambulando/fixture")
        broker.resolve(try XCTUnwrap(broker.current).id, .deny(remember: false))
        let result = await request.value
        XCTAssertEqual(result, .failure(.denied))
    }

    func testForgetOnlyClearsSelectedInstallation() async throws {
        let broker = makeBroker()
        let site = "local://tracker.ambulando/install"
        let sibling = site + "-other"
        for origin in [site, sibling] {
            let request = await start(broker, "getPublicKey", origin: origin)
            broker.resolve(try XCTUnwrap(broker.current).id, .allow(remember: true))
            _ = try await request.value.get()
            let sign = await start(broker, "signEvent", ["kind": 1], origin: origin)
            broker.resolve(try XCTUnwrap(broker.current).id, .allowAll(.hour))
            _ = try await sign.value.get()
        }
        broker.forget(site)
        XCTAssertEqual(broker.grants.count, 1)
        XCTAssertEqual(broker.windows.count, 1)
        XCTAssertTrue(broker.windows.keys.first?.hasPrefix(sibling + "|") == true)
        broker.endLaunch(sibling)
        let retained = await start(broker, "getPublicKey", origin: sibling)
        XCTAssertNil(broker.current)
        broker.tabClosed(tab)
        _ = try await retained.value.get()
        let revoked = await start(broker, "getPublicKey", origin: site)
        let prompt = try XCTUnwrap(broker.current)
        XCTAssertEqual(prompt.context.origin, site)
        broker.resolve(prompt.id, .deny(remember: false))
        _ = await revoked.value
    }

    func testPrivateInstallationQueueExpiryRestartAndRevocation() async throws {
        try await checkPrivateApproval(.hour, seconds: 3600)
        try await checkPrivateApproval(.day, seconds: 86400)
        try await checkPrivateApproval(.week, seconds: 604800)
    }

    private func checkPrivateApproval(_ term: NIP07Decision.Term, seconds: TimeInterval) async throws {
        let service = signer!
        let site = "local://example.ambulando/installation-v1"
        actor Account {
            var key: String
            init(_ key: String) { self.key = key }
            func use(_ value: String) { key = value }
        }
        let account = Account(pubkey)
        var time = Date()
        let broker = NIP07Broker(locked: false, publicKey: { await account.key },
            signer: { try await service.sign($0) }, now: { time })
        let first = await start(broker, "signEvent", ["kind": 27235], origin: site)
        let queued = await start(broker, "signEvent", ["kind": 27235], origin: site)
        let other = await start(broker, "signEvent", ["kind": 1], origin: site)
        broker.resolve(try XCTUnwrap(broker.current).id, .allow(remember: true))
        _ = try await first.value.get()
        XCTAssertEqual(broker.prompts.count, 1)
        if broker.prompts.count > 1 { broker.tabClosed(tab); return }
        _ = try await queued.value.get()
        let queuedKey = await start(broker, "getPublicKey", origin: site)
        broker.resolve(try XCTUnwrap(broker.current).id, .allowAll(term))
        _ = try await other.value.get()
        XCTAssertNil(broker.current)
        broker.tabClosed(tab)
        _ = try await queuedKey.value.get()
        let end = time.addingTimeInterval(seconds)
        XCTAssertEqual(broker.windows.values.first?.end, end)
        time.addTimeInterval(seconds - 1)
        XCTAssertEqual(broker.windows.values.first?.remaining(at: time), .seconds(1))
        let allowed = await start(broker, "getPublicKey", origin: site)
        XCTAssertNil(broker.current)
        broker.tabClosed(tab)
        _ = try await allowed.value.get()
        let reopened = NIP07Broker(locked: false, grants: broker.grants,
            publicKey: { try await service.publicKeyHex() }, signer: { try await service.sign($0) })
        let repeatSign = await start(reopened, "signEvent", ["kind": 27235], origin: site)
        XCTAssertNil(reopened.current)
        reopened.tabClosed(tab)
        _ = try await repeatSign.value.get()
        func expectPrompt(_ target: NIP07Broker, _ origin: String, _ kind: Int, _ answer: NIP07Decision) async throws {
            let task = await start(target, "signEvent", ["kind": kind], origin: origin)
            target.resolve(try XCTUnwrap(target.current).id, answer)
            _ = await task.value
        }
        let deny = NIP07Decision.deny(remember: false)
        try await expectPrompt(reopened, site, 1, deny)
        await account.use(String(repeating: "ab", count: 32))
        try await expectPrompt(broker, site, 1, deny)
        await account.use(pubkey)
        try await expectPrompt(broker, site + "-new", 27235, deny)
        try await expectPrompt(broker, "https://example.ambulando", 27235, deny)
        let foreign = NIP07Broker(locked: false, grants: broker.grants,
            publicKey: { String(repeating: "ab", count: 32) }, signer: { _ in throw NIP07Error.denied })
        try await expectPrompt(foreign, site, 27235, deny)
        XCTAssertEqual(broker.windows.values.first?.end, end)
        time.addTimeInterval(1)
        XCTAssertEqual(broker.windows.values.first?.remaining(at: time), .zero)
        try await expectPrompt(broker, site, 1, .allowAll(term))
        broker.setLocked(true)
        broker.setLocked(false)
        try await expectPrompt(broker, site, 1, .allowAll(term))
        let durable = broker.grants
        XCTAssertFalse(durable.isEmpty)
        broker.endLaunch(site)
        XCTAssertEqual(broker.grants, durable)
        XCTAssertTrue(broker.windows.isEmpty)
        try await expectPrompt(broker, site, 1, deny)
        broker.forget(site)
        try await expectPrompt(broker, site, 27235, deny)
        XCTAssertTrue(broker.windows.isEmpty)
        XCTAssertTrue(broker.grants.isEmpty)
    }

    func testDurableSigningKindIsolationAndRevocation() async throws {
        let broker = makeBroker(sites: [origin: .allowed])
        let params: [String: Any] = ["kind": 1, "content": "first"]
        let first = await start(broker, "signEvent", params)
        XCTAssertNotNil(broker.current, "legacy connection permission grants no signing")
        broker.resolve(broker.current!.id, .allow(remember: true))
        _ = try await first.value.get()
        let persisted = try JSONDecoder().decode(Set<String>.self, from: JSONEncoder().encode(broker.grants))
        let service = signer!
        let reopened = NIP07Broker(locked: false, grants: persisted,
            publicKey: { try await service.publicKeyHex() }, signer: { try await service.sign($0) },
            accountSigner: { try await service.signForBrowser($0, expectedPublicKey: $1, window: $2) })
        let silent = await reopened.handle(method: "signEvent", params: params,
            context: .init(tabId: tab, documentId: 2, origin: origin), isCurrent: { true })
        guard case .success(.event) = silent else { return XCTFail("durable exact kind grant") }
        for (method, value, site) in [("signEvent", ["kind": 7] as [String: Any], origin),
            ("signEvent", params, "https://app.example.com:8443"), ("getPublicKey", [:], origin)] {
            let request = await start(reopened, method, value, origin: site)
            XCTAssertNotNil(reopened.current, "no kind, origin port or connection escalation")
            reopened.resolve(reopened.current!.id, .deny(remember: false))
            _ = await request.value
        }
        reopened.forget(origin)
        XCTAssertTrue(reopened.grants.isEmpty)
        let revoked = await start(reopened, "signEvent", params)
        reopened.resolve(reopened.current!.id, .deny(remember: false))
        let result = await revoked.value
        XCTAssertEqual(result, .failure(.denied))
    }

    func testRevocationWinsOverPendingRememberedSigning() async throws {
        let broker = makeBroker()
        let request = await start(broker, "signEvent", ["kind": 1])
        let id = broker.current!.id
        broker.forget(origin)
        broker.resolve(id, .allow(remember: true))
        guard case .failure = await request.value else { return XCTFail("revoked request must fail") }
        XCTAssertTrue(broker.grants.isEmpty)
    }

    func testTimedApprovalExpiresWhileSigningOrEncrypting() async throws {
        for term in [NIP07Decision.Term.hour, .day, .week] {
            try await checkInFlightExpiry(term)
        }
    }

    private func checkInFlightExpiry(_ term: NIP07Decision.Term) async throws {
        let service = signer!
        for signing in [true, false] {
            let gate = BrowserSigningGate()
            var time = Date()
            let broker = NIP07Broker(locked: false, publicKey: { try await service.publicKeyHex() },
                signer: { template in await gate.wait(); return try await service.sign(template) },
                cipher: { _, _, _ in await gate.wait(); return "ciphertext" }, now: { time })
            let params: [String: Any] = signing ? ["kind": 27235] : ["pubkey": pubkey, "plaintext": "sample"]
            let request = await start(broker, signing ? "signEvent" : "nip44.encrypt", params,
                                      origin: "local://fixture.ambulando/v1")
            broker.resolve(try XCTUnwrap(broker.current).id, .allowAll(term))
            for _ in 0..<200 {
                if await gate.started { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            let started = await gate.started
            XCTAssertTrue(started)
            time.addTimeInterval(TimeInterval(term.rawValue))
            await gate.finish()
            let result = await request.value
            XCTAssertEqual(result, .failure(.denied))
        }
    }

    func testExpiredWindowRefusesVaultOperations() async throws {
        let expired = NIP07Broker.Window(start: .distantPast, term: .hour)
        do {
            _ = try await signer.signForBrowser(.init(kind: 1, tags: [], content: "sample"),
                                                expectedPublicKey: pubkey, window: expired)
            XCTFail("expired key use")
        } catch NIP07Error.denied {}
        do {
            _ = try await signer.nip44(.encrypt(peer: pubkey, plaintext: "sample"),
                                       expectedPublicKey: pubkey, window: expired)
            XCTFail("expired key use")
        } catch NIP07Error.denied {}
    }

    func testUnavailableJournalAndFailedDatabaseBlockRestart() async throws {
        let suite = "BrowserGrantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite + "/missing/db").path
        let failed = BrowserGrantStore(path: path, defaults: defaults) { _ in throw CocoaError(.fileWriteNoPermission) }
        await failed.save([], after: nil) { XCTAssertTrue($0) }.value
        let restarted = BrowserGrantStore(path: path, defaults: defaults) { _ in XCTFail() }
        XCTAssertEqual(restarted.restore(#"["stale"]"#), [])
        XCTAssertTrue(restarted.needsRetry)
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.contains { $0.hasSuffix(path + ".pending-grants") })
    }

    func testFailedRevocationCannotRestoreStaleSQLiteGrants() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LocalStore(directory: directory)
        let site = "local://fixture.ambulando/v1"
        let grant = NIP07Broker.operationGrant(site, pubkey, "signEvent:27235")
        let other = NIP07Broker.operationGrant(site + "-other", pubkey, "signEvent:1")
        let original: Set<String> = [grant, other]
        let key = BrowserGrantStore.key
        try await store.writer.setState(key, String(decoding: JSONEncoder().encode(original), as: UTF8.self))
        let failing = BrowserGrantStore(path: store.path) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        var write: Task<Void, Never>?
        let service = signer!
        let broker = NIP07Broker(locked: false, grants: original, persistGrants: { grants in
            write = failing.save(grants, after: nil) { XCTAssertTrue($0) }
        }, publicKey: { try await service.publicKeyHex() }, signer: { try await service.sign($0) })
        broker.revoke(grant)
        await write?.value
        XCTAssertTrue(failing.needsRetry)
        let reopened = try LocalStore(directory: directory)
        let stale = try await reopened.reader.state(key)
        XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: Data(XCTUnwrap(stale).utf8)), original)
        let recovery = BrowserGrantStore(store: reopened)
        let restored = recovery.restore(stale)
        XCTAssertEqual(restored, [other])
        XCTAssertTrue(recovery.needsRetry)
        let restarted = NIP07Broker(locked: false, grants: restored,
            publicKey: { try await service.publicKeyHex() }, signer: { try await service.sign($0) })
        let request = await start(restarted, "signEvent", ["kind": 27235], origin: site)
        restarted.resolve(try XCTUnwrap(restarted.current).id, .deny(remember: false))
        let result = await request.value
        XCTAssertEqual(result, .failure(.denied))
        await recovery.save(restored, after: nil) { XCTAssertFalse($0) }.value
        let final = BrowserGrantStore(store: reopened)
        let saved = try await reopened.reader.state(key)
        XCTAssertEqual(final.restore(saved), [other])
        XCTAssertFalse(final.needsRetry)
    }

    func testRevocationDiscardsAnAwaitedRememberedSignature() async throws {
        let service = signer!
        let gate = BrowserSigningGate()
        let broker = NIP07Broker(locked: false,
            grants: [NIP07Broker.operationGrant(origin, pubkey, "signEvent:1")],
            publicKey: { try await service.publicKeyHex() },
            signer: { template in await gate.wait(); return try await service.sign(template) })
        let request = await start(broker, "signEvent", ["kind": 1])
        let started = await gate.started
        XCTAssertTrue(started)
        broker.forget(origin)
        await gate.finish()
        let result = await request.value
        XCTAssertEqual(result, .failure(.denied))
    }

    func testLockCancelsWaitingRequestsAndRefusesNewOnes() async throws {
        let broker = makeBroker(sites: [origin: .allowed])
        let waiting = await start(broker, "signEvent", ["kind": 1] as [String: Any])
        XCTAssertNotNil(broker.current)
        broker.setLocked(true)
        XCTAssertNil(broker.current, "the sheet goes away")
        let awaited7 = await waiting.value
        XCTAssertEqual(awaited7, .failure(.locked))
        let awaited8 = await broker.handle(method: "getPublicKey", params: nil, context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { true })
        XCTAssertEqual(awaited8,
                       .failure(.locked))
        let awaited9 = await broker.handle(method: "signEvent", params: ["kind": 1] as [String: Any], context: .init(tabId: tab, documentId: 1, origin: origin),
                                           isCurrent: { true })
        XCTAssertEqual(awaited9, .failure(.locked))
    }

    func testNavigationCancelsTheOldDocumentsRequestsAndApprovalIsRecheckedBeforeSigning() async throws {
        let broker = makeBroker(sites: [origin: .allowed])
        // The tab moves on to document 2: what document 1 asked is cancelled.
        var currentDocument: UInt64 = 1
        let old = await start(broker, "signEvent", ["kind": 1] as [String: Any], document: 1, current: { currentDocument == 1 })
        XCTAssertNotNil(broker.current)
        currentDocument = 2
        broker.documentChanged(tabId: tab, documentId: 2)
        XCTAssertNil(broker.current)
        let awaited10 = await old.value
        XCTAssertEqual(awaited10, .failure(.pageChanged))

        // The page changes while the sheet is open and the user still taps Sign: nothing is signed.
        var stillHere = true
        let raced = await start(broker, "signEvent", ["kind": 1] as [String: Any], document: 2, current: { stillHere })
        stillHere = false
        broker.resolve(try XCTUnwrapValue(broker.current).id, .allow(remember: false))
        let awaited11 = await raced.value
        XCTAssertEqual(awaited11, .failure(.pageChanged))

        // A request from a document that is no longer shown is refused outright; closing the tab cancels its prompts.
        let awaited12 = await broker.handle(method: "getPublicKey", params: nil, context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { false })
        XCTAssertEqual(awaited12,
                       .failure(.pageChanged))
        let closing = await start(broker, "signEvent", ["kind": 1] as [String: Any], document: 2)
        broker.tabClosed(tab)
        let awaited13 = await closing.value
        XCTAssertEqual(awaited13, .failure(.closed))
    }

    func testWaitingRequestsPerTabAreBoundedAndUnsupportedMethodsReject() async throws {
        let broker = makeBroker(sites: [origin: .allowed])
        var tasks: [Task<Result<NIP07Reply, NIP07Error>, Never>] = []
        for _ in 0..<NIP07Broker.maxPromptsPerTab { tasks.append(await start(broker, "signEvent", ["kind": 1] as [String: Any])) }
        XCTAssertEqual(broker.prompts.count, NIP07Broker.maxPromptsPerTab)
        let awaited14 = await broker.handle(method: "signEvent", params: ["kind": 1] as [String: Any], context: .init(tabId: tab, documentId: 1, origin: origin),
                                           isCurrent: { true })
        XCTAssertEqual(awaited14, .failure(.busy))
        broker.tabClosed(tab)
        for task in tasks { _ = await task.value }
        let awaited15 = await broker.handle(method: "nip04.encrypt", params: nil, context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { true })
        XCTAssertEqual(awaited15,
                       .failure(.unsupported("nip04.encrypt")))
        let awaited16 = await broker.handle(method: "getRelays", params: nil, context: .init(tabId: tab, documentId: 1, origin: origin), isCurrent: { true })
        XCTAssertEqual(awaited16,
                       .success(.relays))
        broker.reset()
        XCTAssertEqual(stored, [:])
    }
}

private actor BrowserSigningGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var started: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func finish() { continuation?.resume(); continuation = nil }
}
