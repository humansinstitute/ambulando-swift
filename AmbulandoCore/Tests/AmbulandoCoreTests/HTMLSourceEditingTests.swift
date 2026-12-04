import Foundation
import XCTest
@testable import AmbulandoCore

/// Remote history and source reads that the test releases (or fails) explicitly.
private actor HeldHTMLRemote {
    private var historyWaiters: [CheckedContinuation<Result<(currentVersionId: String?, versions: [BoardVersion]), Error>, Never>] = []
    private var sourceWaiters: [CheckedContinuation<Result<String, Error>, Never>] = []
    private(set) var historyCalls = 0
    private(set) var sourceCalls = 0
    private(set) var saves: [(base: String, source: String)] = []

    func history() async throws -> (currentVersionId: String?, versions: [BoardVersion]) {
        historyCalls += 1
        return try await withCheckedContinuation { historyWaiters.append($0) }.get()
    }
    func source() async throws -> String {
        sourceCalls += 1
        return try await withCheckedContinuation { sourceWaiters.append($0) }.get()
    }
    func save(base: String, source: String) { saves.append((base, source)) }
    func releaseHistory(_ result: Result<(currentVersionId: String?, versions: [BoardVersion]), Error>) {
        historyWaiters.removeFirst().resume(returning: result)
    }
    func releaseSource(_ result: Result<String, Error>) { sourceWaiters.removeFirst().resume(returning: result) }
    var waitingHistory: Bool { !historyWaiters.isEmpty }
    var waitingSource: Bool { !sourceWaiters.isEmpty }
}

@MainActor
final class HTMLSourceEditingTests: XCTestCase {
    private let original = "11111111-1111-4111-8111-111111111111", head = "22222222-2222-4222-8222-222222222222"
    private var versions: [BoardVersion] {
        [BoardVersion(["id": original, "version_number": 1, "sha256": "a"])!, BoardVersion(["id": head, "version_number": 2, "sha256": "b"])!]
    }

