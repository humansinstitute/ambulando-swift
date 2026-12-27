import Foundation
import XCTest
@testable import AmbulandoCore

/// The NStack Schema screen's model: where the installed manifest sits in this build's reviewed chain, what is pending, and when the
/// on-load notice asks again.
final class NStackSchemaTests: XCTestCase {
    let inbox = try! TypedInboxPackage.bundled()
    let cos = try! TypedChiefOfStaffPackage.bundled()
    let v2 = TypedInboxInstallBase(version: 2, sha256: TypedInboxPackage.reviewedVersion2BaseSha256)
    let v3 = TypedInboxInstallBase(version: 3, sha256: TypedInboxPackage.reviewedVersion3Sha256)
    let v4 = TypedInboxInstallBase(version: 4, sha256: TypedChiefOfStaffPackage.reviewedVersion4Sha256)
    let v5 = TypedInboxInstallBase(version: 5, sha256: TypedChiefOfStaffPackage.reviewedVersion5Sha256)

    func snapshot(_ installed: NStackSchemaInstalled, canApprove: Bool = true) -> NStackSchemaSnapshot {
        NStackSchemaCatalog.snapshot(installed: installed, inbox: inbox, chiefOfStaff: cos, canApprove: canApprove)
    }

    private let extraVersions: [Int64] = [6, 7, 8, 9, 10, 11, 12]
    private let extraKinds: [NStackSchemaKind] = [.routines, .agents, .stepData, .remoteAgents, .localRoutines, .quickData, .quickHistory]


    func testReviewedChain() {
        let s = snapshot(.installed(v2))
        XCTAssertEqual(s.entries.map(\.version), [2, 3, 4, 5] + extraVersions)
        XCTAssertEqual(s.entries.map(\.kind), [.inbox, .inbox, .chiefOfStaff, .chiefOfStaff] + extraKinds)
        XCTAssertEqual(s.entries[3].baseSha256, v4.sha256, "version 5 extends exactly version 4")
        XCTAssertEqual(s.entries[1].sha256, v3.sha256)
        XCTAssertEqual(s.entries[2].sha256, v4.sha256)
        XCTAssertEqual(s.entries[3].sha256, v5.sha256)
    }

    func testOnV2OnlyInboxV3IsPendingAndV4WaitsOnIt() {
        let s = snapshot(.installed(v2))
        XCTAssertNil(s.problem)
        XCTAssertEqual(s.entries.map(\.status), [.applied, .pending, .waiting(onVersion: 3), .waiting(onVersion: 3)] + extraVersions.map { _ in .waiting(onVersion: 3) })
        XCTAssertEqual(s.pending.map(\.version), [3])
        XCTAssertEqual(s.awaiting.map(\.version), [3, 4, 5] + extraVersions)
    }

