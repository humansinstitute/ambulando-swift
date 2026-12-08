import Foundation
import XCTest
@testable import AmbulandoCore

/// The Swift reader of the Chief of Staff topic index tables, against rows written by Android's `scripts/chief-of-staff` (the fixture is
/// produced by that code's own tests and is byte-identical here): keyset reads, the two cutover gates, correction rows, the frozen-Files guard.
final class ChiefOfStaffTablesTests: XCTestCase, @unchecked Sendable {
    let ws = "11111111-1111-4111-8111-111111111111"
    let scopeId = "33333333-3333-4333-8333-333333333333"
    let channelId = "66666666-6666-4666-8666-666666666661"
    let ownerActor = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1"
    let agentActor = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2"
    let ownerNpub = TestKeys.npub
    let agentNpub = NostrKeys.npub(publicKeyHex: String(repeating: "11", count: 32))!
    let appNpub = NostrKeys.npub(publicKeyHex: String(repeating: "aa", count: 32))!
    let memberNpub = NostrKeys.npub(publicKeyHex: String(repeating: "22", count: 32))!
    var cohortId: String { ChiefOfStaffContract.cohortId(ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: 1) }
    let package = try! TypedChiefOfStaffPackage.bundled()
    var profile: TypedChiefOfStaffPackage.Profile { package.profiles[0] }

