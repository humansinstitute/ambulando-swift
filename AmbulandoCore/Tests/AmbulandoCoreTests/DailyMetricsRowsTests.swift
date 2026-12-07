import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct DailyMetricsRowsTests {
    let metric = "00000000-0000-4000-8000-000000000001"
    let file = "00000000-0000-4000-8000-000000000002"
    func document(_ values: [String: Any] = [:], label: String = "Count", archived: Bool = false) throws -> Data {
        try rawJSON(["format": "daily-tracker-v1", "metrics": [["id": metric, "label": label, "type": "number", "unit": "", "archived": archived]], "days": values.mapValues { [metric: $0] }])
    }
    @Test func mergesDisjointDaysAndDefinitionsPreservingZeroAndHistory() throws {
        let result = try DailyMetricsRows.merge(base: document(["2024-02-29": 4]), draft: document(["2024-02-29": 0]), remote: document(["2024-02-29": 4, "2026-12-07": 5], label: "Updated", archived: true))
        let root = try JSONSerialization.jsonObject(with: result) as! [String: Any]
        let days = root["days"] as! [String: [String: Int]]
        #expect(days["2024-02-29"]?[metric] == 0)
        #expect(days["2026-12-07"]?[metric] == 5)
        #expect((root["metrics"] as! [[String: Any]])[0]["archived"] as? Bool == true)
    }
    @Test func sameAnswerConflictDoesNotOverwrite() throws {
        #expect(throws: FileNappletError.conflict) {
            try DailyMetricsRows.merge(base: document(["2026-12-07": 1]), draft: document(["2026-12-07": 0]), remote: document(["2026-12-07": 2]))
        }
        let removed = try DailyMetricsRows.merge(base: document(["2026-12-07": 1]), draft: document(), remote: document(["2026-12-07": 1, "2024-02-29": 0]))
        #expect(removed == (try document(["2024-02-29": 0])))
    }
    @Test func actorPrefixAndStrictOwnerRevisionValidation() throws {
        let id = try DailyMetricsRows.rowID(viewer: TestKeys.npub, dataFile: file)
        #expect(id.hasPrefix(NostrKeys.publicKeyHex(npub: TestKeys.npub)! + "."))
        var row: [String: Any] = ["row_id": id, "owner_npub": TestKeys.npub, "revision": "12", "deleted": false,
            "data": try JSONSerialization.jsonObject(with: document()), "metadata": ["format": "daily-tracker-v1", "content_version": file, "source_file_id": file, "source_code_file_id": metric, "source_version_id": file, "source_sha256": String(repeating: "a", count: 64)]]
        #expect(try DailyMetricsRows.decode(row, id: id, owner: TestKeys.npub).revision == "12")
        for (field, value): (String, Any) in [("revision", 12), ("revision", "0"), ("owner_npub", NostrKeys.npub(publicKeyHex: String(repeating: "1", count: 64))!), ("deleted", true), ("row_id", "other")] {
            let original = row[field]; row[field] = value
            #expect(throws: (any Error).self) { try DailyMetricsRows.decode(row, id: id, owner: TestKeys.npub) }
            row[field] = original
        }
    }
}

private actor RowsFixture: HTTPTransport {
    var rows: [String: [String: Any]] = [:]
    var receipts: [String: (Data, Data)] = [:]
    var pendingBytes: Data?
    var confirmedBytes: Data?
    var offline = false
    var legacyBytes: Data?
    var loseNext = false
    var forbidden = false
    var mutations = 0
    func setOffline(_ value: Bool) { offline = value }
    func setLegacy(_ value: Data) { legacyBytes = value }
    func loadConfirmed() -> Data? { confirmedBytes }
    func saveConfirmed(_ bytes: Data) { confirmedBytes = bytes }
    func source(_ original: Data) throws -> FileNappletData {
        if offline { throw URLError(.notConnectedToInternet) }
        return FileNappletData(bytes: legacyBytes ?? original, versionId: "00000000-0000-4000-8000-000000000099", canWrite: true)
    }
    func setLoss() { loseNext = true }
    func setForbidden() { forbidden = true }
    func loadPending() -> Data? { pendingBytes }
    func savePending(_ bytes: Data) { pendingBytes = bytes }
    func clearPending() { pendingBytes = nil }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if offline { throw URLError(.notConnectedToInternet) }
        _ = try decodeAuthorization(request)
        let path = request.url!.path
        #expect(path.contains("/apps/" + Fixtures.appNpub + "/rows-v1/daily-metrics/"))
        #expect(request.httpMethod == "POST")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        func response(_ status: Int, _ value: [String: Any]) throws -> (Data, HTTPURLResponse) {
            (try rawJSON(value), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }
        if forbidden { return try response(403, ["code": "denied"]) }
        if path.hasSuffix("/read") {
            guard let row = rows[body["row_id"] as! String] else { return try response(404, ["code": "row_not_found"]) }
            return try response(200, ["version": 1, "row": row])
        }
        guard path.hasSuffix("/mutate") else { throw FileNappletError.invalid }
        let op = body["operation_id"] as! String
        if let receipt = receipts[op] {
            #expect(receipt.0 == request.httpBody!)
            return (receipt.1, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
        }
        let ops = body["operations"] as! [[String: Any]]
        for item in ops {
            let id = item["row_id"] as! String
            if (rows[id]?["revision"] as? String ?? "0") != item["expected_revision"] as? String { return try response(409, ["code": "revision_conflict"]) }
            #expect(id.hasPrefix(NostrKeys.publicKeyHex(npub: TestKeys.npub)! + "."))
        }
        var result: [[String: Any]] = []
        for item in ops {
            let id = item["row_id"] as! String
            let revision = String((Int(rows[id]?["revision"] as? String ?? "0") ?? 0) + 1)
            let row: [String: Any] = ["row_id": id, "owner_npub": TestKeys.npub, "revision": revision, "deleted": false, "data": item["data"]!, "metadata": item["metadata"]!]
            rows[id] = row; result.append(row)
        }
        mutations += 1
        let data = try rawJSON(["version": 1, "operation_id": op, "results": result])
        receipts[op] = (request.httpBody!, data)
        if loseNext { loseNext = false; throw URLError(.networkConnectionLost) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!)
    }
    func rowCount() -> Int { rows.count }
}