    func testOnV3ChiefOfStaffV4IsPendingWithItsReviewSummary() {
        let s = snapshot(.installed(v3))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .pending, .waiting(onVersion: 4)] + extraVersions.map { _ in .waiting(onVersion: 4) })
        let summary = try! XCTUnwrap(s.pending.first?.summary)
        XCTAssertEqual(summary.sha256, v4.sha256)
        XCTAssertEqual(summary.baseSha256, v3.sha256)
        XCTAssertFalse(summary.addedTables.isEmpty)
    }

    func testOnV4ChiefOfStaffV5IsPendingAndOwnerOnlyColumnsAreSummarised() {
        let s = snapshot(.installed(v4))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .applied, .pending] + extraVersions.map { _ in .waiting(onVersion: 5) })
        XCTAssertEqual(s.pending.map(\.version), [5])
        let summary = try! XCTUnwrap(s.pending.first?.summary)
        XCTAssertEqual(summary.sha256, v5.sha256)
        XCTAssertEqual(summary.baseSha256, v4.sha256)
        XCTAssertEqual(s.pending.first?.title, "Chief of Staff topic index tables (version 5)")
    }

    func testOnV5OnlyExactRoutinesSuccessorIsPending() throws {
        let s = snapshot(.installed(v5))
        XCTAssertEqual(s.pending.map(\.version), [6])
        let item = try XCTUnwrap(s.pending.first)
        XCTAssertEqual(item.summary?.addedTables.count, 14)
        XCTAssertEqual(item.summary?.preservedTables.count, 14)
        XCTAssertEqual(item.summary?.verbs, ["ambulando.routine_read": "channel.read", "ambulando.routine_write": "channel.write"])
        XCTAssertEqual(item.baseSha256, v5.sha256)
        XCTAssertEqual(snapshot(.installed(RoutinesSchema.storage)).pending.map(\.version), [7])
        XCTAssertTrue(snapshot(.installed(.init(version: 5, sha256: "other"))).pending.isEmpty)
        let m = try XCTUnwrap(RoutinesSchema.profile?.manifest)
        let old = try XCTUnwrap(cos.profiles.last?.manifest)
        for key in ["tables", "verbs"] {
            for (name, value) in try XCTUnwrap(old[key]?.fields) { XCTAssertEqual(m[key]?[name], value) }
        }
        XCTAssertEqual(m["legacy_read_version"], old["legacy_read_version"])
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "6", storageSha: RoutinesSchema.digest))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "6", storageSha: "other"))
        XCTAssertEqual(cos.inboxSuccessors[RoutinesSchema.storage], v3)
        XCTAssertEqual(cos.resolve(installedVersion: 6, installedSha256: RoutinesSchema.digest), .current(cos.profiles.last!))
    }

    /// With storage 7 (`2ab2003e…`) installed, every legacy reader keeps working unchanged: the Personal Inbox (v5.3 read
    /// profile and its typed successor), Chief of Staff (version 5 profile) and Routines (v6 read profile with its tables).
    /// Any other storage 7 digest is not accepted.
    func testLegacyInboxChiefOfStaffAndRoutinesReadersWorkUnderStorage7() throws {
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "7", storageSha: AgentsSchema.digest), "Inbox v5.3 read profile")
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "6", storageSha: RoutinesSchema.digest))
        for void in ["30bd03121ca0f9884c1e34057ee5f2d8f43568cc41e27df25eb3ba054b30cc06", RoutinesSchema.digest, "other"] {
            XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "7", storageSha: void), void)
        }
        XCTAssertEqual(cos.inboxSuccessors[AgentsSchema.storage], v3, "the typed Inbox keeps its tables under storage 7")
        XCTAssertEqual(cos.resolve(installedVersion: 7, installedSha256: AgentsSchema.digest), .current(cos.profiles.last!),
                       "Chief of Staff reads with its version 5 profile")
        XCTAssertEqual(cos.resolve(installedVersion: 7, installedSha256: "other"), .unsupported)

        let routines = try XCTUnwrap(RoutinesSchema.profile)
        func capabilities(storage: Int, sha: String) -> CoreJSON {
            .object(["contract": .string("app-data-v5"), "app_slug": .string("ambulando"), "ready": .bool(true),
                     "storage_manifest_version": .integer(Int64(storage)), "storage_manifest_sha256": .string(sha),
                     "manifest_version": .integer(routines.version), "manifest_sha256": .string(routines.sha256),
                     "read_profile": .object(["version": .integer(routines.version), "verified": .bool(true),
                                              "selection": .string(AppDataTransport.profileHeader.lowercased())]),
                     "tables": .array(RoutineLibrary.names.map { .object(["name": .string($0),
                                                                          "binding": .object(["state": .string("active"), "verified": .bool(true)])]) })])
        }
        XCTAssertTrue(capabilities(storage: 7, sha: AgentsSchema.digest).verifiesRoutineProfile(routines, required: RoutineLibrary.names),
                      "Routines read through the v6 profile behind storage 7")
        XCTAssertTrue(capabilities(storage: 6, sha: RoutinesSchema.digest).verifiesRoutineProfile(routines, required: RoutineLibrary.names))
        XCTAssertFalse(capabilities(storage: 7, sha: "30bd03121ca0f9884c1e34057ee5f2d8f43568cc41e27df25eb3ba054b30cc06")
            .verifiesRoutineProfile(routines, required: RoutineLibrary.names), "void digest")
    }

    func testOnV6OnlyExactAgentsSuccessorIsPendingAndKeepsEveryV6TableAndVerb() throws {
        let s = snapshot(.installed(RoutinesSchema.storage))
        let item = try XCTUnwrap(s.pending.first)
        XCTAssertEqual(item.kind, .agents)
        XCTAssertEqual(item.title, "Agents tables (version 7)")
        XCTAssertEqual(item.sha256, AgentsSchema.digest)
        XCTAssertEqual(item.baseVersion, 6)
        XCTAssertEqual(item.baseSha256, RoutinesSchema.digest)
        XCTAssertEqual(item.summary?.addedTables, AgentsSchema.tables.sorted())
        XCTAssertEqual(item.summary?.verbs, [:], "storage 7 adds no verb")
        let pending = snapshot(.installed(AgentsSchema.storage)).pending
        XCTAssertEqual(pending.map(\.version), [8])
        XCTAssertEqual(pending.first?.summary?.addedTables, ["routine_step_data"])
        XCTAssertEqual(snapshot(.installed(StepSchema.storage)).pending.map(\.version), [9])
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "8", storageSha: StepSchema.storage.sha256))
        XCTAssertTrue(snapshot(.installed(.init(version: 7, sha256: RoutinesSchema.digest))).pending.isEmpty)

        let v7 = try XCTUnwrap(AgentsSchema.profile?.manifest), v6 = try XCTUnwrap(RoutinesSchema.profile?.manifest)
        for key in ["tables", "verbs"] {
            for (name, value) in try XCTUnwrap(v6[key]?.fields) { XCTAssertEqual(v7[key]?[name], value, name) }
        }
        XCTAssertEqual(v7["legacy_read_version"], v6["legacy_read_version"])

        // Every v6 reader keeps working once v7 is installed; unreviewed storage stays closed.
        XCTAssertTrue(AppDataCompatibility.allows(.v53, storage: "7", storageSha: AgentsSchema.digest))
        XCTAssertFalse(AppDataCompatibility.allows(.v53, storage: "7", storageSha: RoutinesSchema.digest))
        XCTAssertEqual(cos.inboxSuccessors[AgentsSchema.storage], v3)
        XCTAssertEqual(cos.resolve(installedVersion: 7, installedSha256: AgentsSchema.digest), .current(cos.profiles.last!))
        let routines = try XCTUnwrap(RoutinesSchema.profile)
        func caps(_ storage: TypedInboxInstallBase) -> CoreJSON {
            .object(["contract": .string("app-data-v5"), "app_slug": .string("ambulando"), "ready": .bool(true),
                     "manifest_version": .integer(6), "manifest_sha256": .string(routines.sha256),
                     "storage_manifest_version": .integer(storage.version), "storage_manifest_sha256": .string(storage.sha256 ?? ""),
                     "read_profile": .object(["version": .integer(6), "verified": .bool(true),
                                              "selection": .string(AppDataTransport.profileHeader.lowercased())]),
                     "tables": .array([.object(["name": .string("devices"),
                                                "binding": .object(["state": .string("active"), "verified": .bool(true)])])])])
        }
        XCTAssertTrue(caps(RoutinesSchema.storage).verifiesRoutineProfile(routines, required: ["devices"]))
        XCTAssertTrue(caps(AgentsSchema.storage).verifiesRoutineProfile(routines, required: ["devices"]))
        XCTAssertFalse(caps(.init(version: 7, sha256: RoutinesSchema.digest)).verifiesRoutineProfile(routines, required: ["devices"]))
        XCTAssertFalse(caps(.init(version: 8, sha256: AgentsSchema.digest)).verifiesRoutineProfile(routines, required: ["devices"]))
    }


    func testUnknownBaseFailsClosedAndNothingIsOfferedOrClaimedApplied() {
        // Right version number, wrong digest: not the reviewed base.
        let s = snapshot(.installed(TypedInboxInstallBase(version: 3, sha256: String(repeating: "0", count: 64))))
        XCTAssertEqual(s.problem, .unsupported(version: 3, sha256: String(repeating: "0", count: 64)))
        XCTAssertEqual(s.problem?.reasonCode, "unsupported_v3")
        XCTAssertTrue(s.entries.allSatisfy { $0.status == .unknown })
        XCTAssertTrue(s.pending.isEmpty)
        XCTAssertTrue(snapshot(.installed(TypedInboxInstallBase(version: 6, sha256: "ab"))).pending.isEmpty)
    }

    func testNotInstalledAndUnavailableAreVisibleWithReasonCodes() {
        XCTAssertEqual(snapshot(.notInstalled).problem?.reasonCode, "not_installed")
        let unavailable = snapshot(.unavailable("http_503"))
        XCTAssertEqual(unavailable.problem, .unavailable(code: "http_503"))
        XCTAssertEqual(unavailable.problem?.reasonCode, "http_503")
        XCTAssertTrue(unavailable.pending.isEmpty)
    }

    func testWithoutChiefOfStaffPackageOnlyTheInboxChainIsShown() {
        let s = NStackSchemaCatalog.snapshot(installed: .installed(v3), inbox: inbox, chiefOfStaff: nil, canApprove: false)
        XCTAssertEqual(s.entries.map(\.version), [2, 3])
        XCTAssertFalse(s.canApprove)
    }

    func testReminderPromptsOnceThenSnoozesAndAsksAgainForNewOrAgedSchemas() {
        let pendingV3 = snapshot(.installed(v2)).pending
        let pendingV4 = snapshot(.installed(v3)).pending
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(NStackSchemaReminder.shouldPrompt(pending: [], remembered: nil, now: now))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: nil, now: now))
        let remembered = NStackSchemaReminder.remember(pending: pendingV3, now: now)
        XCTAssertFalse(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(3600)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(NStackSchemaReminder.snooze + 1)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV4, remembered: remembered, now: now.addingTimeInterval(60)))
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: "garbage", now: now))
        // A clock set back after the answer must not silence the notice forever.
        XCTAssertTrue(NStackSchemaReminder.shouldPrompt(pending: pendingV3, remembered: remembered, now: now.addingTimeInterval(-3 * NStackSchemaReminder.snooze)))
    }
}

