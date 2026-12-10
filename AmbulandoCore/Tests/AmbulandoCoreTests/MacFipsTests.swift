import XCTest
@testable import AmbulandoCore

final class FipsEndpointTests: XCTestCase {
    let peer = "npub109684nue495hq240u3dqzyf2kltk23u3mqkk9l44ga6szed4jcysramf74"
    func testCanonicalPeerAndPinnedAddress() throws {
        let value = try FipsEndpoint(URL(string: "http://\(peer).fips:43100/api/v4/x?cursor=a%20b")!)
        XCTAssertEqual(value.ipv6, "fd87:f2eb:de48:6212:be46:3c95:4494:49ec")
        XCTAssertEqual(value.port, 43100)
        XCTAssertEqual(value.origin, "http://\(peer).fips:43100")
        for text in ["https://\(peer).fips:43100", "http://\(peer).FIPS:43100", "http://\(peer).fips.:43100", "http://u@\(peer).fips", "http://npub1abc.fips", "http://\(peer).fips:0", "http://\(peer).%66ips:43100"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertTrue(FipsEndpoint.isProtected(url), text)
            XCTAssertThrowsError(try FipsEndpoint(url), text)
        }
    }
    func testOrdinaryAdaptersRefuseProtectedAliases() async throws {
        for text in ["http://\(peer).fips:43100", "https://\(peer).fips.", "https://\(peer).%66ips"] {
            let request = URLRequest(url: try XCTUnwrap(URL(string: text)))
            do { _ = try await URLSessionTransport().send(request); XCTFail(text) }
            catch { XCTAssertEqual(error as? TowerError, .fipsNotSupported) }
            do { _ = try await URLSessionEventStreamTransport().open(request); XCTFail(text) }
            catch { XCTAssertEqual(error as? TowerError, .fipsNotSupported) }
        }
    }
    #if os(macOS) || os(iOS)
    func testCanonicalOriginAndDescriptorTransportBinding() throws {
        let value = "http://\(peer).fips:43100"
        let origin = try TowerOrigin(value)
        XCTAssertTrue(origin.isFips)
        XCTAssertEqual(try origin.url(path: "/api/v4/storage/x").absoluteString, value + "/api/v4/storage/x")
        for text in [value + "/x", value + "?q=1", value + "#fragment"] { XCTAssertThrowsError(try TowerOrigin(text)) }
        var descriptor = Fixtures.descriptor(origin: "https://tower.example")
        var services = descriptor["services"] as! [[String: Any]]
        services[0]["transports"] = ["fips": ["endpoint": value, "peer_npub": peer, "port": 43100]]
        descriptor["services"] = services
        XCTAssertTrue(try NStackDescriptor.parse(Fixtures.json(descriptor), expectedOrigin: origin).advertisesFIPS)
        for bad in [["endpoint": value, "peer_npub": TestKeys.npub, "port": 43100] as [String: Any],
                    ["endpoint": value + "/x", "peer_npub": peer, "port": 43100],
                    ["endpoint": value, "peer_npub": peer, "port": 43101]] {
            services[0]["transports"] = ["fips": bad]; descriptor["services"] = services
            XCTAssertThrowsError(try NStackDescriptor.parse(Fixtures.json(descriptor), expectedOrigin: origin))
        }
    }
    func testFilesUseSelectedSignedRouteAndNeverPresignedPublicHost() async throws {
        let origin = try TowerOrigin("http://\(peer).fips:43100")
        let identity = try await makeIdentity()
        let transport = StubTransport { _ in (200, ["ok": true]) }
        let api = TowerAPI(client: TowerClient(origin: origin, transport: transport, signer: identity))
        let id = "11111111-2222-3333-4444-555555555555"
        let presigned = try await api.presignedDownloadURL(objectId: id)
        XCTAssertNil(presigned)
        XCTAssertTrue(transport.recorded.isEmpty, "FIPS does not even request public object-store URLs")
        let body = Data("mesh-only file".utf8)
        try await api.upload(PreparedObject(objectId: id, uploadURL: "https://public-storage.example/presigned"), bytes: body, contentType: "text/plain")
        let request = try XCTUnwrap(transport.recorded.first)
        XCTAssertEqual(request.url?.absoluteString, origin.description + "/api/v4/storage/" + id)
        XCTAssertEqual(request.httpMethod, "PUT")
        let auth = try decodeAuthorization(request)
        XCTAssertEqual(auth.tags.first, ["u", request.url!.absoluteString])
        XCTAssertTrue(SignatureVerifier.verify(auth))
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String])
        XCTAssertEqual(payload["base64_data"], body.base64EncodedString())
        do {
            try await api.upload(PreparedObject(objectId: id, uploadURL: "https://public-storage.example/presigned"), bytes: Data(count: TowerAPI.fallbackUploadLimit + 1), contentType: "text/plain")
            XCTFail("large uploads must report the existing signed-route limit")
        } catch { XCTAssertEqual(error as? FileTransferError, .fallbackTooLarge) }
        XCTAssertEqual(transport.recorded.count, 1)
    }
    func testConsentRequiredAndRevoked() async throws {
        let transport = NativeFipsTransport()
        let request = URLRequest(url: URL(string: "http://\(peer).fips:43100/.well-known/nstack.json")!)
        let origin = try TowerOrigin(request.url!.absoluteString.replacingOccurrences(of: "/.well-known/nstack.json", with: ""))
        transport.setUnlocked(true)
        transport.approve(origin)
        transport.setUnlocked(false)
        transport.approve(origin) // A late UI continuation cannot reacquire permission while locked.
        for _ in 0..<2 {
            do { _ = try await transport.send(request); XCTFail() }
            catch { XCTAssertTrue(error is MacFipsError) }
            transport.revoke()
        }
    }
    #if os(iOS)
    func testIOSRequiresOwnTunnelAndExactPort() async throws {
        let transport = NativeFipsTransport()
        let approved = try TowerOrigin("http://\(peer).fips:43100")
        let otherPort = try TowerOrigin("http://\(peer).fips:43101")
        transport.setUnlocked(true)
        transport.approve(approved)
        XCTAssertFalse(transport.setTunnelAddress("not an IPv6 address"))
        XCTAssertFalse(transport.setTunnelAddress("2001:db8::1"))

        do {
            _ = try await transport.send(URLRequest(url: approved.url))
            XCTFail("An approved endpoint still requires the app-owned tunnel")
        } catch {
            XCTAssertEqual(error as? MacFipsError, .interfaceUnavailable)
        }
        do {
            _ = try await transport.open(URLRequest(url: otherPort.url))
            XCTFail("Consent does not extend to another port")
        } catch {
            XCTAssertEqual(error as? MacFipsError, .consent)
        }
    }
    #endif

    func testHTTPFramingRejectsAmbiguityAndRedirectRemainsResponse() throws {
        let url = URL(string: "http://\(peer).fips:43100")!
        let head = try FipsHTTPHead.parse(Data("HTTP/1.1 302 Found\r\nLocation: https://other.example\r\nContent-Length: 0".utf8), url: url)
        XCTAssertEqual(head.response.statusCode, 302)
        XCTAssertEqual(head.response.url, url)
        for value in ["HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 1", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip", "HTTP/1.1 100 Continue", "HTTP/1.1 200 OK\r\nContent-Length: -1"] {
            XCTAssertThrowsError(try FipsHTTPHead.parse(Data(value.utf8), url: url))
        }
    }
    final class Fragments: @unchecked Sendable {
        var pieces: [Data]
        var revoked = false
        init(_ pieces: [String]) { self.pieces = pieces.map { Data($0.utf8) } }
        func next() -> Data? { pieces.isEmpty ? nil : pieces.removeFirst() }
    }
    func testBodyFramingAcrossFragmentsAndRevocation() throws {
        let url = URL(string: "http://\(peer).fips:43100")!
        func body(_ headers: String, _ fragments: Fragments) throws -> FipsBodyReader {
            let head = try FipsHTTPHead.parse(Data(("HTTP/1.1 200 OK\r\n" + headers).utf8), url: url)
            return FipsBodyReader(initial: Data(), head: head, method: "GET", read: { fragments.next() }, validate: {
                if fragments.revoked { throw MacFipsError.revoked }
            })
        }
        let reader = try body("Transfer-Encoding: chunked", Fragments(["4\r", "\nWi", "ki\r\n", "5\r\npedia\r\n0\r\n\r\n"]))
        var result = Data()
        while let bytes = try reader.next() { result.append(bytes) }
        XCTAssertEqual(String(decoding: result, as: UTF8.self), "Wikipedia")
        for fragments in [["4\r\nshort"], ["1\r\naXX"], ["zz\r\n"]] {
            let invalid = try body("Transfer-Encoding: chunked", Fragments(fragments))
            XCTAssertThrowsError(try { while try invalid.next() != nil {} }())
        }
        let short = try body("Content-Length: 5", Fragments(["abc"]))
        XCTAssertNotNil(try short.next())
        XCTAssertThrowsError(try short.next())
        let fragments = Fragments(["2\r\nab\r\n0\r\n\r\n"])
        let revoked = try body("Transfer-Encoding: chunked", fragments)
        XCTAssertEqual(try revoked.next(), Data("ab".utf8))
        fragments.revoked = true
        XCTAssertThrowsError(try revoked.next(), "buffered data cannot survive grant revocation")
    }
    #endif

    #if os(macOS)
    func testLivePinnedDescriptorAndSignedDiscoveryWhenConfigured() async throws {
        guard let text = ProcessInfo.processInfo.environment["AMBULANDO_LIVE_FIPS_ORIGIN"] else { throw XCTSkip("explicit FIPS test host not configured") }
        let origin = try TowerOrigin(text), transport = MacFipsTransport()
        transport.setUnlocked(true)
        transport.approve(origin)
        defer { transport.revoke() }
        let identity = try await makeIdentity() // Public fixture identity: not a user credential.
        let api = TowerAPI(client: TowerClient(origin: origin, transport: transport, signer: identity))
        let descriptor = try await api.descriptor()
        let workspaces = try await api.workspaces()
        XCTAssertTrue(descriptor.advertisesFIPS)
        XCTAssertEqual(workspaces.count, 0)
        let request = try await api.streamRequest(workspaceId: Fixtures.workspaceId, appNpub: Fixtures.appNpub, cursor: nil)
        let (head, chunks) = try await transport.open(request)
        defer { chunks.cancel() }
        XCTAssertTrue([401, 403, 404].contains(head.statusCode), "Non-member must not open workspace stream")
        var bytes = Data()
        for try await chunk in chunks { bytes.append(chunk) }
        XCTAssertFalse(bytes.isEmpty)
        transport.revoke()
        do { _ = try await api.descriptor(); XCTFail("revoked grant reused") } catch { XCTAssertTrue(error is MacFipsError) }
    }
    #endif
}