extension DailyMetricsRowsTests {
    private func session(_ f: RowsFixture, original: Data, cache: Bool = false) async throws -> DailyMetricsSession {
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: f, signer: try await makeIdentity()))
        return DailyMetricsSession(api: api, workspace: Fixtures.workspaceId, app: Fixtures.appNpub, viewer: TestKeys.npub,
            id: try DailyMetricsRows.rowID(viewer: TestKeys.npub, dataFile: file), codeFile: metric, dataFile: file,
            original: { try await f.source(original) },
            cacheRead: { await f.loadPending() }, cacheSave: { await f.savePending($0) }, cacheRemove: { await f.clearPending() },
            confirmedRead: { cache ? await f.loadConfirmed() : nil }, confirmedSave: { if cache { await f.saveConfirmed($0) } })
    }
    @Test func migrationIsIdempotentAndLostAcknowledgementSurvivesReopen() async throws {
        let f = RowsFixture(), original = try document(["2024-02-29": 0], archived: true)
        let first = try await session(f, original: original)
        let migrated = try await first.read()
        #expect(migrated.bytes == original); #expect(await f.rowCount() == 2)
        let second = try await session(f, original: original)
        #expect(try await second.read().versionId == migrated.versionId)
        let draft = try document(["2024-02-29": 0, "2026-12-07": 7], archived: true)
        await f.setLoss()
        await #expect(throws: (any Error).self) { try await first.save(base: migrated.versionId, bytes: draft) }
        #expect(await f.loadPending() != nil)
        let reopened = try await session(f, original: original)
        let restored = try await reopened.read()
        #expect(restored.bytes == draft); #expect(await f.rowCount() == 3)
        #expect(await f.loadPending() == nil)
        #expect(await f.mutations == 2) // Import + one committed edit, never duplicate retry.
    }
    @Test func disjointCASMergesButSameFieldConflictRetainsDurableDraftUntilExplicitDiscard() async throws {
        let f = RowsFixture(), original = try document(["2024-02-29": 1])
        let a = try await session(f, original: original), b = try await session(f, original: original)
        let av = try await a.read(), bv = try await b.read()
        _ = try await a.save(base: av.versionId, bytes: document(["2024-02-29": 2]))
        let merged = try await b.save(base: bv.versionId, bytes: document(["2024-02-29": 1, "2026-12-07": 0]))
        #expect(merged.bytes == (try document(["2024-02-29": 2, "2026-12-07": 0])))
        let c = try await session(f, original: original), d = try await session(f, original: original)
        let cv = try await c.read(), dv = try await d.read()
        _ = try await c.save(base: cv.versionId, bytes: document(["2024-02-29": 3, "2026-12-07": 0]))
        await #expect(throws: FileNappletError.conflict) { try await d.save(base: dv.versionId, bytes: document(["2024-02-29": 4, "2026-12-07": 0])) }
        #expect(await f.loadPending() != nil)
        let latest = try await d.read(discardDraft: true)
        #expect(latest.bytes == (try document(["2024-02-29": 3, "2026-12-07": 0])))
        #expect(await f.loadPending() == nil)
        await f.setForbidden()
        await #expect(throws: (any Error).self) { try await d.read() }
    }
}

extension DailyMetricsRowsTests {
    @Test func cachedTableReopensOfflineAndPendingDraftSurvivesWithoutFalseSave() async throws {
        let f = RowsFixture(), original = try document(["2024-02-29": 0])
        let first = try await session(f, original: original, cache: true)
        let initial = try await first.read()
        await f.setOffline(true)
        let restored = try await session(f, original: original, cache: true)
        let saved = try await restored.read()
        #expect(saved.restoredLocal && !saved.needsRetry && saved.bytes == original)
        let draft = try document(["2024-02-29": 0, "2026-12-07": 8])
        await #expect(throws: (any Error).self) { try await restored.save(base: initial.versionId, bytes: draft) }
        #expect(await f.loadPending() != nil)
        let reopened = try await session(f, original: original, cache: true)
        let pending = try await reopened.read()
        #expect(pending.restoredLocal && pending.needsRetry && pending.bytes == draft)
        await #expect(throws: (any Error).self) { try await reopened.read(discardDraft: true) }
        #expect(await f.loadPending() != nil) // Failed reload cannot discard a durable draft.
        await f.setOffline(false)
        let confirmed = try await reopened.save(base: pending.versionId, bytes: draft)
        #expect(confirmed.bytes == draft && !confirmed.needsRetry)
    }
    @Test func legacyDriftStopsWritesPreservingOriginalAnchorAndPendingDraft() async throws {
        let f = RowsFixture(), original = try document(["2024-02-29": 0])
        let first = try await session(f, original: original)
        let initial = try await first.read()
        try await f.setLegacy(document(["2024-02-29": 9]))
        await #expect(throws: FileNappletError.conflict) { try await first.save(base: initial.versionId, bytes: document(["2024-02-29": 1])) }
        #expect(await f.mutations == 1)
        #expect(await f.loadPending() != nil)
        await #expect(throws: FileNappletError.conflict) { try await first.read(discardDraft: true) }
        #expect(await f.loadPending() != nil)
    }
}