#if os(macOS)
extension NStackSchemaTests {
    func testRoutinesSignedApprovalAndCollisionHandling() async throws {
        try await signedApproval(prior: try XCTUnwrap(cos.profiles.last), candidate: try XCTUnwrap(RoutinesSchema.profile))
    }

    func testStepDataSignedApprovalOverExactlyV7() async throws {
        try await signedApproval(prior: try XCTUnwrap(AgentsSchema.profile), candidate: try XCTUnwrap(StepSchema.profile))
    }

    func testAgentsSignedApprovalOverExactlyV6() async throws {
        let v6 = try XCTUnwrap(RoutinesSchema.profile), v7 = try XCTUnwrap(AgentsSchema.profile)
        try await signedApproval(prior: v6, candidate: v7)
        // Never staged over anything but exactly v6, and only the bundled v7.
        let client = TowerClient(origin: try TowerOrigin("https://nstack.example"), transport: StubTransport { _ in XCTFail(); return (500, [:]) },
                                 signer: try await makeIdentity(), typedManifestBase: "/x")
        for (prior, candidate) in [(try XCTUnwrap(cos.profiles.last), v7), (v7, v7)] {
            do { try await RoutinesSchema.approve(client: client, path: "/x", prior: prior, candidate: candidate); XCTFail() }
            catch let failure as RoutinesSchema.Failure { XCTAssertEqual(failure.code, "unreviewed_base") }
        }
    }

