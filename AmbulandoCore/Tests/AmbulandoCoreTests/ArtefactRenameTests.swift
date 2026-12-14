import XCTest
@testable import AmbulandoCore

final class ArtefactRenameTests: XCTestCase {
    func testMetadataOnlyRenameReloadAndConflict() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let bytes = Data("Unchanged".utf8)
        let doc = h.work.seedDoc(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Original", body: bytes, contentType: "text/plain")
        let file = h.work.seedFile(channel: Fixtures.channel1, scope: Fixtures.scopeA, name: "Original.html", bytes: bytes, contentType: "text/html")
        let sync = h.sync
        let w = h.workspace.id
        func reload() async throws -> (DocRecord, FileRecord) {
            await sync.refreshDocs(h.connection, h.workspace, force: true)
            await sync.refreshFiles(h.connection, h.workspace, force: true)
            await h.engine.waitUntilIdle()
            let d = try await h.store.reader.doc(workspaceId: w, id: doc)
            let f = try await h.store.reader.file(workspaceId: w, id: file)
            return (try XCTUnwrap(d), try XCTUnwrap(f))
        }
        let (d, f) = try await reload()
        for target in [ArtefactRename.document(d), .file(f)] {
            XCTAssertNil(target.changedTitle(" \n "))
            XCTAssertNil(target.changedTitle(target.title))
            try await sync.renameArtefact(h.connection, h.workspace, target: target, title: "  Revised  ")
            do {
                try await sync.renameArtefact(h.connection, h.workspace, target: target, title: "Stale")
                XCTFail("Reused an obsolete revision")
            } catch TowerError.http(409, _, _) {}
        }
        XCTAssertEqual(h.work.doc(doc)?["title"] as? String, "Revised")
        XCTAssertEqual(h.work.file(file)?["display_name"] as? String, "Revised")
        _ = try await h.store.writer.upsertDocs(workspaceId: w, [], completeChannel: Fixtures.channel1)
        _ = try await h.store.writer.upsertFiles(workspaceId: w, [], completeChannel: Fixtures.channel1)
        let (updatedDoc, updatedFile) = try await reload()
        XCTAssertEqual(updatedDoc.title, "Revised")
        XCTAssertEqual(updatedFile.displayName, "Revised")
        XCTAssertEqual(updatedDoc.rowVersion, d.rowVersion + 1)
        XCTAssertEqual(updatedFile.rowVersion, f.rowVersion + 1)
        XCTAssertEqual(updatedDoc.storageObjectId, d.storageObjectId)
        XCTAssertEqual(updatedFile.storageObjectId, f.storageObjectId)
        XCTAssertEqual(updatedFile.sha256, f.sha256)
        XCTAssertEqual(h.work.docBody(doc), bytes)
        XCTAssertEqual(ArtefactType.file(updatedFile), .html)
    }

    func testAccessHints() throws {
        var row: [String: Any] = ["workspace_id": Fixtures.workspaceId, "channel_id": Fixtures.channel1,
                                  "id": UUID().uuidString, "row_version": "3"]
        for allowed in [false, true] {
            row["can_edit"] = allowed
            let bytes = try JSONSerialization.data(withJSONObject: row)
            XCTAssertEqual(ArtefactRename.document(try DocRecord(raw: bytes)).editable(core: true), allowed)
            XCTAssertEqual(ArtefactRename.file(try FileRecord(raw: bytes)).editable(core: true), allowed)
        }
    }
}

extension ArtefactRenameTests {
    func testCoreRenameUsesOnlyMetadataAndOriginalRevision() async throws {
        let h = try await WorkHarness.make()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let origin = try TowerOrigin(h.connection.origin)
        let schema = try CoreApplicationSchema.bundled()
        let w = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil,
                                towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: h.connection, workspace: w)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        for doc in [true, false] {
            let id = UUID().uuidString.lowercased(), field = doc ? "title" : "display_name"
            let table = doc ? "docs" : "files"
            let head = RenameHead()
            let transport = StubTransport { request in
                let path = try XCTUnwrap(request.url?.path)
                let body = try request.httpBody.map { try CoreJSON.parse($0) }
                if path.hasSuffix("/authority") {
                    return (200, ["workspace_id": w.id, "members": [["npub": TestKeys.npub, "actor_id": Fixtures.scopeA]]])
                }
                if path.hasSuffix("/resources/graph") {
                    let resource: [String: Any] = ["id": Fixtures.channel1, "effective_permissions": ["read": true, "write": true]]
                    return (200, ["workspace_id": w.id, "app_npub": w.appNpub, "access_revision": "1", "resources": [resource]])
                }
                if path.hasSuffix("/edit-sessions/acquire") {
                    XCTAssertTrue(doc)
                    return (200, ["session": ["id": Fixtures.channel2, "lease_token": "test", "mode": "exclusive",
                        "editor_session_id": try XCTUnwrap(body?["editor_session_id"]?.text),
                        "holder_actor_npub": TestKeys.npub, "expires_at": "2030-01-01T00:00:00Z"]])
                }
                if path.hasSuffix("/release") { return (200, ["released": true]) }
                if path.hasSuffix("/tables/\(table)/rows/\(id)") {
                    let saved = head.committed
                    return (200, ["row": ["id": id, "workspace_id": w.id, "row_version": saved ? "4" : "3", "activity_version": saved ? "7" : "6",
                                           "container_id": Fixtures.channel1, field: saved ? "Revised" : "Initial", "content_state": "ready"]])
                }
                guard path.hasSuffix("/resources/transaction") else { throw TowerError.unsafePath }
                let ops = try XCTUnwrap(body?["ops"]?.values)
                XCTAssertEqual(ops.count, doc ? 2 : 1)
                if doc { XCTAssertEqual(ops.first?["kind"]?.text, "edit_session_assert") }
                let patch = try XCTUnwrap(ops.last)
                XCTAssertEqual(patch["key"]?.text, id)
                XCTAssertEqual(patch["table"]?.text, table)
                XCTAssertEqual(patch["expected_row_version"]?.text, "3")
                XCTAssertEqual(patch["data"], .object([field: .string("Revised"), "activity_version": .string("7")]))
                head.commit()
                return (200, ["status": "committed", "client_mutation_id": try XCTUnwrap(body?["client_mutation_id"]?.text)])
            }
            let client = TowerClient(origin: origin, transport: transport, signer: h.chat.identity)
            let backend = try CoreBackendClient(client: client, boundary: backendBoundary) { backendBoundary }
            let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
            let sync = WorkspaceSync(store: h.store, engine: h.engine, identity: h.chat.identity,
                                     transport: FreshCoreTransport(app: app, store: h.store))
            let raw = try JSONSerialization.data(withJSONObject: ["workspace_id": w.id, "channel_id": Fixtures.channel1,
                "id": id, "can_edit": true, "row_version": 3, field: "Initial"])
            let target = doc ? ArtefactRename.document(try DocRecord(raw: raw)) : .file(try FileRecord(raw: raw))
            try await sync.renameArtefact(h.connection, w, target: target, title: "Revised")
            XCTAssertTrue(head.committed)
            XCTAssertEqual(transport.recorded.filter { $0.url?.path.hasSuffix("/release") == true }.count, doc ? 1 : 0)
        }
    }
}


private final class RenameHead: @unchecked Sendable {
    private let lock = NSLock()
    private var saved = false
    var committed: Bool { lock.withLock { saved } }
    func commit() { lock.withLock { saved = true } }
}
