import XCTest
@testable import AmbulandoCore

final class PersonalAppsStoreTests: XCTestCase {
    func testRestoredNappletThumbnailEditSurvivesRestart() async throws {
        let root = temporaryDirectory()
        let sync = WorkspaceSync(store: try LocalStore(directory: temporaryDirectory()), engine: SyncEngine(),
            identity: try await makeIdentity(), transport: StubTransport { _ in
                XCTFail("Local edits must stay offline")
                throw URLError(.notConnectedToInternet)
            })
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"),
            signerNpub: TestKeys.npub, towerNpub: nil)
        let store = try PersonalAppStore(connection: connection, sync: sync, root: root)
        let source = try PersonalApp.make(kind: "napplet", ref: UUID().uuidString.lowercased() + "/library",
            name: "Army Library", description: "Fixture")
        let empty = try await store.cached()
        let restored = try await store.migrate([source], replacing: empty)
        let row = try XCTUnwrap(restored.entries.first)
        let url = "https://example.fixture.cloud"
        let edited = try row.edited(name: row.title, description: row.summary, destination: row.destination, thumbnail: url)
        XCTAssertEqual(edited.definition, source.definition)
        XCTAssertEqual(edited.overrides, ["thumbnail_url": url + "/"])
        let saved = try await store.edit([edited], replacing: restored)
        let reopened = try PersonalAppStore(connection: connection, sync: sync, root: root)
        let snapshot = try await reopened.cached()
        XCTAssertEqual(snapshot, saved)
        XCTAssertEqual(snapshot.entries, [edited])
        XCTAssertTrue(snapshot.pending)
    }

    func testBackfillAfterMigrationAndRestart() async throws {
        let root = temporaryDirectory()
        let sync = WorkspaceSync(store:try LocalStore(directory:temporaryDirectory()),engine:SyncEngine(),
            identity:try await makeIdentity(),transport:StubTransport { _ in throw URLError(.notConnectedToInternet) })
        let connection = ConnectionRecord(origin:try TowerOrigin("https://tower.example"),signerNpub:TestKeys.npub,towerNpub:nil)
        let store = try PersonalAppStore(connection:connection,sync:sync,root:root)
        let prefix = UUID().uuidString.lowercased() + "/"
        let site = try PersonalApp.make(kind:"nsite",ref:"https://inventory.ambulando",name:"Inventory")
        let napplet = try PersonalApp.make(kind:"napplet",ref:prefix + "stock",name:"Stock")
        let file = try PersonalApp.make(kind:"file",ref:prefix + UUID().uuidString.lowercased(),name:"Report")
        let archived = try PersonalApp.make(kind:"napplet",ref:prefix + "older",name:"Older")
        var edited = archived
        edited.overrides["name"] = "Keep this"
        edited.state = .archived
        var removed = file
        removed.state = .removed
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let initial = try await store.cached()
        var prior = try await store.edit([edited,removed],replacing:initial)
        prior.operation = nil
        prior.base = PersonalLibrary(schema:1,service:prior.base.service,owner:prior.base.owner,
            namespace:prior.base.namespace,key:"library",revision:"1",op_id:UUID().uuidString,entries:prior.entries)
        prior.migrated.insert(SHA256Hex.of(try encoder.encode(site)))
        let dbURL = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:root.appendingPathComponent("PersonalApps"),
            includingPropertiesForKeys:nil).first { $0.pathExtension == "sqlite" })
        let db = try SQLiteConnection(path:dbURL.path,readOnly:false)
        try db.prepare("UPDATE library SET snapshot=? WHERE slot=1").run([.blob(try encoder.encode(prior))])
        let sources = [archived,file,napplet,napplet,site,site]
        let next = try await store.migrate(sources,replacing:prior)
        XCTAssertEqual(next.entries.count,4)
        XCTAssertTrue(next.entries.contains(edited) && next.entries.contains(removed))
        XCTAssertEqual(Set(next.entries.map(\.id)),Set(sources.map(\.id)))
        XCTAssertTrue(next.pending && next.suggestions.isEmpty)
        let reopened = try PersonalAppStore(connection:connection,sync:sync,root:root)
        let restarted = try await reopened.cached()
        XCTAssertEqual(restarted,next)
        XCTAssertTrue(PersonalAppStore.missingInstallations(sources,in:restarted.entries).isEmpty)
    }

    func testInstallConsentCreatesDedupesAndRestoresFileCard() async throws {
        let sync = WorkspaceSync(store:try LocalStore(directory:temporaryDirectory()),engine:SyncEngine(),
            identity:try await makeIdentity(),transport:StubTransport { _ in throw URLError(.notConnectedToInternet) })
        let connection = ConnectionRecord(origin:try TowerOrigin("https://tower.example"),signerNpub:TestKeys.npub,towerNpub:nil)
        let store = try PersonalAppStore(connection:connection,sync:sync,root:temporaryDirectory())
        let workspace = UUID().uuidString.lowercased(), file = UUID().uuidString.lowercased()
        let other = try PersonalApp.make(kind:"web",ref:"https://example.org/",name:"Site")
        let start = try await store.edit([other],replacing:try await store.cached())
        let card = try NSiteAppCard.entry(workspaceID:workspace,fileID:file,name:"Tracker")
        let added = try await store.addInstalled(card,replacing:start)
        XCTAssertEqual(added.entries.map(\.id),[other.id,card.id])
        XCTAssertTrue(added.pending)
        // A second consent (update or reinstall) never duplicates or overwrites user edits.
        var renamed = try XCTUnwrap(added.entries.last)
        renamed.overrides["name"] = "My tracker"
        let edited = try await store.edit([other,renamed],replacing:added)
        let again = try await store.addInstalled(card,replacing:edited)
        XCTAssertEqual(again,edited)
        // Removal keeps a tombstone; only an explicit consent restores it.
        var removed = renamed
        removed.state = .removed
        let tombstone = try await store.edit([other,removed],replacing:again)
        let restored = try await store.addInstalled(card,replacing:tombstone)
        XCTAssertEqual(restored.entries.first { $0.id == card.id }?.state,.active)
        XCTAssertEqual(restored.entries.first { $0.id == card.id }?.title,"My tracker")
    }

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