    func testRemoteApprovalRequiresVerifiedStepData() async throws {
        let seven = snapshot(.installed(AgentsSchema.storage))
        XCTAssertEqual(seven.pending.map(\.version), [8])
        XCTAssertEqual(seven.entries.last?.status, .waiting(onVersion: 8))
        XCTAssertTrue(snapshot(.installed(.init(version: 8, sha256: AgentsSchema.digest))).pending.isEmpty)
        let eight = snapshot(.installed(StepSchema.storage))
        XCTAssertEqual(eight.pending.map(\.version), [9])
        let entry = try XCTUnwrap(eight.pending.first)
        XCTAssertEqual(entry.kind, .remoteAgents)
        XCTAssertEqual(entry.baseSha256, StepSchema.storage.sha256)
        XCTAssertEqual(entry.sha256, "3e9873ce354fb553d1c301665ec2d81e663a3fddb7ed1b9e2ef3022932b970b3")
        XCTAssertEqual(entry.summary?.addedTables, ["agent_remote_events"])
        XCTAssertEqual(snapshot(.installed(RemoteReview.storage)).awaiting.map(\.version), [10, 11, 12])
        let quick = try XCTUnwrap(QuickDataSchema.profile)
        XCTAssertEqual(snapshot(.installed(quick.base)).pending.first?.summary?.addedTables, ["quick_data_responses", "quick_data_values"])
        let history = try XCTUnwrap(QuickDataSchema.history)
        XCTAssertEqual(snapshot(.installed(history.base)).pending.first?.kind, .quickHistory)
        XCTAssertTrue(snapshot(.installed(.init(version: 12, sha256: history.sha256))).awaiting.isEmpty)
        try await signedApproval(prior: quick, candidate: history)
        try await signedApproval(prior: try XCTUnwrap(StepSchema.profile), candidate: try XCTUnwrap(RemoteAgentsSchema.profile))
    }

    func testQuickDataSignedUpgradeAndIdempotentReadback() async throws {
        try await signedApproval(prior: XCTUnwrap(LocalRoutinesSchema.profile), candidate: XCTUnwrap(QuickDataSchema.profile))
    }

