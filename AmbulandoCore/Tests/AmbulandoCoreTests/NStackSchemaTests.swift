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

    #if os(macOS)
    private let extraVersions: [Int64] = [6]
    private let extraKinds: [NStackSchemaKind] = [.routines]
    #else
    private let extraVersions: [Int64] = []
    private let extraKinds: [NStackSchemaKind] = []
    #endif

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

    #if os(macOS)
    func testOnV5OnlyExactRoutinesSuccessorIsPending() throws {
        let s = snapshot(.installed(v5))
        XCTAssertEqual(s.pending.map(\.version), [6])
        let item = try XCTUnwrap(s.pending.first)
        XCTAssertEqual(item.summary?.addedTables.count, 14)
        XCTAssertEqual(item.summary?.preservedTables.count, 14)
        XCTAssertEqual(item.summary?.verbs, ["ambulando.routine_read": "channel.read", "ambulando.routine_write": "channel.write"])
        XCTAssertEqual(item.baseSha256, v5.sha256)
        XCTAssertTrue(snapshot(.installed(RoutinesSchema.storage)).awaiting.isEmpty)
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

    #else
    func testOnV5EverythingIsAppliedAndNothingIsPending() {
        let s = snapshot(.installed(v5))
        XCTAssertEqual(s.entries.map(\.status), [.applied, .applied, .applied, .applied])
        XCTAssertTrue(s.pending.isEmpty)
        XCTAssertTrue(s.awaiting.isEmpty)
    }

    #endif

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
        let path = "/api/v5/workspaces/\(TypedChiefOfStaffLiveShapeTests.ws)/apps/\(TypedChiefOfStaffLiveShapeTests.app)"
        let identity = try await makeIdentity()
        let prior = try XCTUnwrap(cos.profiles.last)
        let candidate = try XCTUnwrap(RoutinesSchema.profile)
        for mode in ["success", "changedBase", "collision", "wrongDigest", "wrongApproval", "badReadback"] {
            let transport = StubTransport { request in
                let signature = try decodeAuthorization(request)
                if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
                if let data = request.httpBody {
                    XCTAssertTrue(signature.tags.contains(["payload", SHA256Hex.of(data)]))
                    let body = try CoreJSON.parse(data)
                    if request.httpMethod == "PUT" {
                        XCTAssertEqual(request.url?.path, path + "/manifest")
                        XCTAssertEqual(body, TypedInboxApproval.stageBody(candidate))
                        if mode == "collision" { return (409, ["code": "manifest_version_reused"]) }
                        return (200, ["manifest_version": 6, "checksum": mode == "wrongDigest" ? "other" : candidate.sha256, "approved": false])
                    }
                    XCTAssertEqual(request.url?.path, path + "/manifest/approve")
                    XCTAssertEqual(body, .object(["manifest_version": .integer(6), "manifest_sha256": .string(candidate.sha256)]))
                    return (200, ["manifest_version": 6, "checksum": mode == "wrongApproval" ? "other" : candidate.sha256, "approved": true])
                }
                XCTAssertEqual(request.url?.path, path + "/capabilities")
                let read = try XCTUnwrap(request.value(forHTTPHeaderField: AppDataTransport.profileHeader))
                let p = read == "5" ? prior : candidate
                let tables: [[String: Any]] = p.manifest["tables"]!.fields!.keys.map {
                    ["name": $0, "binding": ["state": "active", "verified": true]]
                }
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": read,
                              "manifest_sha256": p.sha256, "storage_manifest_version": read,
                              "storage_manifest_sha256": mode == "changedBase" ? "other" : p.sha256,
                              "ready": !(mode == "badReadback" && read == "6"), "tables": tables,
                              "read_profile": ["version": read, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()]])
            }
            let client = TowerClient(origin: try TowerOrigin("https://nstack.example"), transport: transport,
                                     signer: identity, typedManifestBase: path)
            do {
                try await RoutinesSchema.approve(client: client, path: path, prior: prior)
                XCTAssertEqual(mode, "success")
            } catch is RoutinesSchema.Failure { XCTAssertNotEqual(mode, "success") }
            let count = ["changedBase": 1, "collision": 2, "wrongDigest": 2, "wrongApproval": 4][mode] ?? 5
            let schemaRequests = transport.recorded.filter { $0.url?.lastPathComponent != "sync-encryption" }
            XCTAssertEqual(schemaRequests.compactMap(\.httpMethod), Array(["GET", "PUT", "GET", "POST", "GET"].prefix(count)), mode)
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
