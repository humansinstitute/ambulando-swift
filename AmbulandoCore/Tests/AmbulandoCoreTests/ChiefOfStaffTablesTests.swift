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
    /// A local store shared by every service of a test (a "relaunch" is a new service over the same store); nil leaves the service without a copy.
    var localCopy: (store: LocalStore, identity: IdentityService, boundary: WorkspaceBoundary)?

    func enableLocalCopy() async throws {
        let store = try LocalStore(directory: temporaryDirectory())
        let identity = try await makeIdentity()
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        var record = Fixtures.workspace(ws, label: "Cache")
        record["identity"] = ["workspace_id": ws, "app_npub": appNpub, "workspace_owner_npub": ownerNpub]
        let workspace = try WorkspaceRecord(raw: rawJSON(record))
        localCopy = (store, identity, try WorkspaceBoundary(connection: connection, workspace: workspace))
    }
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
        var drift = false
        var dropWrite = false
        var unsafeRead = false
        var replayReceipt = false
        var conflictRow: [String: Any]?
        var evidenceExtra: [[String: Any]] = []
        var rows: [String: [[String: Any]]] = [:]
        var inserts: [[String: Any]] = []
        var requests: [String] = []
        var queries: [(table: String, body: [String: Any])] = []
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

    private func service(_ tower: Tower, origin: String = "https://tower.example", viewer: String? = nil, tables: TypedChiefOfStaffPackage?? = nil) async throws -> (ChiefOfStaffService, StubTransport) {
        let dir = temporaryDirectory(); let identity: IdentityService
        if let shared = localCopy?.identity { identity = shared } else { identity = try await makeIdentity(directory: dir) }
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
                let header = request.value(forHTTPHeaderField: AppDataTransport.profileHeader)
                let drift = tower.drift && header != nil
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando",
                              "manifest_version": header ?? "2", "manifest_sha256": tower.installedSha,
                              "read_profile": ["version": header ?? "2", "verified": true, "selection": "x-nstack-app-data-manifest-version"],
                              "storage_manifest_version": drift ? "5" : String(tower.installedVersion),
                              "storage_manifest_sha256": drift ? TypedChiefOfStaffPackage.reviewedVersion5Sha256 : tower.installedSha, "ready": true,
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
                XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), String(tower.installedVersion))
                let clause = (b["where"] as? [[String: Any]])?.first
                XCTAssertEqual(clause?["column"] as? String, "container_id"); XCTAssertEqual(clause?["value"] as? String, channelId)
                XCTAssertEqual(b["limit"] as? Int, 200)
                tower.lock.withLock { tower.queries.append((table, b)) }
                var all = (tower.rows[table] ?? []) + (table == "cos_evidence" ? tower.evidenceExtra : [])
                if let since = (b["where"] as? [[String: Any]])?.first(where: { $0["column"] as? String == "changed_at" }) {
                    XCTAssertEqual(since["op"] as? String, "gte")
                    all = all.filter { ($0["changed_at"] as? String ?? "") >= (since["value"] as? String ?? "") }
                }
                let start = (b["after"] as? String).flatMap(Int.init) ?? 0
                let page = Array(all.dropFirst(start).prefix(200)), more = start + 200 < all.count
                var out: [String: Any] = ["rows": page, "has_more": more]
                if more { out["after"] = String(start + 200) }
                return (200, out)
            }
            if request.httpMethod == "POST", sub.hasPrefix("tables/cos_corrections/rows/") {
                let key = String(sub.split(separator: "/").last!)
                if tower.unsafeRead { return (409, ["code": "unsafe_read_profile"]) }
                if tower.dropWrite { throw URLError(.networkConnectionLost) }
                if tower.replayReceipt, let row = tower.conflictRow {
                    return (200, ["status": "committed", "client_mutation_id": body(request)["client_mutation_id"] as! String,
                                  "replayed": true, "row": row])
                }
                if tower.conflictRow != nil { return (409, ["code": "conflict"]) }
                if (tower.rows["cos_corrections"] ?? []).contains(where: { $0["id"] as? String == key }) { return (409, ["code": "conflict"]) }
                let b = body(request)
                tower.inserts.append(b)
                var row = b["data"] as! [String: Any]; row["id"] = key; row["row_version"] = "1"; row["container_id"] = channelId; row["changed_at"] = "2099-01-01T00:00:00Z"
                tower.rows["cos_corrections", default: []].append(row)
                return (201, ["row": ["id": key]])
            }
            if request.httpMethod == "GET", sub.hasPrefix("tables/cos_corrections/rows/") {
                let key = String(sub.split(separator: "/").last!)
                if let row = tower.conflictRow { return (200, ["row": row]) }
                if let row = (tower.rows["cos_corrections"] ?? []).first(where: { $0["id"] as? String == key }) { return (200, ["row": row]) }
                return (404, ["code": "unavailable"])
            }
            return (404, [:])
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin(origin), transport: transport, signer: identity))
        var service = ChiefOfStaffService(api: api, workspace: ws, ownerNpub: ownerNpub, appNpub: appNpub, viewerNpub: viewer ?? ownerNpub)
        service.tablesPackage = tables ?? package
        if let localCopy { service.cache = LocalContentSnapshot(store: localCopy.store, identity: localCopy.identity, boundary: localCopy.boundary) }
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

    func testVersion5ColumnsAreToleratedReadWithTheV5HeaderAndKeywordsKeepTheirProvenance() async throws {
        let v5 = package.profiles[1]
        let tower = makeTower(version: v5.version, sha: v5.sha256)
        // Version 5 rows: the added columns on topics and evidence, plus a topic whose keywords come from the body only (and plain strings).
        var topics = fixtureRows("topics")
        topics[0]["keywords_json"] = "[{\"keyword\":\"Running\",\"provenance\":\"agent_proposed\"},{\"keyword\":\"ballot\",\"provenance\":\"owner_corrected\"},{\"keyword\":\"running\",\"provenance\":\"owner_corrected\"}]"
        topics[0]["last_human_activity_at"] = "2026-12-09T01:00:00+00:00"
        topics[0]["broader_topic_key"] = "plat"
        topics[1]["body_json"] = "{\"keywords\":[\"marathon\",{\"keyword\":\"entry\",\"provenance\":\"owner_corrected\"},{\"provenance\":\"x\"},7]}"
        var evidence = fixtureRows("evidence")
        for i in evidence.indices { evidence[i]["source_author_kind"] = i == 0 ? "human" : "unknown" }
        tower.rows["cos_topics"] = topics; tower.rows["cos_evidence"] = evidence
        let (service, transport) = try await service(tower)
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let (ontology, _, _) = try ready(result)
        if case .ready(_, _, _, _, _, _, _, _, let version) = result { XCTAssertEqual(version, 5) }
        XCTAssertEqual(ontology.evidence.count, 2, "the new evidence column changes nothing the reader shows")
        let first = try XCTUnwrap(ontology.topics.first { $0.id == (topics[0]["topic_key"] as? String) })
        XCTAssertEqual(first.keywords, [ChiefOfStaffKeyword(keyword: "running", provenance: "agent_proposed"), ChiefOfStaffKeyword(keyword: "ballot", provenance: "owner_corrected")],
                       "lowercased, de-duplicated by word, provenance kept")
        XCTAssertTrue(first.keywords[1].ownerCorrected)
        XCTAssertEqual(first.organisation.object["last_human_activity_at"] as? String, "2026-12-09T01:00:00+00:00")
        let second = try XCTUnwrap(ontology.topics.first { $0.id == (topics[1]["topic_key"] as? String) })
        XCTAssertEqual(second.keywords, [ChiefOfStaffKeyword(keyword: "marathon", provenance: "agent_proposed"), ChiefOfStaffKeyword(keyword: "entry", provenance: "owner_corrected")])
        // A version 4 row (no keyword columns) simply has none.
        XCTAssertTrue(ChiefOfStaffTopic(id: "t", name: "T", kind: "project").keywords.isEmpty)
        _ = transport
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

    func testSelectedResponseCannotMoveFromFourToFive() async throws {
        let tower = makeTower()
        tower.drift = true
        let (service, _) = try await service(tower)
        let state = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        guard case .indexUnavailable = state else { return XCTFail("accepted stale discovery") }
    }

    func testCorrectionReconnectReopensFrozenRequestAndHoldsOnNewStorage() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let correction = ChiefOfStaffCorrection(id: "10000000-0000-4000-8000-0000000000b1", kind: "archive_topic",
            createdByNpub: ownerNpub, createdAt: "2026-12-07T00:00:00Z", topicId: "topic_x", archived: true)
        func writes(_ transport: StubTransport) -> [URLRequest] {
            transport.recorded.filter { $0.httpMethod == "POST" && $0.url!.path.contains("/cos_corrections/rows/") }
        }
        tower.dropWrite = true
        let (first, offline) = try await service(tower)
        do {
            _ = try await first.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
            XCTFail("lost reply")
        } catch ChiefOfStaffError.offline { }
        let original = try XCTUnwrap(writes(offline).first)
        let local = try XCTUnwrap(localCopy)
        let directory = URL(fileURLWithPath: local.store.path).deletingLastPathComponent()
        localCopy = (try LocalStore(directory: directory), local.identity, local.boundary)
        tower.dropWrite = false
        tower.installedVersion = 5
        tower.installedSha = TypedChiefOfStaffPackage.reviewedVersion5Sha256
        let (reopened, changed) = try await service(tower)
        do {
            _ = try await reopened.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
            XCTFail("silently upgraded")
        } catch ChiefOfStaffError.conflict { }
        XCTAssertTrue(writes(changed).isEmpty)
        tower.installedVersion = profile.version
        tower.installedSha = profile.sha256
        let other = try TowerOrigin("https://other.example")
        let connection = ConnectionRecord(origin: other, signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: ws, appNpub: appNpub, label: "Other", slug: nil, towerBaseURL: other.description,
                                        role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let previous = localCopy
        localCopy = (local.store, local.identity, try WorkspaceBoundary(connection: connection, workspace: workspace))
        let (switched, foreign) = try await service(tower, origin: other.description)
        do {
            _ = try await switched.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
            XCTFail("changed origin")
        } catch ChiefOfStaffError.conflict { }
        XCTAssertTrue(writes(foreign).isEmpty)
        localCopy = previous
        let (retry, online) = try await service(tower)
        do {
            _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 2, correction: correction)
            XCTFail("changed cohort")
        } catch ChiefOfStaffError.notInitialized { }
        XCTAssertTrue(writes(online).isEmpty)
        var row = try XCTUnwrap(body(original)["data"] as? [String: Any])
        row["id"] = original.url!.lastPathComponent
        row["container_id"] = channelId
        for field in ["id", "cohort_id", "container_id", "author_npub", "payload_json", "correction_key"] {
            var other = row
            other[field] = "different"
            tower.conflictRow = other
            do {
                _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
                XCTFail("accepted conflict with differing " + field)
            } catch ChiefOfStaffError.conflict { }
        }
        row["authored_at"] = "2026-12-07T00:00:00.000Z"
        tower.conflictRow = row
        tower.unsafeRead = true
        do {
            _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
            XCTFail("unsafe profile must hold even with a matching row")
        } catch ChiefOfStaffError.conflict { }
        tower.unsafeRead = false
        _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
        tower.replayReceipt = true
        tower.conflictRow?["payload_json"] = "{}"
        do {
            _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
            XCTFail("accepted a different payload with the same mutation ID")
        } catch ChiefOfStaffError.conflict { }
        tower.conflictRow = row
        _ = try await retry.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: correction)
        XCTAssertEqual(writes(online).count, 10)
        for request in writes(online) {
            XCTAssertEqual(request.httpBody, original.httpBody)
            XCTAssertEqual(request.url, original.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "4")
        }
    }

    func testACorrectionIsAnAppendOnlyRowInTheCohortChannelAndReplayingItIsIdempotent() async throws {
        try await enableLocalCopy()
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
        let different = ChiefOfStaffCorrection(id: correction.id, kind: "archive_topic", createdByNpub: ownerNpub, createdAt: "2026-12-07T00:00:00Z", topicId: "other", archived: true)
        do {
            _ = try await service.appendCorrection(agentNpub: agentNpub, assignmentEpoch: 1, correction: different)
            XCTFail("accepted mismatched payload")
        } catch ChiefOfStaffError.conflict { }
    }

    func testRowIdsCarryTheCohortLikeAndroid() {
        XCTAssertEqual(ChiefOfStaffTables.rowId(cohortId: "c", logicalId: "x"), String(SHA256Hex.of("c").prefix(10)) + ".x")
    }

    // MARK: Scale (Pete's live index: 961 topics, 3,184 evidence rows)

    /// Rows shaped like the live import: long organisation bodies, a sparse raw record on half the topics, evidence with history.
    func scaleRows(topics topicCount: Int, evidence evidenceCount: Int, changedAtOffset: Int = 0) -> (topics: [[String: Any]], evidence: [[String: Any]]) {
        let topicTemplate = fixtureRows("topics")[0], evidenceTemplate = fixtureRows("evidence")[0]
        let prose = String(repeating: "Living index of the work, its aims and the evidence behind it. ", count: 12)
        func stamp(_ i: Int) -> String { String(format: "2026-12-04T%02d:%02d:%02d.%06d+00:00", (i / 3600) % 24, (i / 60) % 60, i % 60, 0) }
        let topics: [[String: Any]] = (0..<topicCount).map { i in
            var row = topicTemplate
            let key = String(format: "topic_scale-%04d_%012x", i, i * 7919)
            row["id"] = ChiefOfStaffTables.rowId(cohortId: cohortId, logicalId: key); row["topic_key"] = key
            row["name"] = "Topic \(i) " + (i % 3 == 0 ? "platform" : "product")
            row["description"] = prose
            var body = (try! JSONSerialization.jsonObject(with: Data((topicTemplate["body_json"] as! String).utf8))) as! [String: Any]
            body["purpose"] = prose; body["outcome"] = prose
            row["body_json"] = String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            if i % 2 == 0 { row["raw_json"] = String(decoding: try! JSONSerialization.data(withJSONObject: ["id": key, "name": row["name"]!, "kind": "feature", "description": prose, "aliases": [], "archived": false]), as: UTF8.self) }
            row["changed_at"] = stamp(i + changedAtOffset); row["row_version"] = "1"
            return row
        }
        let evidence: [[String: Any]] = (0..<evidenceCount).map { i in
            var row = evidenceTemplate
            let key = String(format: "ev_%016x", i)
            row["id"] = ChiefOfStaffTables.rowId(cohortId: cohortId, logicalId: key); row["evidence_key"] = key
            row["topic_key"] = topics[i % topicCount]["topic_key"] as! String
            row["record_id"] = String(format: "aaaaaaaa-0000-4000-8000-%012d", i)
            row["source_title"] = "Source \(i)"; row["explanation"] = prose
            row["raw_json"] = String(decoding: try! JSONSerialization.data(withJSONObject: ["id": key, "topic_id": row["topic_key"]!, "source_type": "message", "record_id": row["record_id"]!, "status": "active", "explanation": prose, "score": 0.5, "source_title": "t"]), as: UTF8.self)
            row["changed_at"] = stamp(i + changedAtOffset); row["row_version"] = "1"
            return row
        }
        return (topics, evidence)
    }

    func testScaleBaseline() async throws {
        let tower = makeTower()
        let rows = scaleRows(topics: 961, evidence: 3184)
        tower.rows["cos_topics"] = rows.topics; tower.rows["cos_evidence"] = rows.evidence
        let (service, _) = try await service(tower)
        let clock = ContinuousClock()
        var result: CohortLoadResult?
        let read = try await clock.measure { result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1) }
        var appliedOpt: ChiefOfStaffAppliedOntology?
        let applyTime = clock.measure { appliedOpt = result?.applied }
        let applied = try XCTUnwrap(appliedOpt)
        let ui = clock.measure {
            let browse = ChiefOfStaffOntologyLogic.filterTopics(applied.topics.filter { !$0.archived }, recentFirst: false)
            _ = ChiefOfStaffHierarchy(topics: browse)
            _ = ChiefOfStaffOntologyLogic.searchTopics(topics: applied.topics, evidence: applied.evidence, query: "platform", includeArchived: false)
        }
        let bytes = try JSONSerialization.data(withJSONObject: rows.topics + rows.evidence).count
        print("SCALE-BASELINE readCohort(stub transport)=\(read) applyCorrections=\(applyTime) uiDerivation=\(ui) requests=\(tower.log.count) rowBytes=\(bytes) topics=\(applied.topics.count) evidence=\(applied.evidence.count)")
        XCTAssertEqual(applied.topics.count, 961)
    }

    // MARK: Local copy and delta reads

    private func queries(_ tower: Tower, _ table: String) -> [[String: Any]] { tower.lock.withLock { tower.queries.filter { $0.table == table }.map(\.body) } }
    private func sinceFilter(_ body: [String: Any]) -> String? { (body["where"] as? [[String: Any]])?.first { $0["column"] as? String == "changed_at" }?["value"] as? String }

    func testAnUnchangedIndexIsShownFromTheLocalCopyWithoutAnyRequest() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let first = try await service(tower).0
        _ = try await first.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let before = tower.log.count
        // A relaunch: a new service over the same device store answers from it before anything else happens.
        let relaunched = try await service(tower).0
        let cachedResult = await relaunched.cachedCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let cached = try XCTUnwrap(cachedResult)
        let (ontology, corrections, jobStatus) = try ready(cached)
        XCTAssertEqual(Set(ontology.topics.map(\.name)), ["Chief of Staff", "Platform Suite Architecture"])
        XCTAssertEqual(ontology.evidence.count, 2); XCTAssertEqual(corrections.corrections.count, 2); XCTAssertEqual(jobStatus.scheduleState, "healthy")
        XCTAssertEqual(tower.log.count, before, "showing the local copy made a request")
        // A boundary that holds no copy has nothing to show.
        let stranger = try await service(makeTower()).0
        localCopy = nil
        let other = try await service(tower).0
        let none = await other.cachedCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertNil(none); _ = stranger
    }

    func testARefreshReadsOnlyRowsChangedSinceTheCopyAndMergesThem() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let scale = scaleRows(topics: 400, evidence: 450)
        tower.rows["cos_topics"] = scale.topics; tower.rows["cos_evidence"] = scale.evidence
        let (service, _) = try await service(tower)
        let cold = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(try ready(cold).0.topics.count, 400)
        XCTAssertEqual(queries(tower, "cos_topics").count, 2); XCTAssertEqual(queries(tower, "cos_evidence").count, 3)
        XCTAssertTrue(queries(tower, "cos_topics").allSatisfy { sinceFilter($0) == nil })
        // Later the agent renames one topic and adds one evidence row.
        var topics = scale.topics
        topics[7]["name"] = "Renamed in the background"; topics[7]["row_version"] = "2"; topics[7]["changed_at"] = "2026-12-05T01:00:00.000000+00:00"
        var evidence = scale.evidence
        var added = evidence[0]; added["id"] = ChiefOfStaffTables.rowId(cohortId: cohortId, logicalId: "ev_new"); added["evidence_key"] = "ev_new"
        added["record_id"] = "bbbbbbbb-0000-4000-8000-000000000001"; added["raw_json"] = NSNull(); added["changed_at"] = "2026-12-05T01:00:01.000000+00:00"; added["row_version"] = "1"
        evidence.append(added)
        tower.rows["cos_topics"] = topics; tower.rows["cos_evidence"] = evidence
        let beforeTopics = queries(tower, "cos_topics").count, beforeEvidence = queries(tower, "cos_evidence").count
        let warm = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let (ontology, _, _) = try ready(warm)
        XCTAssertEqual(ontology.topics.count, 400); XCTAssertEqual(ontology.evidence.count, 451)
        XCTAssertTrue(ontology.topics.contains { $0.name == "Renamed in the background" })
        // One page per table, filtered from shortly before the newest row the copy held.
        XCTAssertEqual(queries(tower, "cos_topics").count - beforeTopics, 1); XCTAssertEqual(queries(tower, "cos_evidence").count - beforeEvidence, 1)
        let since = try XCTUnwrap(sinceFilter(try XCTUnwrap(queries(tower, "cos_topics").last)))
        XCTAssertTrue(since > "2026-12-04T00:00:00" && since < "2026-12-05", since)
        // The discovery and grant checks of the first read are not repeated inside the verification window.
        func discovery(_ log: [String]) -> Int { log.filter { $0.hasSuffix("/scopes") || $0.hasSuffix("/members") || $0.hasSuffix("/grants") }.count }
        XCTAssertEqual(discovery(tower.log), 5, "scopes once, grants and members before and after the first read, and nothing for the second")
    }

    func testAFirstLoadPublishesTopicsWhileEvidenceIsStillArrivingAndResumesAfterAnInterruption() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let scale = scaleRows(topics: 961, evidence: 3184)
        tower.rows["cos_topics"] = scale.topics; tower.rows["cos_evidence"] = scale.evidence
        let (service, _) = try await service(tower)
        let published = PublishedResults()
        let final = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1) { published.add($0) }
        XCTAssertEqual(try ready(final).0.evidence.count, 3184)
        let early = try XCTUnwrap(published.all.first)
        XCTAssertEqual(try ready(early).0.topics.count, 961, "topics are shown before the evidence finishes")
        XCTAssertLessThanOrEqual(try ready(early).0.evidence.count, 3184)
        // A read that stopped half way through evidence leaves a partial copy that the next read continues from, not from the start.
        let stored = await service.loadRowSet(agentNpub: agentNpub, epoch: 1)
        var partial = try XCTUnwrap(stored)
        let keep = partial.list("cos_evidence").prefix(1000)
        partial.rows["cos_evidence"] = Dictionary(uniqueKeysWithValues: keep.map { ($0["id"] as! String, $0) })
        partial.cursors["cos_evidence"] = ChiefOfStaffRowSet.cursor(after: keep.last!["changed_at"] as! String)
        partial.complete.remove("cos_evidence")
        await service.saveRowSet(partial, agentNpub: agentNpub, epoch: 1)
        let pagesBefore = queries(tower, "cos_evidence").count
        let resumed = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(try ready(resumed).0.evidence.count, 3184)
        XCTAssertLessThan(queries(tower, "cos_evidence").count - pagesBefore, 14, "resumed from the cursor instead of re-reading all 16 pages")
    }

    func testACopyOlderThanADayIsReadInFullAndShowsDeletions() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let (service, _) = try await service(tower)
        _ = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let stored = await service.loadRowSet(agentNpub: agentNpub, epoch: 1)
        var copy = try XCTUnwrap(stored)
        copy.fullSyncAt = Date().addingTimeInterval(-25 * 3600)
        await service.saveRowSet(copy, agentNpub: agentNpub, epoch: 1)
        let gone = tower.rows["cos_topics"]!.first { $0["name"] as? String == "Chief of Staff" }?["topic_key"] as? String
        // Deleted on the server with its evidence: a delta cannot show that.
        tower.rows["cos_topics"] = tower.rows["cos_topics"]!.filter { $0["topic_key"] as? String != gone }
        tower.rows["cos_evidence"] = tower.rows["cos_evidence"]!.filter { $0["topic_key"] as? String != gone }
        let before = queries(tower, "cos_topics").count
        let result = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertEqual(try ready(result).0.topics.map(\.name), ["Platform Suite Architecture"])
        XCTAssertNil(sinceFilter(try XCTUnwrap(queries(tower, "cos_topics")[before])))
    }

    func testTheLocalCopyIsBoundToItsProfileAndRowCodecRoundTrips() async throws {
        try await enableLocalCopy()
        let tower = makeTower()
        let (service, _) = try await service(tower)
        _ = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        let stored = await service.loadRowSet(agentNpub: agentNpub, epoch: 1)
        let copy = try XCTUnwrap(stored)
        let again = try XCTUnwrap(ChiefOfStaffRowSet.decode(try copy.encoded()))
        XCTAssertEqual(again.list("cos_topics").count, copy.list("cos_topics").count)
        XCTAssertEqual(again.cursors, copy.cursors); XCTAssertEqual(again.channelId, channelId); XCTAssertTrue(again.isComplete)
        XCTAssertNil(ChiefOfStaffRowSet.decode(Data("not a copy".utf8)))
        // A copy written under another profile is not merged into a read of this one: the read starts over.
        var other = copy; other.profileVersion = 99
        await service.saveRowSet(other, agentNpub: agentNpub, epoch: 1)
        let before = queries(tower, "cos_topics").count
        _ = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        XCTAssertNil(sinceFilter(try XCTUnwrap(queries(tower, "cos_topics")[before])))
    }

    final class PublishedResults: @unchecked Sendable {
        private let lock = NSLock(); private var items: [CohortLoadResult] = []
        func add(_ r: CohortLoadResult) { lock.withLock { items.append(r) } }
        var all: [CohortLoadResult] { lock.withLock { items } }
    }

    // MARK: Opening and updating the index (ChiefOfStaffCohortLoader)

    /// A real ready result from the fixture tower, and a copy of it as a later revision (the agent changed the index).
    private func readyPair() async throws -> (CohortLoadResult, CohortLoadResult) {
        let (service, _) = try await service(makeTower())
        let base = try await service.readCohort(agentNpub: agentNpub, assignmentEpoch: 1)
        guard case .ready(let channel, let epoch, let job, let jobV, let ontology, _, let corrections, let corrV, let profile) = base else { XCTFail("not ready"); throw CancellationError() }
        return (base, .ready(channel: channel, assignmentEpoch: epoch, jobStatus: job, jobStatusVersionId: jobV, ontology: ontology, ontologyVersionId: "newer",
                             corrections: corrections, correctionsVersionId: corrV, tableProfileVersion: profile))
    }

    @MainActor private func revision(_ loader: ChiefOfStaffCohortLoader) -> String? { if case .ready(let c) = loader.state { return c.revision }; return nil }

    @MainActor func testAnOpenedIndexStaysOnScreenWhileItIsUpdatedAndNothingBlanksIt() async throws {
        let (old, newer) = try await readyPair()
        let loader = ChiefOfStaffCohortLoader()
        let seen = StateLog()
        let source = ChiefOfStaffCohortSource(cached: { old }, read: { _ in
            await MainActor.run { seen.add(loader) }       // the moment the request is in flight
            try await Task.sleep(for: .milliseconds(50))
            return newer
        })
        await loader.load(source: source, epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(seen.ready, [true], "the stored index was on screen before the request, with the update indicated")
        XCTAssertEqual(seen.freshness, [.updating])
        XCTAssertNotEqual(revision(loader), ChiefOfStaffReadyCohort.revisionOf(old), "the update replaced it")
        XCTAssertEqual(loader.freshness, .idle)
        let afterUpdate = revision(loader)
        // Coming back to the screen: it is ready at once, never idle or loading, however long the update takes.
        let again = StateLog()
        let slow = ChiefOfStaffCohortSource(cached: { old }, read: { _ in await MainActor.run { again.add(loader) }; return newer })
        await loader.load(source: slow, epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(again.ready, [true])
        XCTAssertEqual(revision(loader), afterUpdate, "an unchanged update left the index exactly as it was")
    }

    @MainActor func testAFailedOrSlowUpdateKeepsTheIndexAndOnlyADefiniteAnswerReplacesIt() async throws {
        let (old, _) = try await readyPair()
        let loader = ChiefOfStaffCohortLoader()
        await loader.load(source: ChiefOfStaffCohortSource(cached: { old }, read: { _ in old }), epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        let shown = revision(loader)
        XCTAssertNotNil(shown)
        // The network is gone: the index stays, the update is marked failed.
        await loader.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { _ in throw URLError(.notConnectedToInternet) }), epoch: 1, isCurrent: { true }, describe: { _ in "offline" })
        XCTAssertEqual(revision(loader), shown); XCTAssertEqual(loader.freshness, .failed("offline"))
        // The server could not be confirmed (a transient code): same.
        await loader.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { _ in .indexUnavailable(.unavailable("http_503")) }), epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(revision(loader), shown); XCTAssertEqual(loader.freshness, .failed("Topic index is unavailable"))
        // A later successful update clears the failure.
        await loader.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { _ in old }), epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(loader.freshness, .idle)
        // A definite answer is shown: the tables are no longer the active storage.
        await loader.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { _ in .indexUnavailable(.notActive(phase: "imported")) }), epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(loader.state, .indexUnavailable(.notActive(phase: "imported")))
        // With nothing stored the first load shows a spinner state, and a failure is an error with no index to keep.
        let fresh = ChiefOfStaffCohortLoader()
        await fresh.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { _ in throw URLError(.timedOut) }), epoch: 1, isCurrent: { true }, describe: { _ in "timed out" })
        XCTAssertEqual(fresh.state, .error("timed out"))
    }

    @MainActor func testAFirstLoadShowsTopicsFromAPartialAnswerAndALatePartialNeverReplacesTheFinal() async throws {
        let (partial, final) = try await readyPair()
        let loader = ChiefOfStaffCohortLoader()
        let states = StateLog()
        let source = ChiefOfStaffCohortSource(cached: { nil }, read: { progress in
            await MainActor.run { states.add(loader) }
            progress(partial)
            try await Task.sleep(for: .milliseconds(100))
            await MainActor.run { states.add(loader) }
            return final
        })
        await loader.load(source: source, epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        XCTAssertEqual(states.ready, [false, true], "loading before the partial arrived, the partial's topics on screen before the final")
        XCTAssertEqual(revision(loader), ChiefOfStaffReadyCohort.revisionOf(final))
        // A partial that arrives after the final is dropped.
        let late = ChiefOfStaffCohortLoader()
        await late.load(source: ChiefOfStaffCohortSource(cached: { nil }, read: { progress in
            Task { try? await Task.sleep(for: .milliseconds(150)); progress(partial) }
            return final
        }), epoch: 1, isCurrent: { true }, describe: { $0.localizedDescription })
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(revision(late), ChiefOfStaffReadyCohort.revisionOf(final))
    }

    @MainActor final class StateLog {
        var ready: [Bool] = [], freshness: [ChiefOfStaffFreshness] = [], revisions: [String?] = []
        func add(_ loader: ChiefOfStaffCohortLoader) {
            if case .ready(let c) = loader.state { ready.append(true); revisions.append(c.revision) } else { ready.append(false); revisions.append(nil) }
            freshness.append(loader.freshness)
        }
    }
}