    private func signedApproval(prior: TypedInboxPackage.Profile, candidate: TypedInboxPackage.Profile) async throws {
        let path = "/api/v5/workspaces/\(TypedChiefOfStaffLiveShapeTests.ws)/apps/\(Fixtures.appNpub)"
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try await makeIdentity(directory: directory)
        let next = String(candidate.version), last = String(prior.version)
        for mode in ["success", "changedBase", "collision", "wrongDigest", "wrongApproval", "badReadback"] + (candidate.version >= 10 ? ["installed", "resume", "foreignStage"] : []) {
            final class State: @unchecked Sendable { let lock = NSLock(); var read = false }
            let state = State()
            let transport = StubTransport { request in
                let signature = try decodeAuthorization(request)
                if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
                if request.url?.lastPathComponent == "manifests" {
                    XCTAssertEqual(request.url?.query, "status=staged")
                    let present = state.lock.withLock { defer { state.read = true }; return state.read || mode == "resume" || mode == "foreignStage" }
                    let row: [String: Any] = ["manifest_version":candidate.version, "checksum":mode == "foreignStage" ? "other" : candidate.sha256]
                    return (200, ["approved_head":prior.version, "all_head":present ? candidate.version : prior.version,
                                  "next_after_version":NSNull(), "staged":present ? [row] : []])
                }
                if let data = request.httpBody {
                    XCTAssertTrue(signature.tags.contains(["payload", SHA256Hex.of(data)]))
                    let body = try CoreJSON.parse(data)
                    if request.httpMethod == "PUT" {
                        XCTAssertEqual(request.url?.path, path + "/manifest")
                        XCTAssertEqual(body, TypedInboxApproval.stageBody(candidate))
                        if mode == "collision" { return (409, ["code": "manifest_version_reused"]) }
                        return (200, ["manifest_version": candidate.version, "checksum": mode == "wrongDigest" ? "other" : candidate.sha256, "approved": false])
                    }
                    XCTAssertEqual(request.url?.path, path + "/manifest/approve")
                    XCTAssertEqual(body, .object(["manifest_version": .integer(candidate.version), "manifest_sha256": .string(candidate.sha256)]))
                    return (200, ["manifest_version": candidate.version, "checksum": mode == "wrongApproval" ? "other" : candidate.sha256, "approved": true])
                }
                XCTAssertEqual(request.url?.path, path + "/capabilities")
                if candidate.version >= 10, request.value(forHTTPHeaderField: AppDataTransport.profileHeader) == nil {
                    return (200, ["storage_manifest_sha256": mode == "installed" ? candidate.sha256 : prior.sha256])
                }
                let read = try XCTUnwrap(request.value(forHTTPHeaderField: AppDataTransport.profileHeader))
                let p = read == last ? prior : candidate
                let tables: [[String: Any]] = p.manifest["tables"]!.fields!.keys.map {
                    ["name": $0, "binding": ["state": "active", "verified": true]]
                }
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": read,
                              "manifest_sha256": p.sha256, "storage_manifest_version": read,
                              "storage_manifest_sha256": mode == "changedBase" ? "other" : p.sha256,
                              "ready": !(mode == "badReadback" && read == next), "tables": tables,
                              "read_profile": ["version": read, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()]])
            }
            let client = TowerClient(origin: try TowerOrigin("https://nstack.example"), transport: transport,
                                     signer: identity, typedManifestBase: path)
            do {
                if candidate.version >= 8 {
                    let connection = ConnectionRecord(origin: try TowerOrigin("https://nstack.example"), signerNpub: TestKeys.npub, towerNpub: nil)
                    let workspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(TypedChiefOfStaffLiveShapeTests.ws, label: "Fixture")))
                    let runtime = try TypedInboxRuntime.make(boundary: WorkspaceBoundary(connection: connection, workspace: workspace),
                        store: LocalStore(directory: directory.appendingPathComponent(mode)), signer: identity,
                        transport: transport, engine: SyncEngine(), writeActivity: WorkspaceActivity(), assignment: { nil })
                    let entry = try XCTUnwrap(snapshot(.installed(candidate.base)).pending.first)
                    try await runtime.approveSchema(entry)
                } else {
                    try await RoutinesSchema.approve(client: client, path: path, prior: prior, candidate: candidate)
                }
                XCTAssertTrue(["success","installed","resume"].contains(mode))
            } catch is RoutinesSchema.Failure { XCTAssertFalse(["success","installed","resume"].contains(mode)) }
            let count = ["changedBase": 1, "collision": 2, "wrongDigest": 2, "wrongApproval": 4][mode] ?? 5
            let schemaRequests = transport.recorded.filter { $0.url?.lastPathComponent != "sync-encryption" }
            let requests = schemaRequests.filter { $0.url?.lastPathComponent != "manifests" }
            let expected = mode == "installed" || mode == "foreignStage" ? ["GET", "GET"] :
                mode == "resume" ? ["GET","GET","GET","POST","GET"] :
                (candidate.version >= 10 ? ["GET"] : []) + Array(["GET", "PUT", "GET", "POST", "GET"].prefix(count))
            XCTAssertEqual(requests.compactMap(\.httpMethod), expected, mode)
        }
    }
}
#endif

