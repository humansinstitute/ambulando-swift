import Foundation
import XCTest
@testable import AmbulandoCore

/// Serializer parity with the reference JS implementation (`ambulando/sol src/app-data`, working tree on top of 7b3362d).
/// `Fixtures/app-data-parity-v1.json` is its output for fixed typed rows; `app-data-manifest-v5.1.json` is the released
/// stage-1 manifest artefact (checksum 5571898c…). Both are replayed here byte-for-byte via canonical JSON.
final class AppDataParityTests: XCTestCase {
    nonisolated(unsafe) static let fixtures: [String: Any] = load("app-data-parity-v1.json")
    nonisolated(unsafe) static let manifest: [String: Any] = load("app-data-manifest-v5.1.json")

    static func load(_ name: String) -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    func canonical(_ value: Any) -> String { AppDataCodec.canonicalJSON(value) }

    func testTypedToGenericMatchesReferenceKeysAndData() throws {
        let cases = Self.fixtures["codec"] as! [[String: Any]]
        XCTAssertEqual(cases.count, 10)
        for c in cases {
            let family = AppDataFamily(rawValue: c["family"] as! String)!
            let (key, data) = try AppDataCodec.toGeneric(family, c["typed"] as! [String: Any])
            XCTAssertEqual(key, c["key"] as? String, family.rawValue)
            XCTAssertEqual(canonical(data), canonical(c["data"]!), family.rawValue)
        }
    }

    func testGenericToTypedMatchesReferenceProjection() throws {
        for c in Self.fixtures["codec"] as! [[String: Any]] {
            let family = AppDataFamily(rawValue: c["family"] as! String)!
            let back = try AppDataCodec.toTyped(family, c["stored"] as! [String: Any])
            XCTAssertEqual(canonical(back), canonical(c["back"]!), family.rawValue)
        }
    }

    func testDerivedIdsMatchReferenceIncludingEscapedAndNonASCIIParts() {
        for d in Self.fixtures["derived"] as! [[String: Any]] {
            let parts = d["parts"] as! [Any]
            XCTAssertEqual(AppDataCodec.derivedRowId(parts[0] as! String, Array(parts.dropFirst())), d["id"] as? String, "\(parts)")
        }
    }

    func testFeedSourceNormalisationAndDigestMatchReference() throws {
        for f in Self.fixtures["feedSources"] as! [[String: Any]] {
            let normalized = try AppDataCodec.normalizeFeedSource(f["source"]!)
            XCTAssertEqual(canonical(normalized), canonical(f["normalized"]!))
            XCTAssertEqual(AppDataCodec.sourceKeyDigest(normalized), f["digest"] as? String)
        }
    }

    func testMutationQueryAndSyncRequestsMatchReferenceBytes() throws {
        let ctx = try AppDataContext(workspaceId: Self.fixtures["workspace"] as! String, appNpub: Self.fixtures["app"] as! String)
        let requests = Self.fixtures["requests"] as! [[String: Any]]
        for r in requests {
            let input = r["input"] as! [String: Any], expected = r["request"] as! [String: Any]
            let family = AppDataFamily(rawValue: input["family"] as! String)!
            let op: AppDataTransport.Operation
            switch input["op"] as! String {
            case "insert": op = .insert(data: input["data"] as! [String: Any])
            case "update": op = .update(data: input["data"] as! [String: Any], expectedRowVersion: String(describing: input["expectedRowVersion"]!))
            default: op = .delete(expectedRowVersion: String(describing: input["expectedRowVersion"]!))
            }
            let built = try AppDataTransport.mutation(ctx, family: family, key: input["key"] as! String, mutationId: input["mutationId"] as! String, op)
            XCTAssertEqual(built.method, expected["method"] as? String, (r["name"] as? String) ?? "")
            XCTAssertEqual(built.path, expected["path"] as? String)
            XCTAssertEqual(canonical(built.object!), canonical(expected["body"]!), (r["name"] as? String) ?? "")
        }
        let queries = Self.fixtures["queries"] as! [[String: Any]]
        let q1 = try AppDataTransport.query(ctx, .personalPin, where: [.init("resource_type", .eq, "task"), .init("resource_id", .eq, "00000000-0000-4000-8000-000000000040")], limit: 5)
        XCTAssertEqual(canonical(q1.object!), canonical((queries[0]["request"] as! [String: Any])["body"]!))
        let q2 = try AppDataTransport.query(ctx, .personalPin)
        XCTAssertEqual(q2.path, (queries[1]["request"] as! [String: Any])["path"] as? String)
        XCTAssertEqual(canonical(q2.object!), canonical((queries[1]["request"] as! [String: Any])["body"]!))
        let syncs = Self.fixtures["sync"] as! [[String: Any]]
        XCTAssertEqual(canonical(try AppDataTransport.sync(ctx, cursor: "c", limit: 50).object!), canonical(syncs[0]["body"]!))
        XCTAssertEqual(canonical(try AppDataTransport.sync(ctx).object!), canonical(syncs[1]["body"]!))
        XCTAssertEqual(try AppDataTransport.sync(ctx).path, syncs[1]["path"] as? String)
    }