    private func makeStore() throws -> (HTMLSourceDraftStore, URL) {
        let directory = temporaryDirectory()
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: nil)
        let workspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId, label: "Workspace")))
        let store = HTMLSourceDraftStore(directory: directory, boundary: try WorkspaceBoundary(connection: connection, workspace: workspace),
                                         fileId: UUID().uuidString.lowercased(), allowLegacy: false)
        return (store, directory)
    }

    private func editing(_ store: HTMLSourceDraftStore, _ remote: HeldHTMLRemote, current: @escaping @MainActor () -> Bool = { true }) -> HTMLSourceEditing {
        HTMLSourceEditing(store: store, loader: .init(history: { try await remote.history() }, source: { _ in try await remote.source() },
                                                      save: { base, source in await remote.save(base: base, source: source) }),
                          current: current, canPersist: current)
    }

    private func until(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<500 { if await condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("condition not reached")
    }

    func testRecoveryIsVisibleWhileHistoryIsHeldAndHeadSourceNeverReplacesIt() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>unsaved local</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        // History is still held: the recovery is already readable and editable, but not publishable.
        XCTAssertEqual(model.source, recovery.source)
        XCTAssertTrue(model.ready)
        XCTAssertTrue(model.recoveredLocal)
        XCTAssertFalse(model.canSave, "Save waits for versions")
        await remote.releaseHistory(.success((head, versions)))
        await opening.value
        let sourceCalls = await remote.sourceCalls
        XCTAssertEqual(sourceCalls, 0, "head source is not read into a recovered editor")
        XCTAssertEqual(model.source, recovery.source)
        XCTAssertEqual(model.base, original, "the recovery keeps its original base revision")
        XCTAssertEqual(store.load(), recovery, "the recovery file is untouched")
        XCTAssertTrue(model.canSave)
        model.select(head)
        XCTAssertEqual(model.selected, original, "browsing is refused while unsaved text is held")
        let accepted = await model.save()
        XCTAssertTrue(accepted)
        let saves = await remote.saves
        XCTAssertEqual(saves.map(\.base), [original], "Save checks the original revision")
        XCTAssertNil(store.load(), "an accepted save retires the recovery")
    }

    func testHistoryFailureKeepsRecoveryAndRetryLoadsVersions() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>offline edit</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        await remote.releaseHistory(.failure(URLError(.notConnectedToInternet)))
        await opening.value
        XCTAssertEqual(model.source, recovery.source)
        XCTAssertTrue(model.ready)
        XCTAssertTrue(model.historyFailed)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(store.load(), recovery)
        model.source += "<p>more</p>"
        XCTAssertEqual(store.load()?.source, "<p>offline edit</p><p>more</p>", "local edits stay durable offline")
        XCTAssertEqual(store.load()?.base, original)
        let retry = Task { await model.loadHistory() }
        try await until { await remote.waitingHistory }
        await remote.releaseHistory(.success((head, versions)))
        await retry.value
        XCTAssertTrue(model.canSave)
        XCTAssertEqual(model.base, original)
    }

    /// Held recovery, then a definitive 403 reading history: the recovery is withdrawn from the editor and cannot be
    /// saved or retried, and its file is kept on the device (the client before early recovery never purged it).
    func testDefinitiveDenialWithdrawsHeldRecoveryWithoutDeletingIt() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>written before access ended</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        XCTAssertEqual(model.source, recovery.source, "shown while history is held")
        await remote.releaseHistory(.failure(TowerError.http(status: 403, code: "forbidden", stage: nil)))
        await opening.value
        XCTAssertTrue(model.denied)
        XCTAssertFalse(model.ready, "the editor is read-only")
        XCTAssertEqual(model.source, "", "the recovered source is no longer shown")
        XCTAssertFalse(model.canSave)
        XCTAssertFalse(model.historyFailed, "no Retry is offered for a refusal")
        XCTAssertFalse(model.historyLoaded)
        XCTAssertEqual(store.load(), recovery, "the durable recovery is neither rewritten nor removed")
        await model.loadHistory()
        await model.rebase()
        let calls = await remote.historyCalls
        XCTAssertEqual(calls, 1, "a refused File is not read again from this editor")
        let saved = await model.save()
        XCTAssertFalse(saved)
        let saves = await remote.saves
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(store.load(), recovery)
    }

    /// The same held recovery with a transient 503 keeps the source editable and durable, with Retry and no Save.
    func testTransientFailureKeepsHeldRecoveryWithRetry() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>kept through an outage</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        await remote.releaseHistory(.failure(TowerError.http(status: 503, code: nil, stage: nil)))
        await opening.value
        XCTAssertFalse(model.denied)
        XCTAssertTrue(model.ready)
        XCTAssertEqual(model.source, recovery.source)
        XCTAssertTrue(model.historyFailed)
        XCTAssertFalse(model.historyLoaded)
        XCTAssertFalse(model.canSave)
        // A retry that fails again leaves Save unavailable.
        let retry = Task { await model.loadHistory() }
        try await until { await remote.waitingHistory }
        await remote.releaseHistory(.failure(TowerError.http(status: 503, code: nil, stage: nil)))
        await retry.value
        XCTAssertFalse(model.historyLoaded)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(store.load(), recovery)
    }

    func testRecoveryEqualToHeadIsNotDeletedOnOpen() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>same as head</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        await remote.releaseHistory(.success((head, versions)))
        await opening.value
        XCTAssertEqual(store.load(), recovery, "a recovery that happens to match the head is still the user's unsaved base-original copy")
    }

    func testNoRecoveryLoadsHeadAsBefore() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = HeldHTMLRemote()
        let model = editing(store, remote)
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        XCTAssertFalse(model.ready, "nothing local to show: loading is legitimate")
        await remote.releaseHistory(.success((head, versions)))
        try await until { await remote.waitingSource }
        await remote.releaseSource(.success("<p>head</p>"))
        await opening.value
        XCTAssertEqual(model.source, "<p>head</p>")
        XCTAssertEqual(model.base, head)
        XCTAssertFalse(model.dirty)
        XCTAssertNil(store.load(), "an unchanged revision writes no recovery")
        model.source = "<p>head edited</p>"
        XCTAssertEqual(store.load(), .init(base: head, source: "<p>head edited</p>"))
        model.source = "<p>head</p>"
        XCTAssertNil(store.load(), "editing back to the loaded revision removes the draft as before")
    }

    func testBoundaryChangeDuringHeldHistoryLeavesRecoveryUntouched() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = HTMLSourceDraftStore.Draft(base: original, source: "<p>keep</p>")
        try store.save(recovery)
        let remote = HeldHTMLRemote()
        var selected = true
        let model = editing(store, remote, current: { selected })
        let opening = Task { await model.open() }
        try await until { await remote.waitingHistory }
        selected = false   // workspace switched or locked
        await remote.releaseHistory(.success((head, versions)))
        await opening.value
        XCTAssertFalse(model.historyLoaded, "a late response is not applied to another boundary")
        XCTAssertEqual(store.load(), recovery)
    }
}