#if os(macOS)
extension NStackSchemaTests {
    func testDeviceSettingsSignedWriteAndReadback() async throws {
        let identity = try await makeIdentity()
        let p = try XCTUnwrap(RoutinesSchema.profile)
        let id = UUID().uuidString.lowercased()
        let values = ["max_agent_jobs": 15, "max_function_jobs": 5, "max_runs_per_routine": 1,
                      "max_queued_jobs": 500, "reserved_interactive": 2]
        let changes = CoreJSON.object(values.mapValues { .integer(Int64($0)) }.merging(
            ["missed_schedule": .string("catch_up_once")]) { _, new in new })
        for revision in [0, 3] {
            let transport = StubTransport { request in
                let signature = try decodeAuthorization(request)
                if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
                XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "6")
                if request.url?.lastPathComponent == "capabilities" {
                    return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": 6,
                                  "manifest_sha256": p.sha256, "storage_manifest_version": 6,
                                  "storage_manifest_sha256": p.sha256, "ready": true,
                                  "tables": [["name": "devices", "binding": ["state": "active", "verified": true]]],
                                  "read_profile": ["version": 6, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()]])
                }
                XCTAssertTrue(request.url!.path.hasSuffix("/tables/devices/rows/" + id))
                if let data = request.httpBody {
                    XCTAssertTrue(signature.tags.contains(["payload", SHA256Hex.of(data)]))
                    let body = try CoreJSON.parse(data)
                    XCTAssertEqual(body["expected_row_version"]?.text, String(revision))
                    XCTAssertEqual(body["data"]?["name"]?.text, revision == 0 ? "Mac" : nil)
                    XCTAssertEqual(body["data"]?["max_agent_jobs"]?.number, 15)
                    return (200, [:])
                }
                var row: [String: Any] = values
                row["missed_schedule"] = "catch_up_once"
                row["id"] = id
                row["platform"] = "macOS"
                row["row_version"] = revision + 1
                return (200, ["row": row])
            }
            let client = TowerClient(origin: try TowerOrigin("https://nstack.example"), transport: transport, signer: identity)
            let tables = TypedInboxTables(client: client, workspaceId: TypedChiefOfStaffLiveShapeTests.ws,
                                          appNpub: TypedChiefOfStaffLiveShapeTests.app, profileVersion: 6, allowed: ["devices"])
            let row = try await TypedInboxRuntime.deviceSettings(tables: tables, id: id, name: "Mac",
                                                                   expected: Int64(revision), changes: changes)
            XCTAssertEqual(row?["max_agent_jobs"]?.number, 15)
            let deviceRequests = transport.recorded.filter { $0.url?.lastPathComponent != "sync-encryption" }
            XCTAssertEqual(deviceRequests.compactMap(\.httpMethod), ["GET", revision == 0 ? "POST" : "PATCH", "GET"])
        }
    }
}
#endif

#if os(macOS)
extension NStackSchemaTests {
    func testWorkspaceDeviceDirectoryRequiresConsistentKeyAndBinding() throws {
        let binding = UUID().uuidString.lowercased(), group = UUID().uuidString.lowercased()
        let key = String(repeating: "0a", count: 32)
        let npub = try XCTUnwrap(NostrKeys.npub(publicKeyHex: key))
        let row: [String: CoreJSON] = [
            "binding_id": .string(binding), "executor_id": .string(binding), "name": .string("Desk"),
            "public_key": .string(key), "signer_npub": .string(npub), "device_suite": .string("nostr-v1"),
            "verified_fingerprint": .string(SHA256Hex.of(Data(repeating: 10, count: 32))),
            "group_ids": .array([.string(group)]), "revoked": .bool(false)
        ]
        let device = try WorkspaceRoutineDevice(.object(row))
        XCTAssertEqual(device.groups, [group])
        XCTAssertEqual(device.id, binding)
        let invalid: [String: CoreJSON] = ["executor_id": .string(group), "public_key": .string("00"),
            "verified_fingerprint": .string(key), "signer_npub": .string("bad"), "group_ids": .array([.null]),
            "revoked": .integer(0), "device_suite": .string("p256-sha256-v2")]
        for (field, value) in invalid {
            var changed = row
            changed[field] = value
            XCTAssertThrowsError(try WorkspaceRoutineDevice(.object(changed)), field)
        }
    }

