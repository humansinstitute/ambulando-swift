import Foundation
import XCTest
@testable import AmbulandoCore

/// The Swift reader of the Chief of Staff topic index tables, against rows written by Android's `scripts/chief-of-staff` (the fixture is
/// produced by that code's own tests and is byte-identical here): keyset reads, the visible not-ready states, correction rows, and that the Files are never read.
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

    /// An in-process Tower: the cohort channel, grants and members, the App Data installation, and the five tables. Any Files request would 404 and is asserted absent.
    final class Tower: @unchecked Sendable {
        let lock = NSLock()
        var phase: String? = "active"
        var installedVersion: Int64
        var installedSha: String
        var capabilitiesStatus = 200
        var evidenceExtra: [[String: Any]] = []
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

    private func makeTower(version: Int64? = nil, sha: String? = nil) -> Tower {
        let tower = Tower(version: version ?? profile.version, sha: sha ?? profile.sha256)
        tower.rows = ["cos_topics": fixtureRows("topics"), "cos_evidence": fixtureRows("evidence"), "cos_corrections": fixtureRows("corrections"), "cos_coverage": fixtureRows("coverage")]
        return tower
    }

    private func service(_ tower: Tower, viewer: String? = nil, tables: TypedChiefOfStaffPackage?? = nil) async throws -> (ChiefOfStaffService, StubTransport) {
        let dir = temporaryDirectory(); let identity = try await makeIdentity(directory: dir)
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
            return (404, [:])
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: identity))
        var service = ChiefOfStaffService(api: api, workspace: ws, ownerNpub: ownerNpub, appNpub: appNpub, viewerNpub: viewer ?? ownerNpub)
        service.tablesPackage = tables ?? package
        return (service, transport)
    }

    private func ready(_ result: CohortLoadResult, file: StaticString = #filePath, line: UInt = #line) throws -> (ChiefOfStaffOntology, ChiefOfStaffCorrections, ChiefOfStaffJobStatus) {
        guard case .ready(_, _, let jobStatus, _, let ontology, _, let corrections, _, _) = result else { XCTFail("not ready: \(result)", file: file, line: line); throw CancellationError() }
        return (ontology, corrections, jobStatus)
    }

    func testAnActiveCohortReadsFromTablesAndAssemblesTheDocumentsTheFilesHold() async throws {
        let tower = makeTower()
        let (service, _) = try await service(tower)
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let (ontology, corrections, jobStatus) = try ready(result)
        if case .ready(_, _, _, _, _, _, _, _, let version) = result { XCTAssertEqual(version, profile.version) }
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
        let (ontology, _, _) = try ready(try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1))
        XCTAssertEqual(ontology.evidence.count, 452)
        XCTAssertEqual(tower.log.filter { $0.contains("tables/cos_evidence/query") }.count, 3)
    }

    func testWhenTablesAreNotReadyAVisibleStateIsReturnedAndTheFilesAreNeverRead() async throws {
        func tower(_ configure: (Tower) -> Void) -> Tower { let t = makeTower(); configure(t); return t }
        let gates: [(String, Tower, CohortLoadResult)] = [
            ("not cut over", tower { $0.phase = "imported" }, .indexUnavailable(.notActive(phase: "imported"))),
            ("never imported", tower { $0.phase = nil }, .pendingSetup(assignmentEpoch: 1)),
            ("manifest is Inbox v3 awaiting approval", makeTower(version: 3, sha: TypedInboxPackage.reviewedVersion3Sha256), .indexUnavailable(.needsApproval)),
            ("wrong digest", makeTower(sha: String(repeating: "b", count: 64)), .indexUnavailable(.unsupported)),
            ("unreviewed v5", makeTower(version: 5, sha: String(repeating: "a", count: 64)), .indexUnavailable(.unsupported)),
            ("server refuses", tower { $0.capabilitiesStatus = 503 }, .indexUnavailable(.unavailable("http_503"))),
        ]
        for (name, tower, expected) in gates {
            let (service, _) = try await service(tower)
            let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
            if case .indexUnavailable(.unavailable) = expected, case .indexUnavailable(.unavailable) = result {} else { XCTAssertEqual(result, expected, name) }
            XCTAssertTrue(tower.log.allSatisfy { !$0.contains("tables/cos_topics/query") && !$0.contains("tables/cos_evidence/query") && !$0.contains("/files") }, name)
        }
        // A caller that does not pass the reviewed package (a generic workspace) is told the tables are not installed and makes no request at all.
        let plain = makeTower()
        let (service, _) = try await service(plain, tables: .some(nil))
        let generic = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(generic, .indexUnavailable(.notInstalled))
        XCTAssertTrue(plain.log.isEmpty)
        XCTAssertEqual(CohortIndexUnavailable.notActive(phase: "imported").reasonCode, "storage_phase_imported")
        XCTAssertFalse(CohortIndexUnavailable.needsApproval.message.isEmpty)
    }

    func testACutoverRolledBackMidReadIsUnavailableNeverAMixOfStorages() async throws {
        let flip = makeTower(); flip.flipAfterStatusReads = 2
        let (service, _) = try await service(flip)
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(result, .indexUnavailable(.unavailable("storage_changed_during_read")))
        XCTAssertTrue(flip.log.allSatisfy { !$0.contains("/files") })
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
