import XCTest
import Vision
@testable import AmbulandoCore

final class InstanceConnectionTests: XCTestCase {
    struct Fixture: Decodable { let clock: Int; let code: String; let event: NostrEvent; let proof: NostrEvent; let nonce: String; let request_url: String }
    func fixture(_ name: String = "dual") throws -> Fixture {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/InstanceConnection/\(name).json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: path))
    }
    func code(_ raw: String) -> String { InstanceConnection.prefix + Data(raw.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    func wire(_ e: NostrEvent) -> String {
        let q = NostrSerialization.quote
        return "{\"kind\":\(e.kind),\"created_at\":\(e.created_at),\"tags\":[\(e.tags.map { "[" + $0.map(q).joined(separator: ",") + "]" }.joined(separator: ","))],\"content\":\(q(e.content)),\"pubkey\":\(q(e.pubkey)),\"id\":\(q(e.id)),\"sig\":\(q(e.sig))}"
    }
    func testIndependentProducerGoldensAndFrozenClock() throws {
        for name in ["dual", "fips-only", "https-only", "fips-port80"] {
            let f = try fixture(name), qr = try InstanceConnection.parse(f.code, now: f.clock)
            XCTAssertEqual(f.clock, 1806667200)
            XCTAssertEqual(code(wire(f.event)), f.code)
            XCTAssertEqual(qr.modes, name == "dual" ? ["fips", "https"] : (name == "fips-only" || name == "fips-port80") ? ["fips"] : ["https"])
            XCTAssertEqual(qr.policy.preferred, name == "https-only" ? "https" : "fips")
            try qr.verifyProof(f.proof, nonce: f.nonce, url: f.request_url, now: f.clock)
            XCTAssertThrowsError(try InstanceConnection.parse(f.code, now: f.clock - 301))
            XCTAssertThrowsError(try qr.verifyProof(f.proof, nonce: f.nonce, url: f.request_url, now: f.clock + 60))
            if name == "https-only" { XCTAssertEqual(try qr.origin(mode: "https").description, "https://xn--bcher-kva.example") }
            if name == "fips-only" { XCTAssertThrowsError(try qr.origin(mode: "https")) }
        }
    }
    func testIndependentPNGsEncodeExactlyTheCopiedCode() throws {
        for name in ["fips-only", "dual", "https-only", "fips-port80"] {
            let f = try fixture(name)
            let image = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/InstanceConnection/\(name).png")
            let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
            try VNImageRequestHandler(url: image).perform([request])
            XCTAssertEqual(request.results?.count, 1)
            XCTAssertEqual(request.results?.first?.payloadStringValue.map { Data($0.utf8) }, Data(f.code.utf8))
        }
    }
    func testCanonicalWireAndSignatureRejections() throws {
        let f = try fixture(); let raw = wire(f.event)
        let changes = [raw + " ", raw.replacingOccurrences(of: "{\"kind\":", with: "{\"extra\":0,\"kind\":"),
            raw.replacingOccurrences(of: "{\"kind\":", with: "{\"kind\":30383,\"kind\":"),
            raw.replacingOccurrences(of: "\"kind\":30383,\"created_at\":1806667200", with: "\"created_at\":1806667200,\"kind\":30383"),
            raw.replacingOccurrences(of: "30383", with: "30384"), raw.replacingOccurrences(of: "\"sig\":\"", with: "\"sig\":\"00"),
            raw.replacingOccurrences(of: "instance", with: "workspac")]
        for changed in changes { XCTAssertThrowsError(try InstanceConnection.parse(code(changed), now: f.clock)) }
        for bad in [f.code + "=", f.code + "\n", InstanceConnection.prefix + String(repeating: "a", count: 2200)] { XCTAssertThrowsError(try InstanceConnection.parse(bad, now: f.clock)) }
        XCTAssertThrowsError(try InstanceConnection.parse(code("\u{feff}" + raw), now: f.clock))
    }
    func testCorrectlySignedInvalidPayloads() async throws {
        let f = try fixture("https-only"), signer = try await makeIdentity()
        let content = f.event.content.replacingOccurrences(of: try InstanceConnection.parse(f.code, now: f.clock).service_npub, with: TestKeys.npub)
        let invalid = [content.replacingOccurrences(of: "\"version\":1", with: "\"version\":true"),
            content.replacingOccurrences(of: "\"version\":1", with: "\"version\":1.0"),
            content.replacingOccurrences(of: "\"type\":", with: "\"name\":\"bücher 🦊\",\"type\":"),
            content.replacingOccurrences(of: "xn--bcher-kva", with: "bücher"),
            content.replacingOccurrences(of: "xn--bcher-kva.example", with: "127.1"),
            content.replacingOccurrences(of: "xn--bcher-kva.example", with: "[0:0:0:0:0:0:0:1]"),
            content.replacingOccurrences(of: "xn--bcher-kva.example", with: "example:65536"),
            content.replacingOccurrences(of: "example\"", with: "example/\""),
            content.replacingOccurrences(of: "\"fallback\":\"none\"", with: "\"fallback\":\"https\""),
            content.replacingOccurrences(of: "\"transports\":", with: "\"unknown\":null,\"transports\":"),
            content.replacingOccurrences(of: "\"type\":\"nstack-instance\",\"version\":1", with: "\"version\":1,\"type\":\"nstack-instance\"")]
        let valid = try await signer.sign(NostrEventTemplate(kind: 30383, tags: [["d", "nstack-instance-connection-v1"]], content: content, createdAt: f.clock))
        XCTAssertNoThrow(try InstanceConnection.parse(code(wire(valid)), now: f.clock))
        for value in invalid {
            let event = try await signer.sign(NostrEventTemplate(kind: 30383, tags: valid.tags, content: value, createdAt: f.clock))
            XCTAssertThrowsError(try InstanceConnection.parse(code(wire(event)), now: f.clock))
        }
        // Canonical strings use JS UTF8 without normalization or ASCII-only escapes.
        let unicode = "bücher 🦊 e\u{301}\u{2028}"
        let quoted = NostrSerialization.quote(unicode)
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data(quoted.utf8)).utf8.count, unicode.utf8.count)
        XCTAssertThrowsError(try CanonicalConnectionJSON.object(Data("{\"name\":\"b\\u00fccher\"}".utf8)))
    }
    func testProofBindsExactURLNonceServiceAndWindow() async throws {
        let f = try fixture(), qr = try InstanceConnection.parse(f.code, now: f.clock)
        for url in [f.request_url + "x", f.request_url.replacingOccurrences(of: "nonce=", with: "nonce=x"), f.request_url.replacingOccurrences(of: ":43111", with: ":43112")] {
            if url != f.request_url { XCTAssertThrowsError(try qr.verifyProof(f.proof, nonce: f.nonce, url: url, now: f.clock)) }
        }
        XCTAssertThrowsError(try qr.verifyProof(f.proof, nonce: String(repeating: "cd", count: 32), url: f.request_url, now: f.clock))
        XCTAssertThrowsError(try qr.verifyProof(f.proof, nonce: f.nonce, url: f.request_url, now: f.clock - 6))
        let other = try await makeIdentity()
        let event = try await other.sign(NostrEventTemplate(kind: 30384, tags: f.proof.tags, content: f.proof.content, createdAt: f.clock))
        XCTAssertThrowsError(try qr.verifyProof(event, nonce: f.nonce, url: f.request_url, now: f.clock))
    }
    func testSignedFipsShapeAndProofBoundaries() async throws {
        let f = try fixture("fips-only"), signer = try await makeIdentity()
        let golden = try InstanceConnection.parse(f.code, now: f.clock)
        let content = f.event.content.replacingOccurrences(of: golden.service_npub, with: TestKeys.npub)
        func event(_ text: String, kind: Int = 30383, time: Int = 1806667200) async throws -> NostrEvent {
            try await signer.sign(NostrEventTemplate(kind: kind, tags: [["d", kind == 30383 ? "nstack-instance-connection-v1" : "nstack-connection-challenge-v1"]], content: text, createdAt: time))
        }
        let locatorEvent = try await event(content)
        let qr = try InstanceConnection.parse(code(wire(locatorEvent)), now: f.clock)
        for invalid in [content.replacingOccurrences(of: "43111", with: "0"), content.replacingOccurrences(of: "43111", with: "65536"),
                        content.replacingOccurrences(of: ".fips", with: ".invalid"), content.replacingOccurrences(of: "\"preferred\":\"fips\"", with: "\"preferred\":\"https\"")] {
            let e = try await event(invalid)
            XCTAssertThrowsError(try InstanceConnection.parse(code(wire(e)), now: f.clock))
        }
        let port80 = try await event(content.replacingOccurrences(of: "43111", with: "80"))
        XCTAssertFalse(try InstanceConnection.parse(code(wire(port80)), now: f.clock).origin(mode: "fips").description.hasSuffix(":80"))
        let nonce = String(repeating: "ab", count: 32), url = f.request_url
        func proof(_ expires: Int, time: Int = 1806667200, extra: String = "") async throws -> NostrEvent {
            let q = NostrSerialization.quote
            return try await event("{\"nonce\":\(q(nonce)),\"service_npub\":\(q(TestKeys.npub)),\"request_url\":\(q(url)),\"expires_at\":\(expires)\(extra)}", kind: 30384, time: time)
        }
        let shortProof = try await proof(f.clock + 10, time: f.clock + 5)
        XCTAssertNoThrow(try qr.verifyProof(shortProof, nonce: nonce, url: url, now: f.clock))
        for e in [try await proof(f.clock), try await proof(f.clock + 61), try await proof(f.clock + 10, time: f.clock + 6),
                  try await proof(f.clock + 10, time: f.clock - 61), try await proof(f.clock + 10, extra: ",\"workspace_id\":\"unwanted\"")] {
            XCTAssertThrowsError(try qr.verifyProof(e, nonce: nonce, url: url, now: f.clock))
        }
    }

    func testSelectedRouteDenialIsPublicAndNeverFallsBack() async throws {
        let f = try fixture(), qr = try InstanceConnection.parse(f.code, now: f.clock)
        for mode in qr.modes {
            let transport = StubTransport { _ in (403, ["error": "denied"]) }
            do { _ = try await qr.prove(mode: mode, transport: transport); XCTFail("expected denial") } catch {}
            XCTAssertEqual(transport.recorded.count, 1)
            let request = try XCTUnwrap(transport.recorded.first)
            XCTAssertEqual(request.url?.host, try qr.origin(mode: mode).url.host)
            XCTAssertEqual(request.url?.path, "/api/v4/installation/identity-proof")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.httpBody)
            let nonce = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first!.value!
            XCTAssertEqual(nonce.count, 64)
        }
    }
}