    func testRoutineReassignmentRequiresReviewedHeadAndNewDecision() throws {
        let id = UUID().uuidString.lowercased()
        let old = UUID().uuidString.lowercased(), next = UUID().uuidString.lowercased()
        func head(_ action: String, expiry: String = "") -> CoreJSON {
            .object(["id": .string(id), "expires_at": .string(expiry),
                "intent": .object(["action": .string(action), "decision_id": .string(old)])])
        }
        XCTAssertEqual(try RoutineAssignment.predecessor(.null, expected: nil, decision: next), .null)
        XCTAssertThrowsError(try RoutineAssignment.predecessor(.null, expected: id, decision: next))
        XCTAssertThrowsError(try RoutineAssignment.predecessor(head("assign"), expected: nil, decision: next))
        XCTAssertThrowsError(try RoutineAssignment.predecessor(head("complete"), expected: id, decision: old))
        XCTAssertEqual(try RoutineAssignment.predecessor(head("renew"), expected: id, decision: next), .string(id))
        XCTAssertEqual(try RoutineAssignment.predecessor(head("claim", expiry: "2099-10-01T00:00:00.000Z"),
            expected: id, decision: next), .string(id))
        for action in ["assign","complete","cancel","claim","renew"] {
            XCTAssertEqual(try RoutineAssignment.predecessor(head(action, expiry: "2020-10-01T00:00:00.000Z"),
                expected: id, decision: next), .string(id))
        }
    }
}
#endif

#if os(macOS)
extension NStackSchemaTests {
    /// Storage 7 approval has no machine prerequisite: failed, offline, outdated or never-reported devices never block or alter staging.
    func testAgentsStorageApprovalProceedsRegardlessOfMachineReadiness() async throws {
        let workspace = Fixtures.workspaceId
        let key = String(repeating: "5", count: 64)
        let npub = NostrKeys.npub(publicKeyHex: key)!
        func device(_ id: String, revoked: Bool, reported: String?) -> [String: Any] {
            var row: [String: Any] = ["binding_id": id, "executor_id": id, "device_suite": "nostr-v1", "name": "Mini",
                                      "public_key": key, "signer_npub": npub, "verified_fingerprint": SHA256Hex.of(Data(hex: key)!),
                                      "revoked": revoked, "group_ids": [String]()]
            if let reported { row["model_ids"] = ["pi"]; row["models_reported_at"] = reported }
            return row
        }
        final class Seen: @unchecked Sendable { let lock = NSLock(); var deviceReads = 0 }
        for devices in [
            [device(UUID().uuidString.lowercased(), revoked: false, reported: nil)],
            [device(UUID().uuidString.lowercased(), revoked: false, reported: "2026-12-20T00:00:00.000Z"),
             device(UUID().uuidString.lowercased(), revoked: true, reported: nil)],
            [device(UUID().uuidString.lowercased(), revoked: false, reported: nil), device(UUID().uuidString.lowercased(), revoked: false, reported: nil)],
            [],
        ] {
            let seen = Seen()
            final class Count: @unchecked Sendable { let lock = NSLock(); var n = 0 }
            let manifestWrites = Count()
            let list = try JSONSerialization.data(withJSONObject: ["devices": devices])
            let transport = StubTransport { request in
                _ = try decodeAuthorization(request)
                let url = try XCTUnwrap(request.url)
                if url.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
                if url.path.hasSuffix("/encryption/state") { return (200, ["workspace_id": workspace, "mode": "standard"]) }
                if url.path.hasSuffix("/execution/devices") { seen.lock.withLock { seen.deviceReads += 1 }; return (200, try JSONSerialization.jsonObject(with: list)) }
                if url.path.contains("/manifest") { manifestWrites.lock.withLock { manifestWrites.n += 1 }; return (500, ["code": "stop"]) }
                let p = try XCTUnwrap(RoutinesSchema.profile)
                let tables: [[String: Any]] = p.manifest["tables"]!.fields!.keys.map { ["name": $0, "binding": ["state": "active", "verified": true] as [String: Any]] }
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true, "manifest_version": 6, "manifest_sha256": p.sha256,
                              "storage_manifest_version": 6, "storage_manifest_sha256": p.sha256, "tables": tables,
                              "features": ["channel_approval_v1", "atomic_batch"],
                              "read_profile": ["version": 6, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()] as [String: Any]])
            }
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let connection = ConnectionRecord(origin: try TowerOrigin("https://fixture.example"), signerNpub: TestKeys.npub, towerNpub: nil)
            let record = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(workspace, label: "Fixture")))
            let runtime = try await TypedInboxRuntime.make(boundary: WorkspaceBoundary(connection: connection, workspace: record),
                store: LocalStore(directory: directory), signer: makeIdentity(), transport: transport,
                engine: SyncEngine(), writeActivity: WorkspaceActivity(), assignment: { nil })
            let entry = try XCTUnwrap(snapshot(.installed(RoutinesSchema.storage)).pending.first)
            XCTAssertEqual(entry.kind, .agents)
            do {
                try await runtime.approveSchema(entry)
                XCTFail("the stub refuses staging")
            } catch let failure as RoutinesSchema.Failure {
                XCTAssertNotEqual(failure.code, "machines_not_ready")
            } catch {}
            XCTAssertGreaterThan(manifestWrites.lock.withLock { manifestWrites.n }, 0, "staging proceeds whatever the devices report")
            XCTAssertEqual(seen.lock.withLock { seen.deviceReads }, 0, "approval never consults the device directory")
        }
    }
}
#endif