    /// The reference plans (CAS rules, monotonic watermarks, actor-keyed ids) are reproduced by `AppDataPlanner`.
    func testPlannerMatchesReferencePlans() throws {
        let plans = Dictionary(uniqueKeysWithValues: (Self.fixtures["plans"] as! [[String: Any]]).map { ($0["name"] as! String, $0) })
        let task = "00000000-0000-4000-8000-000000000040"
        func same(_ plan: AppDataPlan?, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let expected = plans[name]!["plan"] as! [String: Any]
            guard let plan else { XCTAssertEqual(expected["op"] as? String, "noop", name, file: file, line: line); return }
            XCTAssertEqual(plan.opName, expected["op"] as? String, name, file: file, line: line)
            XCTAssertEqual(plan.key, expected["key"] as? String, name, file: file, line: line)
            XCTAssertEqual(plan.mutationId, expected["mutationId"] as? String, name, file: file, line: line)
            XCTAssertEqual(canonical(plan.data ?? [:]), canonical(expected["data"] ?? [:]), name, file: file, line: line)
            if let v = expected["expectedRowVersion"] { XCTAssertEqual(plan.expectedRowVersion, String(describing: v), name, file: file, line: line) }
        }
        same(try AppDataPlanner.pin(existing: nil, type: "task", resourceId: task, pinned: true, pinnedAt: "2026-10-05T00:00:00+00:00", mutationId: "m1"), "pin-new")
        let existing = AppDataPlanner.ExistingPin(id: "00000000-0000-4000-8000-000000000003", rowVersion: 1, pinned: true, channelId: nil, scopeId: nil, rootRecordId: nil)
        same(try AppDataPlanner.pin(existing: existing, type: "task", resourceId: task, pinned: false, pinnedAt: nil, mutationId: "m2"), "unpin")
        var unpinned = existing; unpinned.pinned = false
        same(try AppDataPlanner.pin(existing: unpinned, type: "task", resourceId: task, pinned: true, pinnedAt: "2026-11-05T00:00:00+00:00", mutationId: "m3"), "repin")
        let scope = "00000000-0000-4000-8000-000000000030", channel = "00000000-0000-4000-8000-000000000021"
        same(try AppDataPlanner.viewAdvance(existing: nil, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "17", mutationId: "m4"), "view-new")
        let view = AppDataPlanner.ExistingView(id: "00000000-0000-4000-8000-000000000008", rowVersion: 4, viewed: "17")
        same(try AppDataPlanner.viewAdvance(existing: view, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "12", mutationId: "m5"), "view-behind")
        same(try AppDataPlanner.viewAdvance(existing: view, type: "task", resourceId: task, scopeId: scope, channelId: channel, activityVersion: "20", mutationId: "m6"), "view-advance")
        same(try AppDataPlanner.scopeOrder(existing: nil, scopeIds: ["00000000-0000-4000-8000-000000000031", scope], mutationId: "m7"), "order-new")
        same(try AppDataPlanner.scopeOrder(existing: .init(id: "00000000-0000-4000-8000-000000000009", rowVersion: 2), scopeIds: [scope], mutationId: "m8"), "order-update")
    }
}

