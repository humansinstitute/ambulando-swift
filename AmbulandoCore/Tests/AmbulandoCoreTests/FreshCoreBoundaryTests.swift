import Foundation
import XCTest
@testable import AmbulandoCore

final class FreshCoreBoundaryTests: XCTestCase {
    func testBundleMatchesCoordinatedAndroidManifestAndRequiresPrivateContracts() throws {
        let schema = try CoreApplicationSchema.bundled()
        XCTAssertEqual(schema.tables.count, 67)
        XCTAssertEqual(schema.sha256, CoreApplicationSchema.bundledSHA256)
        XCTAssertEqual(schema.requiredFeatures["app-owner-storage.v1"], 1)
        XCTAssertEqual(schema.requiredFeatures["app-object-publication.v1"], 1)
        XCTAssertEqual(schema.tables["docs"]?["edit_session_required"]?.flag, true)
        XCTAssertEqual(schema.tables["private_document_uploads"]?["key_scope"]?.text, "actor")
        for name in ["inbox_bindings", "capture_items", "capture_selections", "capture_handoffs"] {
            XCTAssertEqual(schema.tables[name]?["policy"]?["mode"]?.text, "container")
            XCTAssertEqual(schema.tables[name]?["policy"]?["insert"]?.text, "ambulando.manage")
        }
        XCTAssertEqual(schema.tables["capture_preparations"]?["policy"]?["insert"]?.text, "ambulando.write")
        XCTAssertEqual(schema.tables["capture_preparations"]?["policy"]?["update_own"]?.text, "ambulando.write")
        XCTAssertNil(schema.tables["capture_preparations"]?["policy"]?["update_any"]?.text)
        XCTAssertEqual(schema.tables["capture_proposals"]?["profile"]?.text, "IH")
        XCTAssertEqual(schema.tables["proposal_options"]?["profile"]?.text, "IH")
        XCTAssertEqual(schema.tables["proposal_options"]?["foreign_keys"]?.values?.first?["same_creator"]?.flag, true)
        XCTAssertTrue(CoreApplicationSchema.clientRoutingEnabled)
    }
    func testDescriptiveIntentUsesStableBoundaryPartitionedWireUUID() throws {
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let first = try WorkspaceBoundary(connection: ConnectionRecord(origin: TowerOrigin("https://first.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub), workspace: workspace)
        let second = try WorkspaceBoundary(connection: ConnectionRecord(origin: TowerOrigin("https://second.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub), workspace: workspace)
        let intent = "dm:" + Fixtures.channel1
        let wire = CoreApplicationMutations.transactionId(intent, boundary: first)
        XCTAssertEqual(try CoreValidation.uuid(wire), wire)
        XCTAssertEqual(wire, CoreApplicationMutations.transactionId(intent, boundary: first))
        XCTAssertNotEqual(wire, CoreApplicationMutations.transactionId(intent, boundary: second))
        XCTAssertEqual(Fixtures.channel1, CoreApplicationMutations.transactionId(Fixtures.channel1, boundary: first))
    }
    func testClosedWriteGatePreventsSigningAndNetworkButAllowsRead() async throws {
        let origin = try TowerOrigin("https://fresh.example")
        let boundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let transport = StubTransport { _ in (200, ["ok": true]) }
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: boundary, writeActivity: WorkspaceActivity(enabled: false)) { boundary }
        do { _ = try await backend.send(method: "POST", path: "/api/v5/workspaces", body: .object([:])); XCTFail("closed write gate dispatched") }
        catch is CancellationError {}
        XCTAssertTrue(transport.recorded.isEmpty)
        _ = try await backend.send(path: "/api/v5/workspaces")
        XCTAssertEqual(transport.recorded.count, 1)
    }
    func testLogicalIntentReuseRejectedAfterControllerRestartBeforeNetwork() async throws {
        let origin = try TowerOrigin("https://fresh.example"), schema = try CoreApplicationSchema.bundled()
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: schema.appNpub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let transport = StubTransport { _ in throw FreshCoreError("unexpected_network") }
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: try await makeIdentity()), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let store = try LocalStore(directory: temporaryDirectory()), intent = UUID().uuidString.lowercased()
        try await CoreApplicationMutations(app: app, store: store).claimIntent(intentId: intent, logicalInput: .string("original"))
        do { try await CoreApplicationMutations(app: app, store: store).claimIntent(intentId: intent, logicalInput: .string("replacement")); XCTFail("logical intent replaced") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "mutation_intent_reused") }
        XCTAssertTrue(transport.recorded.isEmpty)
    }
    func testFileCommentComponentsMergeIndependentlyAcrossReopen() async throws {
        let directory = temporaryDirectory(), store = try LocalStore(directory: directory)
        func value(_ body: String, _ revision: Int64, _ status: String, _ statusRevision: Int64) -> CoreJSON { .object(["id": .string(Fixtures.channel1), "workspace_id": .string(Fixtures.workspaceId), "file_id": .string(Fixtures.channel1), "body": .string(body), "row_version": .integer(revision), "comment_status": .string(status), "status_row_version": .integer(statusRevision)]) }
        let initial = value("new body", 3, "open", 0), lateStatus = value("old body", 2, "resolved", 1)
        let merged = try CoreFileCommentMerge.merge(initial, lateStatus)
        XCTAssertEqual(merged["body"]?.text, "new body"); XCTAssertEqual(merged["row_version"]?.number, 3)
        XCTAssertEqual(merged["comment_status"]?.text, "resolved"); XCTAssertEqual(merged["status_row_version"]?.number, 1)
        try await store.writer.setState("comment-test", String(decoding: merged.canonicalData(), as: UTF8.self))
        let reopened = try LocalStore(directory: directory)
        let restored = try await reopened.reader.state("comment-test")!
        let final = try CoreFileCommentMerge.merge(CoreJSON.parse(Data(restored.utf8)), value("newest body", 4, "open", 0))
        XCTAssertEqual(final["body"]?.text, "newest body"); XCTAssertEqual(final["comment_status"]?.text, "resolved")
        XCTAssertEqual(final["row_version"]?.number, 4); XCTAssertEqual(final["status_row_version"]?.number, 1)
    }
    func testStructuredMentionRequiresExactVisibleTokenAndRejectsAuthorityInjection() throws {
        let body = "Hello @[Fixture](mention:person:" + TestKeys.npub + ")"
        let mention: CoreJSON = .object(["type": .string("person"), "npub": .string(TestKeys.npub), "label": .string("Fixture")])
        XCTAssertEqual(try CoreMessageMentions.validate(body: body, encoded: .array([mention])), [mention])
        XCTAssertThrowsError(try CoreMessageMentions.validate(body: "Hello", encoded: .array([mention])))
        XCTAssertThrowsError(try CoreMessageMentions.validate(body: body, encoded: .array([])))
        var injected = mention.fields!; injected["can_instruct"] = .bool(true)
        XCTAssertThrowsError(try CoreMessageMentions.validate(body: body, encoded: .array([.object(injected)])))
    }
    func testIndependentSQLiteControllersCannotOverwriteReviewedIntent() async throws {
        let store = try LocalStore(directory: temporaryDirectory())
        let connection = ConnectionRecord(origin: try TowerOrigin("https://fresh.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let first = SQLiteCoreInstallationStore(store: store), second = SQLiteCoreInstallationStore(store: store)
        let created = try await first.compareAndSet(boundary: boundary, expected: nil, replacement: Data("first".utf8))
        let stale = try await second.compareAndSet(boundary: boundary, expected: nil, replacement: Data("second".utf8))
        XCTAssertTrue(created); XCTAssertFalse(stale)
        let saved = try await first.load(boundary: boundary)
        XCTAssertEqual(saved, Data("first".utf8))
    }
    func testPauseThenResumeCannotCommitOldGenerationGenericRows() async throws {
        let store = try LocalStore(directory: temporaryDirectory())
        let activity = WorkspaceActivity()
        await store.writer.bindWorkspaceActivity(activity)
        let lease = try activity.lease()
        let connection = ConnectionRecord(origin: try TowerOrigin("https://fresh.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        try await store.writer.prepareCoreRows()
        let row = CoreApplicationRow(table: "tasks", row: .object(["id": .string(Fixtures.channel1), "workspace_id": .string(workspace.id), "row_version": .string("1")]), operation: "upsert")
        do {
            try await activity.withLease(lease) {
                activity.pause(); activity.resume()
                try await store.writer.retainCorePage(boundary: boundary, rows: [row], snapshot: false)
            }
            XCTFail("stale apply admitted")
        } catch is CancellationError {}
        let rows = try await store.reader.coreRows(boundary: boundary)
        XCTAssertTrue(rows.isEmpty)
    }
}

private actor FreshIdentityGate {
    var active = true
    func isActive() -> Bool { active }
    func invalidate() { active = false }
}
private struct InvalidateAfterSigning: EventSigner {
    let inner: EventSigner
    let gate: FreshIdentityGate
    func publicKeyHex() async throws -> String { try await inner.publicKeyHex() }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        let event = try await inner.sign(template)
        await gate.invalidate()
        return event
    }
}
extension FreshCoreBoundaryTests {
    func testIdentityChangeDuringSigningPreventsNetworkDispatch() async throws {
        let origin = try TowerOrigin("https://fresh.example"), gate = FreshIdentityGate()
        let boundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let transport = StubTransport { _ in throw FreshCoreError("unexpected_network_dispatch") }
        let signer = InvalidateAfterSigning(inner: try await makeIdentity(), gate: gate)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: signer), boundary: boundary) {
            await gate.isActive() ? boundary : nil
        }
        do { _ = try await backend.workspaces(); XCTFail("identity changed while signing") }
        catch let error as FreshCoreError { XCTAssertEqual(error.code, "backend_boundary_changed") }
        XCTAssertTrue(transport.recorded.isEmpty)
    }
    func testGenericRowsAndCursorsDoNotCrossAnotherOriginBoundary() async throws {
        let store = try LocalStore(directory: temporaryDirectory())
        let workspace = WorkspaceRecord(id: Fixtures.workspaceId, appNpub: TestKeys.npub, label: "Test", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data())
        let first = try WorkspaceBoundary(connection: ConnectionRecord(origin: TowerOrigin("https://first.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub), workspace: workspace)
        let second = try WorkspaceBoundary(connection: ConnectionRecord(origin: TowerOrigin("https://second.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub), workspace: workspace)
        try await store.writer.prepareCoreRows()
        let row = CoreApplicationRow(table: "tasks", row: .object(["id": .string(Fixtures.channel1), "workspace_id": .string(workspace.id), "row_version": .string("1")]), operation: "upsert")
        try await store.writer.retainCorePage(boundary: first, rows: [row], snapshot: false)
        try await store.writer.saveCoreCursor(boundary: first, cursor: "cursor-first")
        let foreignRows = try await store.reader.coreRows(boundary: second)
        let foreignCursor = try await store.reader.coreCursor(boundary: second)
        XCTAssertTrue(foreignRows.isEmpty); XCTAssertNil(foreignCursor)
    }
}

extension FreshCoreBoundaryTests {
    func testTypedDiscoveryCannotEraseFreshWorkspaceWhileAppUpdateIsPending() async throws {
        let store = try LocalStore(directory: temporaryDirectory()), identity = try await makeIdentity()
        let origin = try TowerOrigin("https://fresh.example")
        let connection = try await store.writer.saveConnection(ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub))
        let schema = try CoreApplicationSchema.bundled()
        let workspace = try WorkspaceRecord(raw: Fixtures.json(["identity": ["workspace_id": Fixtures.workspaceId, "app_npub": schema.appNpub, "workspace_owner_npub": TestKeys.npub], "label": "Cached fresh workspace"]))
        try await store.writer.replaceWorkspaces(connectionId: connection.id, [workspace])
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: TestKeys.npub)
        let namespaceBytes = try CoreJSON.array(["nstack-workspace-v1", TestKeys.npub, TestKeys.npub, workspace.id].map(CoreJSON.string)).canonicalData()
        let namespace = try XCTUnwrap(NostrKeys.npub(publicKeyHex: SHA256Hex.of(namespaceBytes)))
        let transport = StubTransport { request in
            guard request.url!.path == "/api/v5/workspaces/\(workspace.id)" else { throw FreshCoreError("unexpected_schema_probe") }
            return (200, ["workspace": ["workspace_id": workspace.id, "service_npub": TestKeys.npub, "workspace_owner_npub": TestKeys.npub,
                "workspace_service_npub": namespace, "name": "Fresh workspace", "description": ""]])
        }
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: transport, signer: identity), boundary: backendBoundary) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        try await store.writer.setState(CoreWorkspaceMode.key(boundary), String(decoding: JSONEncoder().encode(CoreWorkspaceMode(app: app)), as: UTF8.self))
        let merged = try await CoreWorkspaceDiscovery.merge(connection: connection, typed: [], store: store, identity: identity, transport: transport)
        XCTAssertEqual(merged.map(\.id), [workspace.id])
        XCTAssertEqual(merged.first?.label, "Fresh workspace")
        await identity.lock()
        let locked = try await CoreWorkspaceDiscovery.merge(connection: connection, typed: [], store: store, identity: identity, transport: transport)
        XCTAssertEqual(locked.map(\.id), [workspace.id]); XCTAssertEqual(transport.recorded.count, 1)
        try await identity.unlock(pin: TestKeys.pin)
        transport.setHandler { _ in (404, ["code": "unavailable"]) }
        let revoked = try await CoreWorkspaceDiscovery.merge(connection: connection, typed: [], store: store, identity: identity, transport: transport)
        XCTAssertTrue(revoked.isEmpty)
    }
}

extension FreshCoreBoundaryTests {
    func testCanonicalDMMatchesAndroidGoldenNamesAcrossParticipantsAndTransports() throws {
        let workspace = "00000000-0000-4000-8000-000000000001"
        let app = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"
        let fixture1 = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"
        let fixture2 = "npub1ccz8l9zpa47k6vz9gphftsrumpw80rjt3nhnefat4symjhrsnmjs38mnyd"
        XCTAssertEqual(try CoreCanonicalIds.directMessage(workspace: workspace, app: app, participants: [fixture1]), "c805f036-4e7f-32b7-95db-9ced57e98597")
        let fromHTTPS = try CoreCanonicalIds.directMessage(workspace: workspace, app: app, participants: [fixture1, fixture2])
        let fromFIPSOtherSigner = try CoreCanonicalIds.directMessage(workspace: workspace, app: app, participants: [fixture2, fixture1])
        XCTAssertEqual(fromHTTPS, "882355c5-3374-32f2-9764-7ee98f0b1d02")
        XCTAssertEqual(fromFIPSOtherSigner, fromHTTPS)
        XCTAssertThrowsError(try CoreCanonicalIds.directMessage(workspace: workspace, app: app, participants: [fixture1, fixture1]))
    }
}
