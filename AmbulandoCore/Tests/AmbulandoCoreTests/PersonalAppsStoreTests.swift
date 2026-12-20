import XCTest
@testable import AmbulandoCore

final class PersonalAppsStoreTests: XCTestCase {
    func testOfflineRestartTombstones() async throws {
        let root = temporaryDirectory()
        let identity = try await makeIdentity()
        let sync = WorkspaceSync(store:try LocalStore(directory:temporaryDirectory()),engine:SyncEngine(),identity:identity,
            transport:StubTransport { _ in throw URLError(.notConnectedToInternet) })
        func store(_ origin:String = "https://tower.example") throws -> PersonalAppStore {
            let connection = ConnectionRecord(origin:try TowerOrigin(origin),signerNpub:TestKeys.npub,towerNpub:nil)
            return try PersonalAppStore(connection:connection,sync:sync,root:root)
        }
        let first = try store()
        let empty = try await first.cached()
        let item = try PersonalApp.make(kind:"web",ref:"https://EXAMPLE.org:443",name:"Site")
        XCTAssertEqual(item.id,"web:https://example.org/")
        XCTAssertThrowsError(try PersonalApp.make(kind:"web",ref:"https://example.org/?token=secret",name:"Site"))
        let draft = try await first.edit([item],replacing:empty)
        do { _ = try await first.refresh(); XCTFail() } catch {}
        let second = try store()
        let restarted = try await second.cached()
        XCTAssertEqual(draft,restarted)
        XCTAssertTrue(restarted.pending)
        let other = try await store("https://other.example").cached()
        XCTAssertTrue(other.entries.isEmpty)
        var removed = item
        removed.state = .removed
        let tombstone = try await second.edit([removed],replacing:restarted)
        do { _ = try await second.edit([item],replacing:tombstone); XCTFail() } catch LibraryFailure.invalid {}
        do { _ = try await second.edit([],replacing:tombstone); XCTFail() } catch LibraryFailure.invalid {}
        let back = try await second.edit([item],replacing:tombstone,readd:item.id)
        XCTAssertEqual(back.entries,[item])
    }

    func testStaticRelease() throws {
        XCTAssertTrue(try AppMarketplace.releases().isEmpty)
        let valid = Data("<!doctype html><html><body><p>Read me</p></body></html>".utf8)
        XCTAssertTrue(try AppMarketplace.document(valid,digest:SHA256Hex.of(valid)).contains("Read me"))
        XCTAssertThrowsError(try AppMarketplace.document(valid,digest:"bad"))
        for unsafe in ["<script></script>","<img>","<p onclick='x'></p>","<p></div>"] {
            let data = Data("<!doctype html><html>\(unsafe)</html>".utf8)
            XCTAssertThrowsError(try AppMarketplace.document(data,digest:SHA256Hex.of(data)))
        }
    }
}

extension PersonalAppsStoreTests {
    func testUnsupportedServiceNeverFallsBack() async throws {
        let identity = try await makeIdentity()
        let transport = StubTransport { _ in (404,["error":"not_found"]) }
        let sync = WorkspaceSync(store:try LocalStore(directory:temporaryDirectory()),engine:SyncEngine(),
                                 identity:identity,transport:transport)
        let connection = ConnectionRecord(origin:try TowerOrigin("https://unsupported.example"),signerNpub:TestKeys.npub,towerNpub:nil)
        let root = temporaryDirectory()
        let store = try PersonalAppStore(connection:connection,sync:sync,root:root)
        let initial = try await store.cached()
        let item = try PersonalApp.make(kind:"web",ref:"https://example.org/",name:"Private name")
        let pending = try await store.edit([item],replacing:initial)
        for _ in 0..<2 {
            do { _ = try await store.refresh(); XCTFail("Missing route treated as empty") }
            catch TowerError.http(status:404,code:_,stage:_) {}
        }
        let reopened = try PersonalAppStore(connection:connection,sync:sync,root:root)
        let saved = try await reopened.cached()
        XCTAssertEqual(saved,pending)
        XCTAssertEqual(transport.recorded.count,2)
        for request in transport.recorded {
            XCTAssertEqual(request.url?.absoluteString,"https://unsupported.example/api/v4/user/private/ambulando_apps_v1")
            XCTAssertEqual(request.httpMethod,"GET")
            XCTAssertNil(request.httpBody)
        }
    }
}
