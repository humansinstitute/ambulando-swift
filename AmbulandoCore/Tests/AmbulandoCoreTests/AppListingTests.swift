#if os(macOS)
import XCTest
@testable import AmbulandoCore

@MainActor
final class AppListingTests: XCTestCase {
    func testSiteOverridesReloadAndPinIdentity() throws {
        let inventory = MacSiteListing(scope: "a", siteID: "file", name: "Inventory", host: "inventory.ambulando")
        let other = MacSiteListing(scope: "a", siteID: "signed", name: "Other", host: "other.ambulando")
        let foreign = MacSiteListing(scope: "b", siteID: "foreign", name: "Other", host: "other.ambulando")
        let sites = [inventory, other, foreign]
        var saved = MacSiteCatalog()
        func reload() throws -> MacSiteListing {
            saved = try JSONDecoder().decode(MacSiteCatalog.self, from: JSONEncoder().encode(saved))
            return try XCTUnwrap(saved.listings(scope: "a", sites: sites).first)
        }
        XCTAssertEqual(try reload(), inventory)
        var draft = AppListingDraft(name: "Stock", destination: "https://other.ambulando/", detail: "Count", thumbnail: "https://example.org/icon.png")
        XCTAssertThrowsError(try inventory.applying(.edit(draft), sites: [inventory, foreign]))
        let duplicate = MacSiteListing(scope: "a", siteID: "another", name: "Duplicate", host: "other.ambulando")
        XCTAssertThrowsError(try inventory.applying(.edit(draft), sites: sites + [duplicate]))
        try saved.change(.edit(draft), row: inventory, sites: sites)
        var row = try reload()
        XCTAssertEqual(row.draft, draft)
        XCTAssertEqual(row.target, other.id)
        XCTAssertEqual(row.id, inventory.id)
        XCTAssertEqual(saved.listings(scope: "b", sites: sites), [foreign])
        XCTAssertThrowsError(try saved.change(.archive, row: inventory, sites: sites))
        draft.thumbnail = ""
        draft.destination = "inventory.ambulando"
        XCTAssertEqual(draft.normalizedDestination, "https://inventory.ambulando")
        XCTAssertNil(LauncherLogoSource("https://inventory.ambulando/icon.png"))
        try saved.change(.edit(draft), row: row, sites: sites)
        row = try reload()
        XCTAssertEqual(row.target, inventory.id)
        XCTAssertEqual(row.draft.thumbnail, "")
        try saved.change(.archive, row: row, sites: sites)
        row = try reload()
        XCTAssertEqual(row.status, "archived")
        try saved.change(.restore, row: row, sites: sites)
        row = try reload()
        XCTAssertEqual(row.status, "active")
        try saved.change(.delete, row: row, sites: sites)
        XCTAssertEqual(try reload(), other)
        XCTAssertEqual(sites.first, inventory)
    }

    func testManualAgentLinkAndInvalidNSite() throws {
        var saved = MacSiteCatalog()
        let manual = MacSiteListing(scope: "a")
        var draft = AppListingDraft(name: "Agent", destination: "https://inventory.ambulando/path")
        XCTAssertNotNil(draft.validationError)
        draft.destination = "https://agent.example.org/profile"
        try saved.change(.edit(draft), row: manual, sites: [])
        let row = try XCTUnwrap(saved.listings(scope: "a", sites: []).first)
        XCTAssertNil(row.target)
        XCTAssertEqual(row.draft, draft)
        draft.destination += "/new"
        try saved.change(.edit(draft), row: row, sites: [])
        XCTAssertEqual(saved.listings(scope: "a", sites: []).first?.draft, draft)
        XCTAssertTrue(saved.listings(scope: "b", sites: []).isEmpty)
    }

    func testArchivedListingDoesNotDisplaceLastActiveCard() async throws {
        let h = try await SurfaceHarness.make()
        h.tower.seedWapp(title: "Old", launchURL: "https://old.example", sortOrder: 0, owner: TestKeys.npub, status: "archived")
        for index in 1...TowerAPI.personalWappLimit {
            h.tower.seedWapp(title: "App \(index)", launchURL: "https://apps.example/\(index)", sortOrder: index, owner: TestKeys.npub)
        }
        await h.sync.refreshToolbox(h.connection, h.workspace)
        await h.idle()
        let active = try await h.store.reader.personalWapps(connectionId: h.connection.id, workspaceId: h.workspace.id)
        XCTAssertEqual(active.count, TowerAPI.personalWappLimit)
        XCTAssertEqual(active.last?.title, "App \(TowerAPI.personalWappLimit)")
    }

