import Foundation
import XCTest
@testable import AmbulandoCore

/// Serializer and routing parity with the reference JS implementation (`ambulando/sol src/app-data`, beb2527).
/// `Fixtures/app-data-parity-v2.json` is its output for fixed rows, requests, plans and capability answers
/// (`Fixtures/generate-app-data-parity-v2.mjs` regenerates it); `app-data-release-v5.2.json` is the approved release manifest
/// artefact (tower 76e9762, checksum 2aa33c75…). Both are replayed here byte-for-byte via canonical JSON.
final class AppDataParityTests: XCTestCase {
    nonisolated(unsafe) static let fixtures: [String: Any] = load("app-data-parity-v2.json")
    nonisolated(unsafe) static let releaseManifest: [String: Any] = load("app-data-release-v5.2.json")

    static func load(_ name: String) -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    func canonical(_ value: Any) -> String { AppDataCodec.canonicalJSON(value) }
    func context() throws -> AppDataContext { try AppDataContext(workspaceId: Self.fixtures["workspace"] as! String, appNpub: Self.fixtures["app"] as! String) }

    func testTypedToGenericMatchesReferenceKeysAndData() throws {
        let cases = Self.fixtures["codec"] as! [[String: Any]]
        XCTAssertEqual(cases.count, 3)
        for c in cases {
            let family = AppDataFamily(rawValue: c["family"] as! String)!
            let (key, data) = try AppDataCodec.toGeneric(family, c["typed"] as! [String: Any])
            XCTAssertEqual(key, c["key"] as? String)
            XCTAssertEqual(canonical(data), canonical(c["data"]!))
        }
    }

    func testGenericToTypedMatchesReferenceProjection() throws {
        for c in Self.fixtures["codec"] as! [[String: Any]] {
            let back = try AppDataCodec.toTyped(AppDataFamily(rawValue: c["family"] as! String)!, c["stored"] as! [String: Any])
            XCTAssertEqual(canonical(back), canonical(c["back"]!))
        }
    }

    func testDerivedIdsMatchReference() {
        for d in Self.fixtures["derived"] as! [[String: Any]] {
            let parts = d["parts"] as! [Any]
            XCTAssertEqual(AppDataCodec.derivedRowId(parts[0] as! String, Array(parts.dropFirst())), d["id"] as? String, "\(parts)")
        }
    }