/// The Swift declarations are the manifest's columns, indexes and bounds; any drift fails here.
final class AppDataSchemaTests: XCTestCase {
    func testDeclarationsMatchReleasedManifestArtefact() throws {
        let manifest = AppDataParityTests.manifest["manifest"] as! [String: Any]
        let tables = manifest["tables"] as! [String: [String: Any]]
        XCTAssertEqual(Set(tables.keys), Set(AppDataFamily.allCases.map(\.table)))
        for family in AppDataFamily.allCases {
            let declared = tables[family.table]!
            XCTAssertEqual(declared["key_scope"] as? String, "actor", family.rawValue)
            XCTAssertEqual((declared["policy"] as! [String: Any])["mode"] as? String, "owner_only")
            XCTAssertEqual(family.indexes, declared["indexes"] as! [[String]], family.rawValue)
            let columns = (declared["columns"] as! [String: [String: Any]]).filter { $0.key != "id" }
            XCTAssertEqual(Set(columns.keys), Set(family.columns.keys), family.rawValue)
            for (name, def) in columns {
                let mine = family.columns[name]!
                XCTAssertEqual(mine.kind.rawValue, def["type"] as? String, "\(family.rawValue).\(name)")
                XCTAssertEqual(mine.nullable, def["nullable"] as? Bool ?? false, "\(family.rawValue).\(name) nullable")
                XCTAssertEqual(mine.immutable, def["immutable"] as? Bool ?? false, "\(family.rawValue).\(name) immutable")
                XCTAssertEqual(mine.enumValues, def["enum"] as? [String], "\(family.rawValue).\(name) enum")
                XCTAssertEqual(mine.maxLen, def["max_len"] as? Int, "\(family.rawValue).\(name) max_len")
                XCTAssertEqual(mine.hasDefault, def["default"] != nil, "\(family.rawValue).\(name) default")
            }
        }
        XCTAssertEqual(AppDataParityTests.manifest["checksum"] as? String, "5571898cfd7702a28d141b05bc02e5a0fdf07e7d5797ea2767b42f7b94e23e65")
    }

    func testRejectsUnknownImmutableNullAndOutOfRangeValues() throws {
        let ctx = try AppDataContext(workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: TestKeys.npub)
        let key = "00000000-0000-4000-8000-000000000001"
        func update(_ data: [String: Any]) throws { _ = try AppDataTransport.mutation(ctx, family: .personalPin, key: key, mutationId: "m", .update(data: data, expectedRowVersion: "1")) }
        XCTAssertThrowsError(try update(["bogus": 1]))
        XCTAssertThrowsError(try update(["resource_id": key]), "immutable")
        XCTAssertThrowsError(try update(["pinned": NSNull()]), "null in non-null column")
        XCTAssertThrowsError(try update(["order_position": 2_147_483_648]))
        XCTAssertThrowsError(try update(["pinned": 1]), "number is not bool")
        XCTAssertThrowsError(try update([:]))
        XCTAssertNoThrow(try update(["pinned": false]))
        XCTAssertThrowsError(try AppDataTransport.mutation(ctx, family: .personalPin, key: key, mutationId: "has space", .delete(expectedRowVersion: "1")))
        XCTAssertThrowsError(try AppDataTransport.mutation(ctx, family: .personalPin, key: key, mutationId: "m", .delete(expectedRowVersion: "0")))
        // A file pin cannot be expressed under the released pin enum.
        XCTAssertThrowsError(try AppDataCodec.validateRow(.personalPin, ["resource_type": "file", "resource_id": key, "thread_id": NSNull(), "channel_id": NSNull(), "scope_id": NSNull(),
                                                                          "root_record_id": NSNull(), "pinned": true, "pinned_at": NSNull(), "order_position": NSNull()]))
    }

    func testQueryRefusesUnindexedAndUnorderableShapes() throws {
        let ctx = try AppDataContext(workspaceId: "2e5caefd-dd65-45d2-b747-ee874e8e5fc9", appNpub: TestKeys.npub)
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .personalPin, where: [.init("order_position", .eq, 1)]))
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .personalPin, orderBy: "order_position"))
        XCTAssertThrowsError(try AppDataTransport.query(ctx, .personalPin, limit: 201))
        XCTAssertNoThrow(try AppDataTransport.query(ctx, .personalPin, where: [.init("pinned", .eq, true)], orderBy: "id"))
        XCTAssertNoThrow(try AppDataTransport.query(ctx, .feedItemState, where: [.init("subscription_id", .eq, "00000000-0000-4000-8000-000000000050")]))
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
