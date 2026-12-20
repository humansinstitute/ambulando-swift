import XCTest
@testable import AmbulandoCore

private actor LibraryServer: HTTPTransport {
    let owner: String
    var item: AgentMailbox.Item?
    var puts = 0
    var gets = 0
    init(_ owner: String) { self.owner = owner }
    func send(_ request: URLRequest) async throws -> (Data,HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let auth = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        let event = try JSONDecoder().decode(NostrEvent.self, from: XCTUnwrap(Data(base64Encoded: String(auth.dropFirst(6)))))
        XCTAssertTrue(SignatureVerifier.verify(event))
        XCTAssertEqual(event.pubkey,owner)
        XCTAssertEqual(event.kind,27235)
        XCTAssertEqual(event.tags,NIP98.tags(url: url, method: request.httpMethod!, body: request.httpBody))
        XCTAssertNil(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"))
        func response(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        let path = "/api/v4/user/private/ambulando_apps_v1"
        if let body = request.httpBody {
            puts += 1
            XCTAssertEqual(url.path,path + "/library")
            XCTAssertEqual(request.httpMethod,"PUT")
            let fields = try JSONDecoder().decode([String:String].self, from: body)
            XCTAssertEqual(Set(fields.keys),["expected_revision","ciphertext"])
            XCTAssertFalse(String(decoding:body,as:UTF8.self).contains("example.org"))
            if puts > 1 { return (Data(), response(409)) }
            XCTAssertEqual(fields["expected_revision"],"0")
            item = .init(key:"library",revision:"1",ciphertext:try XCTUnwrap(fields["ciphertext"]),updated_at:"")
            return (try JSONEncoder().encode(item),response(200))
        }
        gets += 1
        XCTAssertEqual(url.path,path)
        if url.query == nil {
            return (Data(#"{"items":[{"key":"a","revision":"1","ciphertext":"","updated_at":""}],"next_after":"a"}"#.utf8),response(200))
        }
        XCTAssertEqual(url.query,"after=a")
        return (try JSONEncoder().encode(["items":[item].compactMap { $0 }]),response(200))
    }
}

final class PersonalAppsTests: XCTestCase {
    func testLibrary() async throws {
        let fixture = URL(fileURLWithPath:#filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/unified-app-entry.json")
        let entry = try JSONDecoder().decode(PersonalApp.self,from:Data(contentsOf:fixture))
        let identity = try await makeIdentity()
        let hex = try await identity.publicKeyHex()
        let server = LibraryServer(hex)
        func sync(_ service: String) throws -> PersonalAppSync {
            try PersonalAppSync(origin:TowerOrigin(service),hex:hex,identity:identity,transport:server)
        }
        let client = try sync("https://one.test")
        let base = try await client.read()
        XCTAssertEqual(try base.migrate([(.agent,entry),(.imposed,entry)]).entries,[])
        XCTAssertEqual(try base.migrate([(.explicit,entry),(.explicit,entry)]).entries,[entry])
        var other = entry
        other.state = .active
        XCTAssertEqual(try base.migrate([(.explicit,entry),(.explicit,other)]).review.count,2)
        let op = UUID()
        guard case .saved(let saved) = try await client.save(base:base,entries:[entry],operation:op) else { return XCTFail() }
        XCTAssertNil(saved.entries.first?.thumbnail)
        XCTAssertEqual(saved.entries,[entry])
        XCTAssertEqual(try saved.migrate([(.explicit,entry)]).entries,[entry])
        guard case .saved = try await client.save(base:base,entries:[entry],operation:op) else { return XCTFail() }
        let before = await server.gets
        guard case .review(let conflict) = try await client.save(base:saved,entries:[other],operation:UUID()) else { return XCTFail() }
        XCTAssertEqual(conflict,saved)
        let after = await server.gets
        XCTAssertEqual(after-before,4)
        do { _ = try await sync("https://two.test").read(); XCTFail() } catch LibraryFailure.invalid {}
        other.overrides["description"] = String(repeating:"🍓",count:17000)
        do { _ = try await client.save(base:saved,entries:[other],operation:UUID()); XCTFail() } catch LibraryFailure.full {}
        let writes = await server.puts
        XCTAssertEqual(writes,2)
    }
}