    func testMutationReadQuerySyncBatchAndCapabilityRequestsMatchReferenceBytes() throws {
        let ctx = try context()
        for r in Self.fixtures["requests"] as! [[String: Any]] {
            let input = r["input"] as! [String: Any], expected = r["request"] as! [String: Any], name = r["name"] as! String
            let op: AppDataTransport.Operation
            switch input["op"] as! String {
            case "insert": op = .insert(data: input["data"] as! [String: Any])
            case "update": op = .update(data: input["data"] as! [String: Any], expectedRowVersion: String(describing: input["expectedRowVersion"]!))
            default: op = .delete(expectedRowVersion: String(describing: input["expectedRowVersion"]!))
            }
            let built = try AppDataTransport.mutation(ctx, family: .resourceViewState, key: input["key"] as! String, mutationId: input["mutationId"] as! String, op)
            XCTAssertEqual(built.method, expected["method"] as? String, name)
            XCTAssertEqual(built.path, expected["path"] as? String, name)
            XCTAssertEqual(canonical(built.object!), canonical(expected["body"]!), name)
        }
        let queries = Self.fixtures["queries"] as! [[String: Any]]
        let q1 = try AppDataTransport.query(ctx, .resourceViewState, where: [.init("resource_type", .eq, "task"), .init("resource_id", .eq, "00000000-0000-4000-8000-000000000040")], limit: 5)
        XCTAssertEqual(q1.path, (queries[0]["request"] as! [String: Any])["path"] as? String)
        XCTAssertEqual(canonical(q1.object!), canonical((queries[0]["request"] as! [String: Any])["body"]!))
        let q2 = try AppDataTransport.query(ctx, .resourceViewState)
        XCTAssertEqual(q2.path, (queries[1]["request"] as! [String: Any])["path"] as? String)
        XCTAssertEqual(canonical(q2.object!), canonical((queries[1]["request"] as! [String: Any])["body"]!))
        let syncs = Self.fixtures["sync"] as! [[String: Any]]
        XCTAssertEqual(canonical(try AppDataTransport.sync(ctx, cursor: "c", limit: 50).object!), canonical(syncs[0]["body"]!))
        XCTAssertEqual(canonical(try AppDataTransport.sync(ctx).object!), canonical(syncs[1]["body"]!))
        XCTAssertEqual(try AppDataTransport.sync(ctx).path, syncs[1]["path"] as? String)
        let read = Self.fixtures["read"] as! [String: Any]
        let built = try AppDataTransport.read(ctx, .resourceViewState, key: "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(built.method, read["method"] as? String); XCTAssertEqual(built.path, read["path"] as? String); XCTAssertNil(built.body)
        let caps = Self.fixtures["capabilitiesRequest"] as! [String: Any], capsBuilt = AppDataTransport.capabilities(ctx)
        XCTAssertEqual(capsBuilt.method, "GET"); XCTAssertEqual(capsBuilt.method, caps["method"] as? String)
        XCTAssertEqual(capsBuilt.path, caps["path"] as? String); XCTAssertNil(capsBuilt.body, "a read-only status request carries no body")
        let batch = Self.fixtures["batch"] as! [String: Any]
        let ops = (batch["ops"] as! [[String: Any]]).map { op -> AppDataTransport.BatchOp in
            let data = op["data"] as! [String: Any], key = op["key"] as! String
            return AppDataTransport.BatchOp(op["op"] as? String == "insert"
                ? AppDataPlan(op: .insert, family: .resourceViewState, key: key, mutationId: "x", expectedRowVersion: "0", data: data)
                : AppDataPlan(op: .update, family: .resourceViewState, key: key, mutationId: "x", expectedRowVersion: String(describing: op["expectedRowVersion"]!), data: data))
        }
        let batched = try AppDataTransport.batch(ctx, mutationId: "batch-1", ops: ops)
        XCTAssertEqual(batched.path, (batch["request"] as! [String: Any])["path"] as? String)
        XCTAssertEqual(canonical(batched.object!), canonical((batch["request"] as! [String: Any])["body"]!))
    }

    /// The reference plans (monotonic watermark, actor-keyed ids) are reproduced by `AppDataPlanner`.
    func testPlannerMatchesReferencePlans() throws {
        let plans = Dictionary(uniqueKeysWithValues: (Self.fixtures["plans"] as! [[String: Any]]).map { ($0["name"] as! String, $0) })
        XCTAssertEqual(plans.count, 4)
        let task = "00000000-0000-4000-8000-000000000040", scope = "00000000-0000-4000-8000-000000000030", channel = "00000000-0000-4000-8000-000000000021"
        func same(_ plan: AppDataPlan?, _ name: String) {
            let expected = plans[name]!["plan"] as! [String: Any]
            guard let plan else { XCTAssertEqual(expected["op"] as? String, "noop", name); return }
            XCTAssertEqual(plan.opName, expected["op"] as? String, name)
            XCTAssertEqual(plan.key, expected["key"] as? String, name)
            XCTAssertEqual(plan.mutationId, expected["mutationId"] as? String, name)
            XCTAssertEqual(canonical(plan.data ?? [:]), canonical(expected["data"] ?? [:]), name)
            if let v = expected["expectedRowVersion"] { XCTAssertEqual(plan.expectedRowVersion, String(describing: v), name) }
        }
        same(try AppDataPlanner.viewAdvance(existing: nil, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "17", mutationId: "m4"), "view-new")
        let view = AppDataPlanner.ExistingView(id: "00000000-0000-4000-8000-000000000008", rowVersion: 4, viewed: "17")
        same(try AppDataPlanner.viewAdvance(existing: view, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "12", mutationId: "m5"), "view-behind")
        same(try AppDataPlanner.viewAdvance(existing: view, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "17", mutationId: "m5b"), "view-equal")
        same(try AppDataPlanner.viewAdvance(existing: view, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "20", mutationId: "m6"), "view-advance")
    }

    /// Every capability answer the reference classifies, with and without a previous generic decision, routes identically here.
    func testCapabilityRoutingMatchesReferenceForEveryAnswer() throws {
        let cases = Self.fixtures["capabilities"] as! [[String: Any]]
        XCTAssertEqual(cases.count, 32)
        for c in cases {
            let name = "\(c["name"]!) everGeneric=\(c["everGeneric"]!)"
            let status = AppDataCapabilityStatus.parse(status: c["status"] as! Int, body: try JSONSerialization.data(withJSONObject: c["body"]!))
            let decision = AppDataDecision.decide(status, family: .resourceViewState, everGeneric: c["everGeneric"] as! Bool)
            // The reference's `blocked` is this client's `suspended`: held, never typed.
            let expected = ["generic": AppDataRoute.generic, "typed": .typed, "blocked": .suspended][c["route"] as! String]!
            XCTAssertEqual(decision.route, expected, name)
            if ["ready", "not_installed", "not_installed_after_generic", "manifest_mismatch", "not_ready", "unavailable"].contains(c["reason"] as! String) {
                XCTAssertEqual(decision.reason, c["reason"] as? String, name)
            }
        }
    }

    func testFamiliesOutsideTheReleaseStayTypedWhateverTheServerSays() throws {
        for held in Self.fixtures["held"] as! [[String: Any]] {
            XCTAssertEqual(held["route"] as? String, "typed"); XCTAssertEqual(held["reason"] as? String, "family_not_activated")
            XCTAssertNil(AppDataFamily(rawValue: held["family"] as! String), "no generic code path exists for \(held["family"]!)")
        }
        XCTAssertEqual(AppDataFamily.allCases, [.resourceViewState, .fileResourceViewState])
        XCTAssertEqual(AppDataRelease.families, [.resourceViewState, .fileResourceViewState])
    }
}

/// The Swift declaration is the approved release manifest's table, columns, indexes and bounds; any drift fails here.
final class AppDataSchemaTests: XCTestCase {
    func testDeclarationMatchesEveryApprovedReleaseManifestArtefact() throws {
        for (profile, file) in [(AppDataProfile.v52, "app-data-release-v5.2.json"), (.v53, "app-data-release-v5.3.json")] {
            let manifestArtefact = AppDataParityTests.load(file)
            XCTAssertEqual(manifestArtefact["kind"] as? String, "release", file)
            XCTAssertEqual(manifestArtefact["checksum"] as? String, profile.manifestSha256, file)
            XCTAssertEqual(String(describing: manifestArtefact["manifest_version"]!), profile.manifestVersion, file)
            XCTAssertEqual((manifestArtefact["contract"] as! [String: Any])["id"] as? String, AppDataRelease.contract)
            XCTAssertEqual((manifestArtefact["contract"] as! [String: Any])["source"] as? String, "76e9762")
            let manifest = manifestArtefact["manifest"] as! [String: Any]
            XCTAssertEqual(manifest["app_slug"] as? String, AppDataRelease.appSlug)
            XCTAssertTrue((manifest["verbs"] as! [String: Any]).isEmpty)
            if profile == .v53 { XCTAssertEqual(manifest["legacy_read_version"] as? Int, 1, "release 2 declares release 1 as its legacy read profile") }
            let families = manifestArtefact["families"] as! [[String: Any]]
            XCTAssertEqual(families.map { $0["family"] as! String }, [AppDataFamily.resourceViewState.rawValue], "the activated family list names only the legacy family; the partition is app-owned")
            let tables = manifest["tables"] as! [String: [String: Any]]
            XCTAssertEqual(Set(tables.keys), Set(profile.families.map(\.table)), file)
            for family in profile.families {
                let declared = tables[family.table]!
                XCTAssertEqual(declared["profile"] as? String, "MR")
                XCTAssertEqual(declared["key_scope"] as? String, "actor", family.rawValue)
                XCTAssertEqual((declared["policy"] as! [String: Any])["mode"] as? String, "owner_only")
                XCTAssertEqual(family.indexes, declared["indexes"] as! [[String]], family.rawValue)
                XCTAssertEqual(declared["unique"] as! [[String]], [["created_by_actor_id", "resource_type", "resource_id"]])
                let columns = (declared["columns"] as! [String: [String: Any]]).filter { $0.key != "id" }
                let mineAll = family.columns(for: profile)
                XCTAssertEqual(Set(columns.keys), Set(mineAll.keys), "\(file) \(family.rawValue)")
                for (name, def) in columns {
                    let mine = mineAll[name]!
                    XCTAssertEqual(mine.kind.rawValue, def["type"] as? String, "\(family.rawValue).\(name)")
                    XCTAssertEqual(mine.nullable, def["nullable"] as? Bool ?? false, "\(family.rawValue).\(name) nullable")
                    XCTAssertEqual(mine.immutable, def["immutable"] as? Bool ?? false, "\(family.rawValue).\(name) immutable")
                    XCTAssertEqual(mine.enumValues, def["enum"] as? [String], "\(family.rawValue).\(name) enum")
                    XCTAssertEqual(mine.maxLen, def["max_len"] as? Int, "\(family.rawValue).\(name) max_len")
                    XCTAssertEqual(mine.hasDefault, def["default"] != nil, "\(family.rawValue).\(name) default")
                }
                XCTAssertEqual((columns["viewed_activity_version"]!)["monotonic"] as? String, "increase")
            }
        }
        XCTAssertEqual(AppDataFamily.resourceViewState.columns(for: .v53)["resource_type"]?.enumValues, ["thread", "task", "document"], "the legacy enum never gains file")
        XCTAssertEqual(AppDataFamily.fileResourceViewState.columns(for: .v53)["resource_type"]?.enumValues, ["file"])
        XCTAssertTrue(AppDataFamily.fileResourceViewState.columns(for: .v52).isEmpty)
    }