/// What Approve shows when it did not complete. Storage 7 refusals keep their typed reason and machine names instead of "network";
/// storage 6, the Inbox and the Chief of Staff keep their existing text.
extension NStackSchemaTests {
    func testApprovalFailureTextKeepsExistingInboxAndGenericMessages() throws {
        let v3 = try XCTUnwrap(snapshot(.installed(v2)).entries.first { $0.version == 3 })
        XCTAssertEqual(NStackSchemaApprovalFailure.message(TypedInboxApprovalError("http_403"), entry: v3), TypedInboxApprovalError("http_403").errorDescription)
        XCTAssertEqual(NStackSchemaApprovalFailure.message(TypedChiefOfStaffApprovalError("http_409"), entry: v3), TypedChiefOfStaffApprovalError("http_409").errorDescription)
        XCTAssertEqual(NStackSchemaApprovalFailure.message(CancellationError(), entry: v3), "Approval was interrupted. Nothing was approved; check again.")
        XCTAssertEqual(NStackSchemaApprovalFailure.message(URLError(.notConnectedToInternet), entry: v3), "The schema could not be approved (network). Nothing was approved.")
        XCTAssertEqual(NStackSchemaApprovalFailure.message(TowerError.http(status: 403, code: "forbidden", stage: nil), entry: v3),
                       "The schema could not be approved (forbidden). Nothing was approved.")
        XCTAssertEqual(NStackSchemaApprovalFailure.code(FreshCoreError("device_request_denied")), "device_request_denied")
        XCTAssertEqual(NStackSchemaApprovalFailure.code(TowerError.http(status: 502, code: nil, stage: nil)), "http_502")
    }
}

#if os(macOS)
extension NStackSchemaTests {
    func testRoutinesV6ApprovalFailureTextIsUnchanged() throws {
        let v6 = try XCTUnwrap(snapshot(.installed(v5)).pending.first)
        XCTAssertEqual(v6.kind, .routines)
        for error: Error in [RoutinesSchema.Failure(code: "stage_mismatch"), CancellationError(), URLError(.timedOut),
                             TowerError.http(status: 409, code: "manifest_version_reused", stage: nil)] {
            XCTAssertEqual(NStackSchemaApprovalFailure.message(error, entry: v6),
                           "Routines approval unconfirmed. Check again before retrying. " + error.localizedDescription)
        }
    }

    func testAgentsV7ApprovalFailureShowsTypedReasonInsteadOfNetwork() throws {
        let v7 = try XCTUnwrap(snapshot(.installed(RoutinesSchema.storage)).pending.first)
        XCTAssertEqual(v7.kind, .agents)
        func shown(_ error: Error) -> String { NStackSchemaApprovalFailure.message(error, entry: v7) }

        // There is no machine-readiness refusal any more; a stray code is treated like any other unconfirmed storage 7 failure.
        XCTAssertFalse(shown(RoutinesSchema.Failure(code: "approval_mismatch")).contains("every enrolled machine"))

        for code in ["unreviewed_profile", "unreviewed_base"] {
            XCTAssertEqual(shown(RoutinesSchema.Failure(code: code)),
                           "This build cannot approve Agents storage 7 over the installed schema (\(code)). Nothing was approved.")
        }
        // Later failures may follow staging, so they are unconfirmed and keep their own reason.
        XCTAssertEqual(shown(RoutinesSchema.Failure(code: "approval_mismatch")),
                       "Agents storage 7 approval was not confirmed (approval_mismatch). Check the installed version before retrying.")
        let denied = TowerError.http(status: 403, code: "forbidden", stage: nil)
        XCTAssertEqual(shown(denied), "Agents storage 7 approval was not confirmed (forbidden). " + denied.errorDescription! + " Check the installed version before retrying.")
        XCTAssertEqual(shown(FreshCoreError("device_request_denied")),
                       "Agents storage 7 approval was not confirmed (device_request_denied). Check the installed version before retrying.")
        XCTAssertEqual(shown(URLError(.notConnectedToInternet)),
                       "Agents storage 7 approval was not confirmed (network). The network request failed. Check the installed version before retrying.")
        XCTAssertEqual(shown(CancellationError()), "Approval was interrupted. Nothing was approved; check again.")
    }
}
#endif