    func testListingLifecycle() async throws {
        let h = try await SurfaceHarness.make()
        let id = h.tower.seedWapp(title: "Library", launchURL: "https://old.example", sortOrder: 1, owner: TestKeys.npub)
        let c = h.connection, w = h.workspace
        func reload() async throws -> [PersonalWappRecord] {
            await h.sync.refreshToolbox(c, w, force: true)
            await h.idle()
            return try await h.store.reader.personalWapps(connectionId: c.id, workspaceId: w.id)
        }
        let initial = try await reload()
        let row = try XCTUnwrap(initial.first)
        let otherWorkspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId2, label: "Other")))
        do {
            try await h.sync.changeListing(.delete, row: row, connection: c, workspace: otherWorkspace)
            XCTFail("Cross-workspace mutation")
        } catch {}
        let store = h.store
        let live = LiveQuery<[PersonalWappRecord]>(initial: [])
        live.start(store: store, matches: { $0.workspaceId == w.id && $0.table == .toolbox }) {
            try await store.reader.personalWapps(connectionId: c.id, workspaceId: w.id)
        }
        defer { live.stop() }
        func expectGrid(_ rows: [PersonalWappRecord]) async throws {
            for _ in 0..<150 where !live.loaded || live.value != rows {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(live.loaded)
            XCTAssertEqual(live.value, rows)
        }
        try await expectGrid([row])
        var draft = AppListingDraft(row)
        for url in ["http://old.example", "https://user@host.example", "file:///tmp", "https://a b.com", "https://example.org:99999"] {
            draft.destination = url
            XCTAssertNotNil(draft.validationError)
        }
        draft.destination = "https://new.example/open"
        draft.name = "Books"
        draft.detail = "Read"
        draft.thumbnail = "https://127.0.0.1/image"
        XCTAssertNotNil(draft.validationError)
        draft.thumbnail = "https://cdn.example/books.png"
        let edited = try await h.sync.changeListing(.edit(draft), row: row, connection: c, workspace: w)
        try await expectGrid([edited])
        do {
            try await h.sync.changeListing(.archive, row: row, connection: c, workspace: w)
            XCTFail("Stale edit")
        } catch {}
        let afterEdit = try await reload()
        XCTAssertEqual(afterEdit, [edited])
        XCTAssertEqual(edited.title, draft.name)
        XCTAssertEqual(edited.description, draft.detail)
        XCTAssertEqual(edited.safeLaunchURL?.absoluteString, draft.destination)
        XCTAssertEqual(edited.iconURL, draft.thumbnail)
        draft.thumbnail = ""
        let cleared = try await h.sync.changeListing(.edit(draft), row: edited, connection: c, workspace: w)
        XCTAssertTrue(cleared.logoCandidates.isEmpty)
        h.tower.deny(record: id)
        do {
            try await h.sync.changeListing(.delete, row: cleared, connection: c, workspace: w)
            XCTFail("denied delete")
        } catch {}
        h.tower.allow(record: id)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await h.sync.changeListing(.delete, row: cleared, connection: c, workspace: w)
        }
        do { try await cancelled.value; XCTFail("cancelled delete") } catch is CancellationError {}
        let remaining = try await reload()
        XCTAssertEqual(remaining, [cleared])
        let archived = try await h.sync.changeListing(.archive, row: cleared, connection: c, workspace: w)
        try await expectGrid([])
        let grid = try await reload()
        XCTAssertTrue(grid.isEmpty)
        let archive = try await h.store.reader.archivedListings(connectionId: c.id, workspaceId: w.id)
        XCTAssertEqual(archive, [archived])
        let other = try await h.store.reader.archivedListings(connectionId: c.id, workspaceId: Fixtures.workspaceId2)
        XCTAssertTrue(other.isEmpty)
        let restored = try await h.sync.changeListing(.restore, row: archived, connection: c, workspace: w)
        try await expectGrid([restored])
        let active = try await reload()
        XCTAssertEqual(active, [restored])
        try await h.sync.changeListing(.delete, row: restored, connection: c, workspace: w)
        try await expectGrid([])
        let deleted = try await reload()
        let deletedArchive = try await h.store.reader.archivedListings(connectionId: c.id, workspaceId: w.id)
        XCTAssertTrue(deleted.isEmpty && deletedArchive.isEmpty)
    }

    func testBlossomThumbnailAuthorizationRequiresUnlockedMatchingSigner() async throws {
        struct FixtureSecrets: VaultSecretStore {
            func read() throws -> Data? { Data(repeating: 7, count: 32) }
            func write(_ data: Data) throws {}
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = IdentityService(vaultURL: directory.appendingPathComponent("test"), secrets: FixtureSecrets())
        let key = Bech32.encode(hrp: "nsec", data: Data(repeating: 3, count: 32))
        let state = try await identity.importIdentity(nsec: key, pin: "123456")
        let signer = try XCTUnwrap(state.npub)
        let hash = String(repeating: "ab", count: 32)
        let authorization = try await identity.authorizeBlossomThumbnailUpload(sha256Hex: hash, signer: signer)
        XCTAssertTrue(SignatureVerifier.verify(authorization))
        XCTAssertEqual(authorization.kind, 24242)
        XCTAssertTrue(authorization.tags.contains(["t", "upload"]))
        XCTAssertTrue(authorization.tags.contains(["x", hash]))
        XCTAssertTrue(authorization.tags.contains(["server", "blossom.primal.net"]))
        XCTAssertEqual(authorization.content, "Upload app thumbnail")
        do {
            _ = try await identity.authorizeBlossomThumbnailUpload(sha256Hex: hash, signer: "not-an-npub")
            XCTFail("Invalid signer authorized publication")
        } catch let error as IdentityError {
            XCTAssertEqual(error, .signerMismatch)
        }
        _ = await identity.lock()
        do {
            _ = try await identity.authorizeBlossomThumbnailUpload(sha256Hex: hash, signer: signer)
            XCTFail("Locked identity authorized publication")
        } catch let error as IdentityError {
            XCTAssertEqual(error, .locked)
        }
    }
}
#endif