    func testRejectsUnknownImmutableNullAndOutOfRangeValues() throws {
        let ctx = try AppDataContext(workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: TestKeys.npub)
        let key = "00000000-0000-4000-8000-000000000001"
        func update(_ data: [String: Any]) throws { _ = try AppDataTransport.mutation(ctx, family: .resourceViewState, key: key, mutationId: "m", .update(data: data, expectedRowVersion: "1")) }
        XCTAssertThrowsError(try update(["bogus": 1]))
        XCTAssertThrowsError(try update(["resource_id": key]), "immutable")
        XCTAssertThrowsError(try update(["resource_type": "task"]), "immutable")
        XCTAssertThrowsError(try update(["scope_id": NSNull()]), "null in non-null column")
        XCTAssertThrowsError(try update(["viewed_activity_version": 5]), "bigint travels as a decimal string")
        XCTAssertThrowsError(try update(["viewed_activity_version": "9223372036854775808"]), "beyond int64")
        XCTAssertThrowsError(try update(["viewed_activity_version": "007"]), "no leading zeros")
        XCTAssertThrowsError(try update([:]))
        XCTAssertNoThrow(try update(["viewed_activity_version": "9223372036854775807"]))
        XCTAssertThrowsError(try AppDataTransport.mutation(ctx, family: .resourceViewState, key: key, mutationId: "has space", .delete(expectedRowVersion: "1")))
        XCTAssertThrowsError(try AppDataTransport.mutation(ctx, family: .resourceViewState, key: key, mutationId: "m", .delete(expectedRowVersion: "0")))
        // Only the released resource types can be expressed.
        XCTAssertThrowsError(try AppDataCodec.validateRow(.resourceViewState, ["resource_type": "channel", "resource_id": key, "scope_id": key, "channel_id": key, "viewed_activity_version": "1"]))
    }