    lazy var fixture: [String: Any] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/chief-of-staff-table-rows.v1.json")
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }()

    private func swap(_ text: String) -> String {
        text.replacingOccurrences(of: "COHORT", with: cohortId).replacingOccurrences(of: "OWNER", with: ownerNpub)
            .replacingOccurrences(of: "AGENT", with: agentNpub).replacingOccurrences(of: "CHANNEL", with: channelId)
    }

    /// One stored row: the writer's data plus the system fields the server adds.
    private func stored(_ logical: String, _ data: [String: Any], version: Int = 1) -> [String: Any] {
        var row = try! JSONSerialization.jsonObject(with: Data(swap(String(decoding: try! JSONSerialization.data(withJSONObject: data), as: UTF8.self)).utf8)) as! [String: Any]
        row["id"] = ChiefOfStaffTables.rowId(cohortId: cohortId, logicalId: swap(logical))
        row["row_version"] = String(version)
        row["container_id"] = channelId
        row["deleted_at"] = NSNull()
        row["changed_at"] = String(format: "2026-12-04T00:00:%02d+00:00", version)
        return row
    }

    private func fixtureRows(_ key: String) -> [[String: Any]] {
        (fixture[key] as! [[String: Any]]).map { stored($0["logical"] as! String, $0["data"] as! [String: Any]) }
    }

    private func statusRow(_ phase: String) -> [String: Any] {
        var row = stored("current", fixture["status"] as! [String: Any])
        row["id"] = ChiefOfStaffTables.rowId(cohortId: cohortId, logicalId: "current")
        row["storage_phase"] = phase
        row["bound_agent_npub"] = agentNpub
        row["epoch"] = 1
        return row
    }

    private func body(_ request: URLRequest) -> [String: Any] {
        (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    /// An in-process Tower: the cohort channel, grants and members, the App Data installation, the five tables and the frozen Files.
    final class Tower: @unchecked Sendable {
        let lock = NSLock()
        var phase: String? = "active"
        var installedVersion: Int64
        var installedSha: String
        var capabilitiesStatus = 200
        var evidenceExtra: [[String: Any]] = []
        var filesMarkerTables = false
        var rows: [String: [[String: Any]]] = [:]
        var inserts: [[String: Any]] = []
        var requests: [String] = []
        var evidenceRequestHeaders: [String] = []
        var statusReads = 0
        /// The status row answers `imported` from this read on (a rollback mid-read).
        var flipAfterStatusReads: Int?
        init(version: Int64, sha: String) { installedVersion = version; installedSha = sha }
        func log(_ line: String) { lock.withLock { requests.append(line) } }
        var log: [String] { lock.withLock { requests } }
    }

    private func fileObject(_ id: String, kind: String, mime: String, bytes: Data) -> [String: Any] {
        ["id": id, "workspace_id": ws, "channel_id": channelId, "display_name": "x", "content_type": mime,
         "current_version_id": "88888888-8888-4888-8888-888888888881", "created_by_actor_id": ownerActor, "created_by_actor_npub": ownerNpub,
         "current_version": ["id": "88888888-8888-4888-8888-888888888881", "created_by_actor_id": ownerActor, "created_by_actor_npub": ownerNpub],
         "metadata": ChiefOfStaffContract.cohortFileMetadata(kind: kind, workspaceId: ws, appNpub: appNpub, ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: 1),
         "object": ["storage_object": ["sha256_hex": SHA256Hex.of(bytes), "size_bytes": bytes.count, "is_public": false]]]
    }

    private func fileBytes(_ kind: String, tables: Bool) throws -> Data {
        let doc: [String: Any]
        switch kind {
        case "job_status":
            var d: [String: Any] = ["schema": ChiefOfStaffContract.schemaJobStatus, "schema_version": 1, "workspace_id": ws, "workspace_owner_npub": ownerNpub, "app_npub": appNpub,
                                    "cohort_id": cohortId, "assignment_epoch": 1, "bound_agent_npub": agentNpub, "assignment_revision_seen": 1, "schedule_state": "healthy",
                                    "updated_at": "2026-12-04T00:00:00Z", "topic_count": 0, "evidence_count": 0, "coverage": [String: Any]()]
            if tables { d["storage"] = ["mode": "tables"] }
            doc = d
        case "ontology":
            doc = ["schema": ChiefOfStaffContract.schemaOntology, "schema_version": 1, "workspace_id": ws, "workspace_owner_npub": ownerNpub, "app_npub": appNpub,
                   "cohort_id": cohortId, "agent_npub": agentNpub, "snapshot_revision": 1, "assignment_revision_seen": 1, "generated_at": "2026-12-04T00:00:00Z",
                   "coverage": [String: Any](), "topics": [Any](), "evidence": [Any]()]
        default:
            doc = ["schema": ChiefOfStaffContract.schemaCorrections, "schema_version": 1, "workspace_id": ws, "workspace_owner_npub": ownerNpub, "app_npub": appNpub,
                   "cohort_id": cohortId, "assignment_epoch": 1, "corrections": [Any](), "updated_at": "2026-12-04T00:00:00Z"]
        }
        return try ChiefOfStaffEnvelope.encode(doc)
    }

    private func makeTower(version: Int64? = nil, sha: String? = nil) -> Tower {
        let tower = Tower(version: version ?? profile.version, sha: sha ?? profile.sha256)
        tower.rows = ["cos_topics": fixtureRows("topics"), "cos_evidence": fixtureRows("evidence"), "cos_corrections": fixtureRows("corrections"), "cos_coverage": fixtureRows("coverage")]
        return tower
    }

    private func service(_ tower: Tower, viewer: String? = nil, tables: TypedChiefOfStaffPackage?? = nil) async throws -> (ChiefOfStaffService, StubTransport) {
        let dir = temporaryDirectory(); let identity = try await makeIdentity(directory: dir)
        let fileIds = ["job_status": "77777777-7777-4777-8777-777777777770", "ontology": "77777777-7777-4777-8777-777777777771", "corrections": "77777777-7777-4777-8777-777777777772"]
        let mimes = ["job_status": ChiefOfStaffContract.mimeJobStatus, "ontology": ChiefOfStaffContract.mimeOntology, "corrections": ChiefOfStaffContract.mimeCorrections]
        let package = self.package, profile = self.profile
        let transport = StubTransport { [self] request in
            let path = request.url!.path
            tower.log("\(request.httpMethod ?? "GET") \(path.components(separatedBy: "/workspaces/").last ?? path)")
            let sub = path.components(separatedBy: "/apps/\(appNpub)/").dropFirst().first ?? ""
            func grant(_ id: String, _ permissions: [String]) -> [String: Any] { ["principal_type": "actor", "principal_id": id, "permissions": permissions] }
            if path.hasSuffix("/scopes") { return (200, ["scopes": [["id": scopeId, "workspace_id": ws, "name": "Home", "kind": "scope"]]]) }
            if path.hasSuffix("/scopes/\(scopeId)/channels") {
                return (200, ["channels": [["id": channelId, "scope_id": scopeId, "workspace_id": ws, "name": "Chief of Staff Index", "kind": "channel",
                                            "metadata": ChiefOfStaffContract.cohortChannelMetadata(workspaceId: ws, appNpub: appNpub, ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: 1)]]])
            }
            if path.hasSuffix("/channels/\(channelId)/grants") {
                return (200, ["complete": true, "grants": [grant(ownerActor, ["channel.read", "file.read", "file.write", "channel.manage", "channel.grants.manage"]),
                                                          grant(agentActor, ["channel.read", "file.read", "file.write"])]])
            }
            if path.hasSuffix("/members") {
                return (200, ["members": [["actor": ["actor_id": ownerActor, "npub": ownerNpub, "kind": "human", "display_name": "Pete"]],
                                          ["actor": ["actor_id": agentActor, "npub": agentNpub, "kind": "agent", "display_name": "Rick"]]]])
            }
            if sub == "capabilities" {
                if tower.capabilitiesStatus != 200 { return (tower.capabilitiesStatus, ["code": "app_data_unavailable"]) }
                return (200, ["contract": "app-data-v5", "storage_manifest_version": String(tower.installedVersion), "storage_manifest_sha256": tower.installedSha, "ready": true,
                              "tables": package.tables.map { ["name": $0, "binding": ["state": "active", "verified": true]] }])
            }
            if sub.hasPrefix("tables/cos_job_status/rows/") {
                tower.lock.lock(); defer { tower.lock.unlock() }
                tower.statusReads += 1
                guard var phase = tower.phase else { return (404, ["code": "unavailable"]) }
                if let flip = tower.flipAfterStatusReads, tower.statusReads >= flip { phase = "imported" }
                return (200, ["row": statusRow(phase)])
            }
            if sub.hasPrefix("tables/cos_"), sub.hasSuffix("/query") {
                let table = String(sub.dropFirst("tables/".count).dropLast("/query".count))
                let b = body(request)
                XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), String(profile.version))
                let clause = (b["where"] as? [[String: Any]])?.first
                XCTAssertEqual(clause?["column"] as? String, "container_id"); XCTAssertEqual(clause?["value"] as? String, channelId)
                XCTAssertEqual(b["limit"] as? Int, 200)
                let all = (tower.rows[table] ?? []) + (table == "cos_evidence" ? tower.evidenceExtra : [])
                let start = (b["after"] as? String).flatMap(Int.init) ?? 0
                let page = Array(all.dropFirst(start).prefix(200)), more = start + 200 < all.count
                var out: [String: Any] = ["rows": page, "has_more": more]
                if more { out["after"] = String(start + 200) }
                return (200, out)
            }
            if request.httpMethod == "POST", sub.hasPrefix("tables/cos_corrections/rows/") {
                let key = String(sub.split(separator: "/").last!)
                if (tower.rows["cos_corrections"] ?? []).contains(where: { $0["id"] as? String == key }) { return (409, ["code": "conflict"]) }
                let b = body(request)
                tower.inserts.append(b)
                var row = b["data"] as! [String: Any]; row["id"] = key; row["row_version"] = "1"; row["container_id"] = channelId
                tower.rows["cos_corrections", default: []].append(row)
                return (201, ["row": ["id": key]])
            }
            if request.httpMethod == "GET", sub.hasPrefix("tables/cos_corrections/rows/") {
                let key = String(sub.split(separator: "/").last!)
                if let row = (tower.rows["cos_corrections"] ?? []).first(where: { $0["id"] as? String == key }) { return (200, ["row": row]) }
                return (404, ["code": "unavailable"])
            }
            if path.hasSuffix("/channels/\(channelId)/files") {
                return (200, ["files": try ["job_status", "ontology", "corrections"].map { kind in
                    var f = fileObject(fileIds[kind]!, kind: kind, mime: mimes[kind]!, bytes: try fileBytes(kind, tables: tower.filesMarkerTables))
                    f.removeValue(forKey: "object"); return f
                }])
            }
            for (kind, id) in fileIds {
                if path.hasSuffix("/files/\(id)") { return (200, ["file": fileObject(id, kind: kind, mime: mimes[kind]!, bytes: try fileBytes(kind, tables: tower.filesMarkerTables))]) }
                if path.hasSuffix("/files/\(id)/versions/88888888-8888-4888-8888-888888888881/object") { return (200, try fileBytes(kind, tables: tower.filesMarkerTables)) }
            }
            return (404, [:])
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: identity))
        var service = ChiefOfStaffService(api: api, workspace: ws, ownerNpub: ownerNpub, appNpub: appNpub, viewerNpub: viewer ?? ownerNpub)
        service.tablesPackage = tables ?? package
        return (service, transport)
    }

    private func ready(_ result: CohortLoadResult, file: StaticString = #filePath, line: UInt = #line) throws -> (ChiefOfStaffOntology, ChiefOfStaffCorrections, ChiefOfStaffJobStatus, CohortStorage) {
        guard case .ready(_, _, let jobStatus, _, let ontology, _, let corrections, _, _, let storage, _) = result else { XCTFail("not ready: \(result)", file: file, line: line); throw CancellationError() }
        return (ontology, corrections, jobStatus, storage)
    }

    func testAnActiveCohortReadsFromTablesAndAssemblesTheDocumentsTheFilesHold() async throws {
        let tower = makeTower()
        let (service, _) = try await service(tower)
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let (ontology, corrections, jobStatus, storage) = try ready(result)
        XCTAssertEqual(storage, .tables)
        if case .ready(_, _, _, _, _, _, _, _, _, _, let version) = result { XCTAssertEqual(version, profile.version) }
        let expected = fixture["expected"] as! [String: Any]
        XCTAssertEqual(Set(ontology.topics.map(\.name)), ["Chief of Staff", "Platform Suite Architecture"])
        // The cross-language contract: every field of every record survives, including the unknown ones and the exact timestamps.
        let cos = try XCTUnwrap(ontology.topics.first { $0.name == "Chief of Staff" })
        let expectedCos = (expected["topics"] as! [[String: Any]]).first { $0["name"] as? String == "Chief of Staff" }!
        XCTAssertEqual(cos.updatedAt, "2026-12-01T01:02:03.000Z")
        XCTAssertEqual(cos.organisation.object["purpose"] as? String, "Keep a living index")
        XCTAssertTrue(NSDictionary(dictionary: ChiefOfStaffTables.topic(from: fixtureRows("topics")[0])).isEqual(to: expectedCos), "topic fields differ from the cross-language fixture")
        for (i, e) in (expected["evidence"] as! [[String: Any]]).enumerated() {
            let built = ChiefOfStaffTables.evidence(from: fixtureRows("evidence")[i])
            XCTAssertTrue(NSDictionary(dictionary: built).isEqual(to: e), "evidence \(i) differs from the cross-language fixture: \(built) vs \(e)")
        }
        XCTAssertEqual(ontology.evidence.count, 2)
        XCTAssertEqual(try XCTUnwrap(ontology.evidence.first { $0.id == "ev_aaaaaaaaaaaaaaaa" }).score, 0.9399, accuracy: 1e-9)
        XCTAssertEqual(corrections.corrections.count, 2)
        // The merge correction is replayed over the preserved raw topic exactly as for the Files.
        let applied = result.applied
        XCTAssertEqual(Set(applied?.topics.map(\.name) ?? []), ["Platform Suite Architecture", "Chief of Staff"])
        XCTAssertEqual(jobStatus.scheduleState, "healthy")
        XCTAssertEqual(jobStatus.coverage.unsupportedInputs.count, 3)
        // Keyset pages only: never the snapshot sync (10,000-row cap) and never a Files read.
        XCTAssertTrue(tower.log.allSatisfy { !$0.contains("/sync") && !$0.contains("/files") })
        XCTAssertTrue(tower.log.contains { $0.contains("tables/cos_evidence/query") })
    }

    func testKeysetPagingReadsEveryRowBeyondOnePage() async throws {
        let tower = makeTower()
        let template = fixtureRows("evidence")[0]
        tower.evidenceExtra = (0..<450).map { i in
            var row = template
            row["id"] = String(format: "page.ev_%016d", i); row["evidence_key"] = String(format: "ev_%016d", i)
            row["record_id"] = String(format: "aaaaaaaa-0000-4000-8000-%012d", i)
            return row
        }
        let (service, _) = try await service(tower)
        let (ontology, _, _, storage) = try ready(try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1))
        XCTAssertEqual(storage, .tables)
        XCTAssertEqual(ontology.evidence.count, 452)
        XCTAssertEqual(tower.log.filter { $0.contains("tables/cos_evidence/query") }.count, 3)
    }

    func testTablesAreNotUsedUntilTheOwnerApprovedAndTheCohortWasSwitched() async throws {
        func tower(_ configure: (Tower) -> Void) -> Tower { let t = makeTower(); configure(t); return t }
        let notV4Sha = String(repeating: "a", count: 64)
        let gates: [(String, Tower)] = [
            ("not cut over", tower { $0.phase = "imported" }), ("never imported", tower { $0.phase = nil }),
            ("manifest is Inbox v3", { let t = makeTower(version: 3, sha: TypedInboxPackage.reviewedVersion3Sha256); return t }()),
            ("wrong digest", makeTower(sha: String(repeating: "b", count: 64))), ("unknown v4 digest", makeTower(version: 4, sha: notV4Sha)),
        ]
        for (name, tower) in gates {
            let (service, _) = try await service(tower)
            let (_, _, _, storage) = try ready(try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1))
            XCTAssertEqual(storage, .files, name)
            XCTAssertTrue(tower.log.allSatisfy { !$0.contains("tables/cos_topics/query") && !$0.contains("tables/cos_evidence/query") }, name)
        }
        // A caller that does not pass the reviewed package (a generic workspace) makes no App Data request at all.
        let plain = makeTower()
        let (service, _) = try await service(plain, tables: .some(nil))
        let (_, _, _, storage) = try ready(try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1))
        XCTAssertEqual(storage, .files)
        XCTAssertTrue(plain.log.allSatisfy { !$0.contains("/api/v5/") })
    }

    func testAfterCutoverAFilesFallbackNeverPassesAsCurrent() async throws {
        // The marker in the last job-status File says the index moved; unconfirmable tables must not show the frozen snapshot.
        for tower in [makeTower(), makeTower(version: 3, sha: TypedInboxPackage.reviewedVersion3Sha256)] {
            tower.filesMarkerTables = true
            if tower.installedVersion == 4 { tower.capabilitiesStatus = 503 }
            let (service, _) = try await service(tower)
            do { _ = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1); XCTFail("read the frozen Files") }
            catch ChiefOfStaffError.offline { /* retryable */ }
        }
        // A cutover rolled back between the two status reads fails retryably too (never a mix of storages) once the Files carry the marker.
        let flip = makeTower(); flip.flipAfterStatusReads = 2; flip.filesMarkerTables = true
        let (flipService, _) = try await service(flip)
        do { _ = try await flipService.readCohort(agentNpub: agentNpub, assignmentEpoch: 1); XCTFail("mixed storages") }
        catch ChiefOfStaffError.offline { }
        // Before cutover the same transient failure simply reads the Files.
        let before = makeTower(); before.capabilitiesStatus = 503
        let (beforeService, _) = try await service(before)
        let beforeRead = try await beforeService.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(try ready(beforeRead).3, .files)
    }

    func testAnOutsiderIsRestrictedBeforeAnyTableIsRequested() async throws {
        let tower = makeTower()
        let (service, _) = try await service(tower, viewer: memberNpub)
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(result, .restricted)
        XCTAssertTrue(tower.log.isEmpty)
    }

    func testACorrectionIsAnAppendOnlyRowInTheCohortChannelAndReplayingItIsIdempotent() async throws {
        let tower = makeTower()
        let (service, _) = try await service(tower)
        let correction = ChiefOfStaffCorrection(id: "10000000-0000-4000-8000-0000000000b1", kind: "archive_topic", createdByNpub: ownerNpub, createdAt: "2026-12-07T00:00:00Z", topicId: "topic_x", archived: true)
        let saved = try await service.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
        XCTAssertEqual(saved.corrections.count, 3)
        let insert = try XCTUnwrap(tower.inserts.first)
        XCTAssertEqual(tower.inserts.count, 1)
        XCTAssertEqual(insert["container_id"] as? String, channelId)
        XCTAssertEqual(insert["expected_row_version"] as? String, "0")
        XCTAssertEqual(insert["client_mutation_id"] as? String, "cos-correction-\(correction.id)")
        let data = insert["data"] as! [String: Any]
        XCTAssertEqual(Set(data.keys), ["cohort_id", "epoch", "correction_key", "kind", "topic_key", "payload_json", "author_npub", "authored_at"])
        XCTAssertEqual(data["cohort_id"] as? String, cohortId)
        let payload = try JSONSerialization.jsonObject(with: Data((data["payload_json"] as! String).utf8)) as! [String: Any]
        XCTAssertEqual((payload["_orig"] as? [String: Any])?["created_at"] as? String, "2026-12-07T00:00:00Z")
        // The same id again (a retry after a lost answer) is already stored: no second insert, still a success.
        let again = try await service.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
        XCTAssertEqual(again.corrections.count, 3)
        XCTAssertEqual(tower.inserts.count, 1)
        // And nothing touched the frozen Files.
        XCTAssertTrue(tower.log.allSatisfy { !($0.hasPrefix("POST") && $0.contains("/files")) })
    }

    func testRowIdsCarryTheCohortLikeAndroid() {
        XCTAssertEqual(ChiefOfStaffTables.rowId(cohortId: "c", logicalId: "x"), String(SHA256Hex.of("c").prefix(10)) + ".x")
    }
}