    func testQueryRefusesUnindexedAndUnorderableShapes() throws {
        let ctx = try AppDataContext(workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: TestKeys.npub)
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .resourceViewState, where: [.init("viewed_activity_version", .eq, "1")]))
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .resourceViewState, orderBy: "scope_id"), "no index to order by")
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .resourceViewState, limit: 201))
        XCTAssertNoThrow(try AppDataTransport.query(ctx, .resourceViewState, where: [.init("resource_type", .eq, "task"), .init("resource_id", .eq, "00000000-0000-4000-8000-000000000040")], orderBy: "id"))
    }

    func testBigintWatermarkStaysExactAndRowVersionsMustBeSafeIntegers() throws {
        let typed = try AppDataCodec.toTyped(.resourceViewState, ["id": "00000000-0000-4000-8000-000000000001", "workspace_id": "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", "row_version": "4",
            "created_at": "x", "updated_at": "y", "created_by_actor_id": "a942733d-a8b4-44d2-b18f-6a1ef8c1f4d9", "resource_type": "task", "resource_id": "00000000-0000-4000-8000-000000000040",
            "scope_id": "00000000-0000-4000-8000-000000000030", "channel_id": "00000000-0000-4000-8000-000000000021", "viewed_activity_version": "9223372036854775806"])
        XCTAssertEqual(typed["viewed_activity_version"] as? String, "9223372036854775806")
        XCTAssertThrowsError(try AppDataCodec.versionToNumber("9007199254740993"))
        XCTAssertThrowsError(try AppDataCodec.versionToNumber("0"))
        XCTAssertThrowsError(try AppDataCodec.toGeneric(.resourceViewState, ["resource_type": "task", "resource_id": "00000000-0000-4000-8000-000000000040", "scope_id": "00000000-0000-4000-8000-000000000030",
            "channel_id": "00000000-0000-4000-8000-000000000021", "viewed_activity_version": Double(1 << 60)]))
    }
}
