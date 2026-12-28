import Foundation
import XCTest
@testable import AmbulandoCore

/// End-to-end Fresh-Core Personal Inbox engine tests against an in-process synthetic generic `/api/v5` NStack server
/// plus real SQLite `LocalStore` and real Schnorr signing (`IdentityService`).
final class CorePersonalInboxEngineTests: XCTestCase {
    private let workspaceId = "00000000-0000-4000-8000-000000000001"
    private let humanActorId = "00000000-0000-4000-8000-000000000010"
    private let cosActorId = "00000000-0000-4000-8000-000000000020"
    private let cos2ActorId = "00000000-0000-4000-8000-000000000021"
    private let intruderActorId = "00000000-0000-4000-8000-000000000030"
    private let strategyScopeId = "00000000-0000-4000-8000-000000000040"
    private let strategyChannelId = "00000000-0000-4000-8000-000000000041"

    private let serviceNpub = NostrKeys.npub(publicKeyHex: String(repeating: "22", count: 32))!
    private let cosNpub = NostrKeys.npub(publicKeyHex: String(repeating: "44", count: 32))!
    private let cos2Npub = NostrKeys.npub(publicKeyHex: String(repeating: "45", count: 32))!
    private let intruderNpub = NostrKeys.npub(publicKeyHex: String(repeating: "55", count: 32))!

    private final class SyntheticGenericServer: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        let workspaceId: String
        let appNpub: String
        let serviceNpub: String
        let humanActorId: String
        let humanNpub: String
        let cosActorId: String
        let cosNpub: String
        let cos2ActorId: String
        let cos2Npub: String
        let intruderActorId: String
        let intruderNpub: String
        let schema: CoreApplicationSchema

        var rows: [String: CoreJSON] = [:] // "\(table):\(id)" -> row
        var resources: [String: CoreJSON] = [:]
        var grantsByResource: [String: [CoreJSON]] = [:]
        var transactions: [CoreJSON] = []
        var receipts: [String: (encoded: String, receipt: CoreJSON)] = [:]
        var accessRevision = "0"
        var memberPrivateChildReady = true
        var failRowStatusByKey: [String: Int] = [:]
        var loseNextTxResponse = false
        var forceRowConflictOnNextTx = false
        var denyDestinationTx = false
        /// Every request fails as a dropped connection (a transient outage).
        var offline = false
        var installationHashOverride: String?
        /// Journal order for the generic `/sync` endpoint the real `CoreApplicationRuntime` reads.
        var sequence = 0
        var rowSequence: [String: Int] = [:]
        var syncRequests = 0

        init(
            workspaceId: String,
            schema: CoreApplicationSchema,
            serviceNpub: String,
            humanActorId: String,
            humanNpub: String,
            cosActorId: String,
            cosNpub: String,
            cos2ActorId: String,
            cos2Npub: String,
            intruderActorId: String,
            intruderNpub: String,
            strategyScopeId: String,
            strategyChannelId: String
        ) {
            self.workspaceId = workspaceId
            self.appNpub = schema.appNpub
            self.serviceNpub = serviceNpub
            self.humanActorId = humanActorId
            self.humanNpub = humanNpub
            self.cosActorId = cosActorId
            self.cosNpub = cosNpub
            self.cos2ActorId = cos2ActorId
            self.cos2Npub = cos2Npub
            self.intruderActorId = intruderActorId
            self.intruderNpub = intruderNpub
            self.schema = schema

            seedRow(table: "scopes", id: strategyScopeId, containerId: strategyScopeId, createdByActorId: humanActorId, data: [
                "name": .string("Strategy"), "kind": .string("project"),
            ])
            seedRow(table: "channels", id: strategyChannelId, containerId: strategyChannelId, createdByActorId: humanActorId, data: [
                "name": .string("strategy"), "kind": .string("channel"),
            ])
            resources[strategyChannelId] = .object([
                "id": .string(strategyChannelId),
                "parent_resource_id": .string(strategyScopeId),
                "revision": .string("1"),
                "effective_permissions": .object(["read": .bool(true), "write": .bool(true), "manage": .bool(true)]),
            ])
        }

        func seedRow(
            table: String,
            id: String,
            containerId: String,
            createdByActorId: String,
            data: [String: CoreJSON],
            rowVersion: String = "1"
        ) {
            lock.withLock {
                var merged = data
                merged["id"] = .string(id)
                merged["workspace_id"] = .string(workspaceId)
                merged["container_id"] = .string(containerId)
                merged["row_version"] = .string(rowVersion)
                merged["created_by_actor_id"] = .string(createdByActorId)
                merged["updated_by_actor_id"] = .string(createdByActorId)
                merged["created_at"] = .string("2026-12-01T09:00:00Z")
                merged["updated_at"] = .string("2026-12-01T09:00:00Z")
                merged["deleted_at"] = .null
                rows["\(table):\(id)"] = .object(merged)
                sequence += 1; rowSequence["\(table):\(id)"] = sequence
            }
        }

        func setRow(_ table: String, _ id: String, _ row: CoreJSON) {
            lock.withLock { rows["\(table):\(id)"] = row; sequence += 1; rowSequence["\(table):\(id)"] = sequence }
        }

        func setGrants(_ resourceId: String, _ grants: [CoreJSON]) { lock.withLock { grantsByResource[resourceId] = grants } }

        func seedResource(_ id: String, parent: String?, owner: String, inherit: [CoreJSON] = [], allowMemberPrivateChildren: Bool = false) {
            lock.withLock {
                resources[id] = .object([
                    "id": .string(id), "parent_resource_id": parent.map(CoreJSON.string) ?? .null, "inherit_permissions": .array(inherit),
                    "allow_member_private_children": .bool(allowMemberPrivateChildren), "owner_actor_id": .string(owner), "revision": .string("1"),
                    "effective_permissions": .object(["read": .bool(true), "write": .bool(true), "manage": .bool(true)]),
                ])
            }
        }

        /// Generic installation, capability, manifest and journal routes for the actual `CoreApplicationRuntime.catchUp`.
        func catchUpRoute(_ path: String, _ body: CoreJSON?) throws -> CoreJSON? {
            let appBase = "/api/v5/workspaces/\(workspaceId)/apps/\(appNpub)"
            switch path {
            case "/api/v5/workspaces/\(workspaceId)":
                let identity = CoreJSON.array(["nstack-workspace-v1", serviceNpub, humanNpub, workspaceId].map(CoreJSON.string))
                let namespace = NostrKeys.npub(publicKeyHex: SHA256Hex.of(try identity.canonicalData()))!
                return .object(["workspace": .object([
                    "workspace_id": .string(workspaceId), "workspace_owner_npub": .string(humanNpub), "workspace_service_npub": .string(namespace),
                    "service_npub": .string(serviceNpub), "name": .string("Fresh"), "description": .string(""),
                ])])
            case appBase + "/installation":
                return .object(["workspace_id": .string(workspaceId), "app_npub": .string(appNpub), "installed": .bool(true),
                                "manifest_version": .integer(schema.version), "manifest_sha256": .string(installationHashOverride ?? schema.sha256)])
            case appBase + "/capabilities":
                let tables: [CoreJSON] = schema.tables.map { name, declaration in
                    let foreign: [CoreJSON] = (declaration["foreign_keys"]?.values ?? []).compactMap { key in
                        guard key["same_creator"]?.flag == true else { return nil }
                        return .object(["column": key["columns"]?.values?.first ?? .null, "table": key["table"] ?? .null, "same_creator": .bool(true)])
                    }
                    return .object([
                        "name": .string(name), "binding": .object(["state": .string("active"), "verified": .bool(true)]),
                        "profile": declaration["profile"] ?? .null, "key_scope": .string(declaration["key_scope"]?.text ?? "global"),
                        "policy_mode": declaration["policy"]?["mode"] ?? .null, "edit_session_required": .bool(declaration["edit_session_required"]?.flag == true),
                        "foreign_keys": .array(foreign),
                    ])
                }
                return .object([
                    "contract": .string("app-data-v5"), "ready": .bool(true), "manifest_version": .string(String(schema.version)),
                    "manifest_sha256": .string(schema.sha256), "read_profile": .object(["verified": .bool(true), "version": .string(String(schema.version))]),
                    "tables": .array(tables), "features": .array([.string("creator_bound_references_v1")]),
                ])
            case appBase + "/manifest":
                return .object(["workspace_id": .string(workspaceId), "app_npub": .string(appNpub), "manifest": schema.manifest,
                                "manifest_sha256": .string(schema.sha256)])
            case appBase + "/sync":
                return lock.withLock {
                    syncRequests += 1
                    // Each page gets a fresh opaque cursor ("s<sequence>.<request>"), as a real journal never repeats one.
                    let since = (body?["cursor"]?.text).flatMap { Int($0.dropFirst().split(separator: ".").first ?? "") }
                    let entries: [CoreJSON] = rows.compactMap { key, row in
                        guard since.map({ (rowSequence[key] ?? 0) > $0 }) ?? true, let table = key.split(separator: ":").first else { return nil }
                        return .object(["logical_table": .string(String(table)), "row": row, "operation": .string("upsert")])
                    }
                    return .object(["phase": .string(since == nil ? "snapshot" : "delta"), "cursor": .string("s\(sequence).\(syncRequests)"),
                                    "has_more": .bool(false), "rows": .array(entries)])
                }
            default:
                return nil
            }
        }

        func getRow(_ table: String, _ id: String) -> CoreJSON? {
            lock.withLock { rows["\(table):\(id)"] }
        }

        func tableRows(_ table: String) -> [CoreJSON] {
            lock.withLock {
                rows.compactMap { $0.key.hasPrefix("\(table):") ? $0.value : nil }
            }
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let authEvent = try decodeAuthorization(request)
            guard SignatureVerifier.verify(authEvent), authEvent.pubkey == TestKeys.pubkeyHex else {
                throw FreshCoreError("invalid_test_auth", status: 401)
            }
            if lock.withLock({ offline }) { throw URLError(.notConnectedToInternet) }
            let url = try XCTUnwrapValue(request.url)
            let path = url.path
            let body: CoreJSON? = try request.httpBody.map { try CoreJSON.parse($0) }

            func reply(_ status: Int = 200, _ value: CoreJSON) throws -> (Data, HTTPURLResponse) {
                (try value.canonicalData(), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if let routed = try catchUpRoute(path, body) { return try reply(200, routed) }

            if path.hasSuffix("/capabilities") && !path.contains("/apps/") {
                let ready = lock.withLock { memberPrivateChildReady }
                var features: [CoreJSON] = schema.requiredFeatures.map { id, ver in
                    .object(["id": .string(id), "version": .integer(ver), "ready": .bool(true)])
                }
                features.append(.object([
                    "id": .string("app-member-private-child.v1"),
                    "version": .integer(1),
                    "ready": .bool(ready),
                ]))
                return try reply(200, .object([
                    "contract": .string("nstack-core-capabilities-v1"),
                    "workspace_id": .string(workspaceId),
                    "ready": .bool(true),
                    "features": .array(features),
                ]))
            }

            if path.hasSuffix("/authority") {
                return try reply(200, .object([
                    "workspace_id": .string(workspaceId),
                    "revision": .string("0"),
                    "members": .array([
                        .object(["actor_id": .string(humanActorId), "npub": .string(humanNpub), "kind": .string("human"), "role": .string("owner")]),
                        .object(["actor_id": .string(cosActorId), "npub": .string(cosNpub), "kind": .string("agent"), "role": .string("member")]),
                        .object(["actor_id": .string(cos2ActorId), "npub": .string(cos2Npub), "kind": .string("agent"), "role": .string("member")]),
                        .object(["actor_id": .string(intruderActorId), "npub": .string(intruderNpub), "kind": .string("agent"), "role": .string("member")]),
                    ]),
                    "groups": .array([]),
                    "group_memberships": .array([]),
                ]))
            }

            if path.hasSuffix("/resources/graph") {
                let (rev, resList) = lock.withLock { (accessRevision, Array(resources.values)) }
                return try reply(200, .object([
                    "workspace_id": .string(workspaceId),
                    "app_npub": .string(appNpub),
                    "access_revision": .string(rev),
                    "resources": .array(resList),
                    "ancestor_links": .array([]),
                ]))
            }

            // Direct grants of one resource (readable by its owner).
            let parts = path.split(separator: "/").map(String.init)
            if request.httpMethod == "GET", parts.count >= 2, parts[parts.count - 1] == "grants", let resourcesIdx = parts.lastIndex(of: "resources"),
               resourcesIdx == parts.count - 3 {
                let resourceId = parts[resourcesIdx + 1]
                let (resource, grants) = lock.withLock { (resources[resourceId], grantsByResource[resourceId] ?? []) }
                guard let resource else { return try reply(404, .object(["code": .string("not_found")])) }
                return try reply(200, .object(["resource": .object(["id": .string(resourceId), "revision": resource["revision"] ?? .string("1")]), "grants": .array(grants)]))
            }

            // Single row read: .../tables/<table>/rows/<id>
            if let tablesIdx = parts.firstIndex(of: "tables"),
               parts.count == tablesIdx + 4,
               parts[tablesIdx + 2] == "rows" {
                let table = parts[tablesIdx + 1]
                let rowId = parts[tablesIdx + 3]
                if let forcedStatus = lock.withLock({ failRowStatusByKey["\(table):\(rowId)"] }) {
                    return try reply(forcedStatus, .object(["code": .string(forcedStatus == 403 ? "forbidden" : "server_error")]))
                }
                guard let row = lock.withLock({ rows["\(table):\(rowId)"] }) else {
                    return try reply(404, .object(["code": .string("not_found")]))
                }
                return try reply(200, .object(["row": row]))
            }

            // Table query: .../tables/<table>/query
            if let tablesIdx = parts.firstIndex(of: "tables"),
               parts.count == tablesIdx + 3,
               parts[tablesIdx + 2] == "query" {
                let table = parts[tablesIdx + 1]
                let wheres = body?["where"]?.values ?? []
                let matched: [CoreJSON] = lock.withLock {
                    rows.compactMap { key, row -> CoreJSON? in
                        guard key.hasPrefix("\(table):") else { return nil }
                        for pred in wheres {
                            guard let col = pred["column"]?.text else { continue }
                            if row[col] != pred["value"] { return nil }
                        }
                        return row
                    }.sorted { ($0["id"]?.text ?? "") < ($1["id"]?.text ?? "") }
                }
                return try reply(200, .object(["rows": .array(matched), "has_more": .bool(false), "after": .null]))
            }

            enum TxOutcome { case ok(CoreJSON), fail(Int, String) }
            if path.hasSuffix("/resources/transaction") {
                guard let txBody = body, let mutationId = txBody["client_mutation_id"]?.text,
                      let ops = txBody["ops"]?.values else {
                    return try reply(400, .object(["code": .string("invalid_tx")]))
                }
                let encoded = String(decoding: try txBody.canonicalData(), as: UTF8.self)
                let outcome: TxOutcome = lock.withLock {
                    if let prev = receipts[mutationId] {
                        if prev.encoded != encoded { return .fail(409, "resource_mutation_reused") }
                        var fields = prev.receipt.fields ?? [:]
                        fields["replayed"] = .bool(true)
                        return .ok(.object(fields))
                    }
                    if forceRowConflictOnNextTx {
                        forceRowConflictOnNextTx = false
                        return .fail(409, "row_conflict")
                    }
                    if denyDestinationTx {
                        denyDestinationTx = false
                        return .fail(403, "destination_forbidden")
                    }
                    // Reject values outside the frozen manifest's column enums, as the generic engine does.
                    for op in ops {
                        guard let table = op["table"]?.text, let columns = schema.tables[table]?["columns"]?.fields else { continue }
                        for (column, value) in op["data"]?.fields ?? [:] {
                            guard let allowed = columns[column]?["enum"]?.values, let text = value.text else { continue }
                            if !allowed.contains(.string(text)) { return .fail(422, "invalid_enum_\(table)_\(column)") }
                        }
                    }
                    transactions.append(txBody)
                    var staging = rows
                    var stagedResources = resources
                    var stagedGrants = grantsByResource
                    var results: [CoreJSON] = []

                    for op in ops {
                        guard let kind = op["kind"]?.text else { return .fail(400, "invalid_op") }
                        switch kind {
                        case "resource_create":
                            guard let resId = op["resource_id"]?.text else { return .fail(400, "missing_res") }
                            stagedResources[resId] = .object([
                                "id": .string(resId),
                                "parent_resource_id": op["parent_resource_id"] ?? .null,
                                "inherit_permissions": op["inherit_permissions"] ?? .array([]),
                                "allow_member_private_children": .bool(op["allow_member_private_children"]?.flag == true),
                                "owner_actor_id": .string(humanActorId),
                                "revision": .string("1"),
                                "effective_permissions": .object(["read": .bool(true), "write": .bool(true), "manage": .bool(true)]),
                            ])
                            results.append(.object(["kind": .string(kind), "resource_id": .string(resId)]))

                        case "resource_grants":
                            guard let resId = op["resource_id"]?.text else { return .fail(400, "missing_res") }
                            if var prev = stagedResources[resId]?.fields {
                                let nextRev = String((Int64(prev["revision"]?.text ?? "1") ?? 1) + 1)
                                prev["revision"] = .string(nextRev)
                                stagedResources[resId] = .object(prev)
                            }
                            stagedGrants[resId] = op["grants"]?.values ?? []
                            results.append(.object(["kind": .string(kind), "resource_id": .string(resId)]))

                        case "row_insert":
                            guard let table = op["table"]?.text, let rowKey = op["key"]?.text,
                                  let containerId = op["container_id"]?.text else {
                                return .fail(400, "invalid_insert")
                            }
                            if staging["\(table):\(rowKey)"] != nil {
                                return .fail(409, "row_already_exists")
                            }
                            // Enforce UNIQUE(capture_item_id, processing_generation) on capture_selections
                            if table == "capture_selections" {
                                let capId = op["data"]?["capture_item_id"]?.text
                                let gen = op["data"]?["processing_generation"]?.text
                                let dup = staging.contains { k, v in
                                    k.hasPrefix("capture_selections:") &&
                                        v["capture_item_id"]?.text == capId &&
                                        v["processing_generation"]?.text == gen &&
                                        v["deleted_at"] == .null
                                }
                                if dup { return .fail(409, "unique_violation") }
                            }
                            var created = op["data"]?.fields ?? [:]
                            created["id"] = .string(rowKey)
                            created["workspace_id"] = .string(workspaceId)
                            created["container_id"] = .string(containerId)
                            created["row_version"] = .string("1")
                            created["created_by_actor_id"] = .string(humanActorId)
                            created["updated_by_actor_id"] = .string(humanActorId)
                            created["created_at"] = .string("2026-12-01T09:05:00Z")
                            created["updated_at"] = .string("2026-12-01T09:05:00Z")
                            created["deleted_at"] = .null
                            let rowValue = CoreJSON.object(created)
                            staging["\(table):\(rowKey)"] = rowValue
                            results.append(.object(["kind": .string(kind), "table": .string(table), "key": .string(rowKey), "row": rowValue]))

                        case "row_update":
                            guard let table = op["table"]?.text, let rowKey = op["key"]?.text,
                                  let expected = op["expected_row_version"]?.text else {
                                return .fail(400, "invalid_update")
                            }
                            guard var existing = staging["\(table):\(rowKey)"]?.fields,
                                  existing["row_version"]?.text == expected else {
                                return .fail(409, "row_conflict")
                            }
                            let nextVer = String((Int64(expected) ?? 1) + 1)
                            for (k, v) in op["data"]?.fields ?? [:] { existing[k] = v }
                            existing["row_version"] = .string(nextVer)
                            existing["updated_by_actor_id"] = .string(humanActorId)
                            let updated = CoreJSON.object(existing)
                            staging["\(table):\(rowKey)"] = updated
                            results.append(.object(["kind": .string(kind), "table": .string(table), "key": .string(rowKey), "row": updated]))

                        default:
                            return .fail(400, "unsupported_op")
                        }
                    }

                    rows = staging
                    resources = stagedResources
                    grantsByResource = stagedGrants
                    for result in results {
                        guard let table = result["table"]?.text, let key = result["key"]?.text else { continue }
                        sequence += 1; rowSequence["\(table):\(key)"] = sequence
                    }
                    let receipt: CoreJSON = .object([
                        "status": .string("committed"),
                        "client_mutation_id": .string(mutationId),
                        "results": .array(results),
                    ])
                    receipts[mutationId] = (encoded, receipt)
                    return .ok(receipt)
                }

                switch outcome {
                case .fail(let status, let code):
                    return try reply(status, .object(["code": .string(code)]))
                case .ok(let receipt):
                    let shouldLose = lock.withLock {
                        if loseNextTxResponse { loseNextTxResponse = false; return true }
                        return false
                    }
                    if shouldLose {
                        throw URLError(.timedOut)
                    }
                    return try reply(200, receipt)
                }
            }

            return try reply(404, .object(["code": .string("route_not_found")]))
        }
    }

    private func makeHarness() async throws -> (engine: CorePersonalInboxEngine, server: SyntheticGenericServer, store: LocalStore) {
        let schema = try CoreApplicationSchema.bundled()
        let origin = try TowerOrigin("https://fresh.example")
        let identity = try await makeIdentity()
        let server = SyntheticGenericServer(
            workspaceId: workspaceId,
            schema: schema,
            serviceNpub: serviceNpub,
            humanActorId: humanActorId,
            humanNpub: TestKeys.npub,
            cosActorId: cosActorId,
            cosNpub: cosNpub,
            cos2ActorId: cos2ActorId,
            cos2Npub: cos2Npub,
            intruderActorId: intruderActorId,
            intruderNpub: intruderNpub,
            strategyScopeId: strategyScopeId,
            strategyChannelId: strategyChannelId
        )
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: serviceNpub)
        let backend = try CoreBackendClient(
            client: TowerClient(origin: origin, transport: server, signer: identity),
            boundary: backendBoundary
        ) { backendBoundary }
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: serviceNpub)
        let workspace = WorkspaceRecord(
            id: workspaceId, appNpub: schema.appNpub, label: "Fresh", slug: nil,
            towerBaseURL: origin.description, role: "owner", ownerNpub: TestKeys.npub, raw: Data()
        )
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let store = try LocalStore(directory: temporaryDirectory())
        let engine = CorePersonalInboxEngine(app: app, store: store)
        return (engine, server, store)
    }

    func testProvisionNegotiatesCapabilityEnforcesContainmentAndGrantsContributorOnly() async throws {
        let (engine, server, _) = try await makeHarness()

        // Must fail explicitly when app-member-private-child.v1 is absent/not ready (never root metadata substitute)
        server.memberPrivateChildReady = false
        do {
            _ = try await engine.provisionSharedInboxScope()
            XCTFail("Expected capability refusal")
        } catch let error as FreshCoreError {
            XCTAssertEqual(error.code, "required_core_capability_unavailable")
        }
        XCTAssertTrue(server.transactions.isEmpty)

        // With capability ready: an unknown runtime is rejected and never defaulted to autopilot
        server.memberPrivateChildReady = true
        let scopeId = try await engine.provisionSharedInboxScope()
        do {
            _ = try await engine.provisionPersonalInbox(assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", runtimeKind: "kubernetes")
            XCTFail("Expected unsupported_runtime_kind")
        } catch let err as PersonalInboxValidationError {
            XCTAssertEqual(err.code, "unsupported_runtime_kind")
        }
        let binding = try await engine.provisionPersonalInbox(assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot")
        XCTAssertEqual(binding.provisioningState, "active")

        let scopeRes = try XCTUnwrap(server.resources[scopeId])
        XCTAssertEqual(scopeRes["allow_member_private_children"]?.flag, true)
        XCTAssertEqual(scopeRes["parent_resource_id"], .null)

        let channelRes = try XCTUnwrap(server.resources[binding.channelId])
        XCTAssertEqual(channelRes["parent_resource_id"]?.text, scopeId)
        XCTAssertEqual(channelRes["inherit_permissions"]?.values?.isEmpty, true)

        let cosGrants = try XCTUnwrap(server.grantsByResource[binding.channelId])
        XCTAssertEqual(cosGrants.count, 1)
        XCTAssertEqual(cosGrants[0]["principal_id"]?.text, cosActorId)
        XCTAssertEqual(cosGrants[0]["read"]?.flag, true)
        XCTAssertEqual(cosGrants[0]["write"]?.flag, true)
        XCTAssertEqual(cosGrants[0]["manage"]?.flag, false)

        // CoS reassignment revokes old CoS grant, grants new CoS contributor-only, and bumps assignment_revision
        let reassigned = try await engine.reassignChiefOfStaff(newCosNpub: cos2Npub, newCosDisplayName: "Nova", runtimeKind: "cloud")
        XCTAssertEqual(reassigned.assignmentRevision, 2)
        XCTAssertEqual(reassigned.assignedCosNpub, cos2Npub)
        XCTAssertEqual(reassigned.runtimeKind, "cloud")
        let newGrants = try XCTUnwrap(server.grantsByResource[binding.channelId])
        XCTAssertEqual(newGrants.count, 1)
        XCTAssertEqual(newGrants[0]["principal_id"]?.text, cos2ActorId)
        XCTAssertEqual(newGrants[0]["manage"]?.flag, false)
    }

    func testCaptureHumanSigningLiveRevalidationAtomicSelectionTimeoutReplayAndRaceSafety() async throws {
        let (engine, server, store) = try await makeHarness()
        _ = try await engine.provisionSharedInboxScope()
        let binding = try await engine.provisionPersonalInbox(assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot")

        // 1. Human-signed capture + structured CoS mention
        let capOp = UUID().uuidString.lowercased()
        let capResult = try await engine.submitCapture(rawText: "Follow up on Q3 partner brief", operationId: capOp, capturedAt: "2026-12-07T03:00:00Z")
        let captureRow = try XCTUnwrap(capResult["results"]?.values?.first(where: { $0["table"]?.text == "capture_items" })?["row"])
        let captureId = try XCTUnwrap(captureRow["id"]?.text)
        let sourceMessageId = try XCTUnwrap(captureRow["source_message_id"]?.text)
        let sourceMsgRow = try XCTUnwrap(server.getRow("messages", sourceMessageId))
        let eventJson = try XCTUnwrap(sourceMsgRow["instruction_event_json"]?.text)
        let signedCaptureEvent = try JSONDecoder().decode(NostrEvent.self, from: Data(eventJson.utf8))
        XCTAssertEqual(signedCaptureEvent.kind, 33358)
        XCTAssertEqual(signedCaptureEvent.pubkey, TestKeys.pubkeyHex)
        XCTAssertTrue(SignatureVerifier.verify(signedCaptureEvent))

        let capture = PersonalInboxCapture(
            id: captureId, workspaceId: workspaceId, channelId: binding.channelId,
            sourceMessageId: sourceMessageId, sourceThreadId: try XCTUnwrap(captureRow["source_thread_id"]?.text),
            sourceRowVersion: 1, capturedAt: "2026-12-07T03:00:00Z", processingGeneration: 1,
            disposition: "active", activeProposalId: nil, activeSelectionId: nil,
            activeHandoffId: nil, processedAt: nil, rowVersion: 1
        )

        // 2. Seed a valid proposal authored by assigned CoS
        let proposalId = "22222222-2222-4222-8222-222222222221"
        let option1Id = "22222222-2222-4222-8222-222222222231"
        let optionChatId = "22222222-2222-4222-8222-222222222232"
        let preparedBody1 = "@[Rick](mention:agent:\(cosNpub)) Draft Q3 partner comparison doc in #strategy."
        let preparedBodyChat = "@[Rick](mention:agent:\(cosNpub)) Let's talk through Q3 partner brief."
        let mentions1 = [PersonalInboxMention(type: "agent", npub: cosNpub, label: "Rick")]
        let option1 = PersonalInboxOption(
            id: option1Id, proposalId: proposalId, optionKey: "opt_1", presentationOrder: 1,
            isRecommendation: true, isChatHandoff: false, label: "Draft brief in #strategy",
            rationale: "Best match", actionKind: "send_channel_message", payloadVersion: 1,
            destinationScopeId: strategyScopeId, destinationChannelId: strategyChannelId, destinationThreadId: nil,
            destinationLabel: "Strategy / #strategy", preparedBody: preparedBody1, preparedMentions: mentions1,
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}"
        )
        let optionChat = PersonalInboxOption(
            id: optionChatId, proposalId: proposalId, optionKey: "chat_cos_dm", presentationOrder: 2,
            isRecommendation: false, isChatHandoff: true, label: "Talk with Rick",
            rationale: nil, actionKind: "send_cos_dm_thread", payloadVersion: 1,
            destinationScopeId: nil, destinationChannelId: nil, destinationThreadId: nil,
            destinationLabel: "Chief of Staff DM", preparedBody: preparedBodyChat, preparedMentions: mentions1,
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}"
        )
        let digest = PersonalInboxProtocol.canonicalProposalDigest(
            captureItemId: captureId, processingGeneration: "1", sourceMessageId: sourceMessageId,
            sourceRowVersion: "1", assignmentRevision: "1", contractVersion: 1,
            skillVersion: personalInboxSkillVersion, interpretation: "Partner follow-up",
            topicsEvidence: [], coverageGaps: [], options: [option1, optionChat]
        )
        let proposal = PersonalInboxProposal(
            id: proposalId, workspaceId: workspaceId, captureItemId: captureId, processingGeneration: 1,
            sourceMessageId: sourceMessageId, sourceRowVersion: 1, assignmentRevision: 1,
            createdByActorId: cosActorId, preparingActorNpub: cosNpub, contractVersion: 1,
            skillVersion: personalInboxSkillVersion, interpretation: "Partner follow-up",
            commentaryMessageId: nil, topicsEvidenceJson: "[]", coverageGapsJson: "[]",
            contentSha256: digest, options: [option1, optionChat]
        )

        func seedProposalOnServer(creatorActorId: String = cosActorId, assignmentRev: String = "1") {
            server.seedRow(table: "capture_proposals", id: proposalId, containerId: binding.channelId, createdByActorId: creatorActorId, data: [
                "capture_item_id": .string(captureId), "processing_generation": .string("1"),
                "source_message_id": .string(sourceMessageId), "source_row_version": .string("1"),
                "assignment_revision": .string(assignmentRev), "preparing_actor_npub": .string(cosNpub),
                "contract_version": .integer(1), "skill_version": .string(personalInboxSkillVersion),
                "interpretation": .string("Partner follow-up"), "commentary_message_id": .null,
                "topics_evidence_json": .string("[]"), "coverage_gaps_json": .string("[]"),
                "content_sha256": .string(digest),
            ])
            for opt in [option1, optionChat] {
                server.seedRow(table: "proposal_options", id: opt.id, containerId: binding.channelId, createdByActorId: creatorActorId, data: [
                    "proposal_id": .string(proposalId), "option_key": .string(opt.optionKey),
                    "presentation_order": .integer(Int64(opt.presentationOrder)),
                    "is_recommendation": .bool(opt.isRecommendation), "is_chat_handoff": .bool(opt.isChatHandoff),
                    "label": .string(opt.label), "rationale": opt.rationale.map(CoreJSON.string) ?? .null,
                    "action_kind": .string(opt.actionKind), "payload_version": .integer(Int64(opt.payloadVersion)),
                    "destination_scope_id": opt.destinationScopeId.map(CoreJSON.string) ?? .null,
                    "destination_channel_id": opt.destinationChannelId.map(CoreJSON.string) ?? .null,
                    "destination_thread_id": opt.destinationThreadId.map(CoreJSON.string) ?? .null,
                    "destination_label": .string(opt.destinationLabel), "prepared_body": .string(opt.preparedBody),
                    "prepared_mentions_json": .string(PersonalInboxProtocol.encodeMentionsJSON(opt.preparedMentions)),
                    "action_payload_json": .string("{}"), "referenced_sources_json": .string("[]"), "preconditions_json": .string("{}"),
                ])
            }
        }

        // 3. Reject unsupported payload BEFORE signing
        let badOption = PersonalInboxOption(
            id: option1Id, proposalId: proposalId, optionKey: "opt_bad", presentationOrder: 1,
            isRecommendation: true, isChatHandoff: false, label: "Bad", rationale: nil,
            actionKind: "execute_shell_command", payloadVersion: 1, destinationScopeId: nil,
            destinationChannelId: strategyChannelId, destinationThreadId: nil, destinationLabel: "#strategy",
            preparedBody: "run", preparedMentions: [], actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}"
        )
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: proposal, option: badOption, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected unsupported_action_kind")
        } catch let err as PersonalInboxValidationError {
            XCTAssertEqual(err.code, "unsupported_action_kind")
        }

        // 4. Reject forged no-proposal channel send
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: nil, option: option1, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected proposal_required_for_option")
        } catch let err as PersonalInboxValidationError {
            XCTAssertEqual(err.code, "proposal_required_for_option")
        }

        // 5. Reject spoofed server creator on live revalidation before signing
        seedProposalOnServer(creatorActorId: intruderActorId)
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: proposal, option: option1, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected proposal_untrusted_or_stale")
        } catch let err as PersonalInboxValidationError {
            XCTAssertEqual(err.code, "proposal_untrusted_or_stale")
        }

        // 6. Restore genuine CoS proposal, verify revoked destination rolls back cleanly keeping capture active
        seedProposalOnServer(creatorActorId: cosActorId)
        server.denyDestinationTx = true
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: proposal, option: option1, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected destination_forbidden")
        } catch let err as FreshCoreError {
            XCTAssertEqual(err.code, "destination_forbidden")
        }
        XCTAssertEqual(server.getRow("capture_items", captureId)?["disposition"]?.text, "active")

        // 7. Timeout AFTER server commit -> replay frozen client_mutation_id with ZERO duplicate destinations
        let selectOp = UUID().uuidString.lowercased()
        _ = try await store.writer.enqueuePersonalInboxSelection(
            workspaceId: workspaceId, captureItemId: captureId, processingGeneration: 1,
            operationId: selectOp, payloadJson: "{}"
        )
        server.loseNextTxResponse = true
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: proposal, option: option1, operationId: selectOp)
            XCTFail("Expected simulated timeout")
        } catch {
            try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: selectOp, state: "uncertain")
        }
        // Server committed once; now flushPendingOutbox replays frozen intent idempotently
        let messageCountAfterTimeout = server.tableRows("messages").count
        XCTAssertEqual(messageCountAfterTimeout, 2) // 1 capture + 1 destination
        try await engine.flushPendingOutbox()
        XCTAssertEqual(server.tableRows("messages").count, 2, "Timeout recovery must not duplicate destination message")
        XCTAssertEqual(server.tableRows("capture_selections").count, 1)
        let remainingAfterFlush = try await store.reader.pendingPersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertTrue(remainingAfterFlush.isEmpty)

        // Verify outgoing selection message is human-signed (kind 33358) and selection pins full signed bytes
        let selectionRow = try XCTUnwrap(server.tableRows("capture_selections").first)
        XCTAssertEqual(selectionRow["selected_outgoing_body"]?.text, preparedBody1)
        let selEventJson = try XCTUnwrap(selectionRow["signed_instruction_event_json"]?.text)
        let selEvent = try JSONDecoder().decode(NostrEvent.self, from: Data(selEventJson.utf8))
        XCTAssertEqual(selEvent.kind, 33358)
        XCTAssertEqual(selEvent.pubkey, TestKeys.pubkeyHex)
        XCTAssertTrue(SignatureVerifier.verify(selEvent))

        // 8. Second device attempting another option for the same capture is rejected with zero duplicate destination
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: proposal, option: optionChat, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected capture_already_processed")
        } catch let err as FreshCoreError {
            XCTAssertEqual(err.code, "capture_already_processed")
        }
        XCTAssertEqual(server.tableRows("messages").count, 2)
    }

    func testExact404OnlyCreatesCanonicalCosDmAnd403Or500Propagate() async throws {
        let (engine, server, _) = try await makeHarness()
        _ = try await engine.provisionSharedInboxScope()
        let binding = try await engine.provisionPersonalInbox(assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot")

        let capOp = UUID().uuidString.lowercased()
        let capResult = try await engine.submitCapture(rawText: "Need to think through pricing", operationId: capOp)
        let captureRow = try XCTUnwrap(capResult["results"]?.values?.first(where: { $0["table"]?.text == "capture_items" })?["row"])
        let captureId = try XCTUnwrap(captureRow["id"]?.text)
        let capture = PersonalInboxCapture(
            id: captureId, workspaceId: workspaceId, channelId: binding.channelId,
            sourceMessageId: try XCTUnwrap(captureRow["source_message_id"]?.text),
            sourceThreadId: try XCTUnwrap(captureRow["source_thread_id"]?.text),
            sourceRowVersion: 1, capturedAt: "2026-12-07T03:00:00Z", processingGeneration: 1,
            disposition: "active", activeProposalId: nil, activeSelectionId: nil,
            activeHandoffId: nil, processedAt: nil, rowVersion: 1
        )
        let (body, mentions) = PersonalInboxProtocol.buildChatHandoffPayload(captureBody: "Need to think through pricing", cosNpub: cosNpub, cosDisplayName: "Rick")
        let chatOption = PersonalInboxOption(
            id: "chat_cos_dm", proposalId: "", optionKey: "chat_cos_dm", presentationOrder: 1,
            isRecommendation: false, isChatHandoff: true, label: "Talk with Rick", rationale: nil,
            actionKind: "send_cos_dm_thread", payloadVersion: 1, destinationScopeId: nil,
            destinationChannelId: nil, destinationThreadId: nil, destinationLabel: "Chief of Staff DM",
            preparedBody: body, preparedMentions: mentions, actionPayloadJson: "{}",
            referencedSourcesJson: "[]", preconditionsJson: "{}"
        )

        let dmChannelId = try CoreCanonicalIds.directMessage(
            workspace: workspaceId, app: engine.boundary.appNpub, participants: [TestKeys.npub, cosNpub].sorted()
        )

        // 403 must propagate and NOT create DM
        server.failRowStatusByKey["channels:\(dmChannelId)"] = 403
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: nil, option: chatOption, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected 403 propagation")
        } catch let err as FreshCoreError {
            XCTAssertEqual(err.status, 403)
        }
        XCTAssertNil(server.getRow("channels", dmChannelId))

        // 500 must propagate and NOT create DM
        server.failRowStatusByKey["channels:\(dmChannelId)"] = 500
        do {
            _ = try await engine.executeOptionSelection(capture: capture, proposal: nil, option: chatOption, operationId: UUID().uuidString.lowercased())
            XCTFail("Expected 500 propagation")
        } catch let err as FreshCoreError {
            XCTAssertEqual(err.status, 500)
        }
        XCTAssertNil(server.getRow("channels", dmChannelId))

        // Exact 404 creates canonical CoS DM + new thread + signed message + marks capture processed atomically
        server.failRowStatusByKey.removeValue(forKey: "channels:\(dmChannelId)")
        _ = try await engine.executeOptionSelection(capture: capture, proposal: nil, option: chatOption, operationId: UUID().uuidString.lowercased())
        XCTAssertNotNil(server.getRow("channels", dmChannelId))
        XCTAssertEqual(server.getRow("capture_items", captureId)?["disposition"]?.text, "processed")
    }

    /// Full production lifecycle integration test:
    /// offline capture -> SQLite close/reopen -> reconnect auto-provision + drain exact operationId
    /// -> CoS agent proposal persisted -> targeted syncInbox -> card READY -> human selection outbox
    /// -> transient failure -> retry with EXACT same operationId -> Processed with destination link!
    func testFullLifecycleOfflineReopenReconnectDrainSyncReadySelectionAndExactRetryIds() async throws {
        let dir = temporaryDirectory()
        let schema = try CoreApplicationSchema.bundled()
        let origin = try TowerOrigin("https://fresh.example")
        let identity = try await makeIdentity()
        let server = SyntheticGenericServer(
            workspaceId: workspaceId,
            schema: schema,
            serviceNpub: serviceNpub,
            humanActorId: humanActorId,
            humanNpub: TestKeys.npub,
            cosActorId: cosActorId,
            cosNpub: cosNpub,
            cos2ActorId: cos2ActorId,
            cos2Npub: cos2Npub,
            intruderActorId: intruderActorId,
            intruderNpub: intruderNpub,
            strategyScopeId: strategyScopeId,
            strategyChannelId: strategyChannelId
        )
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: serviceNpub)
        let backend = try CoreBackendClient(
            client: TowerClient(origin: origin, transport: server, signer: identity),
            boundary: backendBoundary
        ) { backendBoundary }
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: serviceNpub)
        let workspace = WorkspaceRecord(
            id: workspaceId, appNpub: schema.appNpub, label: "Fresh", slug: nil,
            towerBaseURL: origin.description, role: "owner", ownerNpub: TestKeys.npub, raw: Data()
        )
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }

        let inboxChannelId = try CoreCanonicalIds.personalInboxChannel(workspace: workspaceId, app: schema.appNpub, ownerNpub: TestKeys.npub)
        let opId = UUID().uuidString.lowercased()
        let capId = PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-item", key: opId)
        let msgId = PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-message", key: opId)
        let thrId = PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-thread", key: opId)
        let capturedAt = "2026-12-07T04:00:00Z"

        // 1. Offline capture saved durably before any provisioning or network call, then process closes!
        do {
            let offlineStore = try LocalStore(directory: dir)
            let payload = String(decoding: try CoreJSON.object([
                "raw_text": .string("Draft launch memo with Rick"),
                "operation_id": .string(opId),
                "captured_at": .string(capturedAt),
            ]).canonicalData(), as: UTF8.self)
            try await offlineStore.writer.enqueuePersonalInboxCapture(
                workspaceId: workspaceId, channelId: inboxChannelId, captureId: capId,
                messageId: msgId, threadId: thrId, operationId: opId,
                body: "Draft launch memo with Rick", payloadJson: payload, capturedAt: capturedAt
            )
            let activeOffline = try await offlineStore.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: [:])
            XCTAssertEqual(activeOffline.count, 1)
            XCTAssertTrue(activeOffline[0].isPendingOffline)
            XCTAssertEqual(activeOffline[0].preparationState, .unassigned)
        }

        // 2. Reopen SQLite store after process death, reconnect, assign CoS + explicit runtime, and drain outbox!
        let reopenedStore = try LocalStore(directory: dir)
        let engine = CorePersonalInboxEngine(app: app, store: reopenedStore)
        let drain = try await engine.drainOutbox(assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot")
        XCTAssertEqual(drain.flushedCount, 1)
        XCTAssertEqual(drain.remainingCount, 0)
        XCTAssertNotNil(server.getRow("capture_items", capId))
        XCTAssertEqual(server.getRow("messages", msgId)?["client_request_id"]?.text, opId)

        // 3. Assigned CoS agent publishes a validated proposal & preparation on the server
        let propId = "33333333-3333-4333-8333-333333333301"
        let opt1Id = "33333333-3333-4333-8333-333333333311"
        let opt2Id = "33333333-3333-4333-8333-333333333312"
        let body1 = "@[Rick](mention:agent:\(cosNpub)) Draft the launch memo in #strategy."
        let body2 = "@[Rick](mention:agent:\(cosNpub)) Discuss the launch memo in DM."
        let mentions = [PersonalInboxMention(type: "agent", npub: cosNpub, label: "Rick")]
        let opt1 = PersonalInboxOption(
            id: opt1Id, proposalId: propId, optionKey: "opt_1", presentationOrder: 1,
            isRecommendation: true, isChatHandoff: false, label: "Draft launch memo in #strategy",
            rationale: "Matches Strategy", actionKind: "send_channel_message", payloadVersion: 1,
            destinationScopeId: strategyScopeId, destinationChannelId: strategyChannelId, destinationThreadId: nil,
            destinationLabel: "Strategy / #strategy", preparedBody: body1, preparedMentions: mentions,
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}"
        )
        let opt2 = PersonalInboxOption(
            id: opt2Id, proposalId: propId, optionKey: "chat_cos_dm", presentationOrder: 2,
            isRecommendation: false, isChatHandoff: true, label: "Talk with Rick",
            rationale: nil, actionKind: "send_cos_dm_thread", payloadVersion: 1,
            destinationScopeId: nil, destinationChannelId: nil, destinationThreadId: nil,
            destinationLabel: "Chief of Staff DM", preparedBody: body2, preparedMentions: mentions,
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}"
        )
        let digest = PersonalInboxProtocol.canonicalProposalDigest(
            captureItemId: capId, processingGeneration: "1", sourceMessageId: msgId,
            sourceRowVersion: "1", assignmentRevision: "1", contractVersion: 1,
            skillVersion: personalInboxSkillVersion, interpretation: "Launch memo follow-up",
            topicsEvidence: [], coverageGaps: [], options: [opt1, opt2]
        )
        server.seedRow(table: "capture_proposals", id: propId, containerId: inboxChannelId, createdByActorId: cosActorId, data: [
            "capture_item_id": .string(capId), "processing_generation": .string("1"),
            "source_message_id": .string(msgId), "source_row_version": .string("1"),
            "assignment_revision": .string("1"), "preparing_actor_npub": .string(cosNpub),
            "contract_version": .integer(1), "skill_version": .string(personalInboxSkillVersion),
            "interpretation": .string("Launch memo follow-up"), "commentary_message_id": .null,
            "topics_evidence_json": .string("[]"), "coverage_gaps_json": .string("[]"),
            "content_sha256": .string(digest),
        ])
        for opt in [opt1, opt2] {
            server.seedRow(table: "proposal_options", id: opt.id, containerId: inboxChannelId, createdByActorId: cosActorId, data: [
                "proposal_id": .string(propId), "option_key": .string(opt.optionKey),
                "presentation_order": .integer(Int64(opt.presentationOrder)),
                "is_recommendation": .bool(opt.isRecommendation), "is_chat_handoff": .bool(opt.isChatHandoff),
                "label": .string(opt.label), "rationale": opt.rationale.map(CoreJSON.string) ?? .null,
                "action_kind": .string(opt.actionKind), "payload_version": .integer(Int64(opt.payloadVersion)),
                "destination_scope_id": opt.destinationScopeId.map(CoreJSON.string) ?? .null,
                "destination_channel_id": opt.destinationChannelId.map(CoreJSON.string) ?? .null,
                "destination_thread_id": opt.destinationThreadId.map(CoreJSON.string) ?? .null,
                "destination_label": .string(opt.destinationLabel), "prepared_body": .string(opt.preparedBody),
                "prepared_mentions_json": .string(PersonalInboxProtocol.encodeMentionsJSON(opt.preparedMentions)),
                "action_payload_json": .string("{}"), "referenced_sources_json": .string("[]"), "preconditions_json": .string("{}"),
            ])
        }
        server.seedRow(table: "capture_preparations", id: "33333333-3333-4333-8333-333333333321", containerId: inboxChannelId, createdByActorId: cosActorId, data: [
            "capture_item_id": .string(capId), "processing_generation": .string("1"),
            "source_row_version": .string("1"), "assignment_revision": .string("1"),
            "assigned_producer_actor_id": .string(cosActorId), "assigned_producer_npub": .string(cosNpub),
            "runtime_kind": .string("autopilot"), "status": .string("ready"),
            "attempt_operation_id": .string("prep-1"), "lease_expires_at": .string("2027-01-01T00:00:00Z"),
            "proposal_id": .string(propId), "error_code": .null, "error_message": .null, "coverage_json": .string("{}"),
        ])

        // 4. Targeted syncInbox brings proposal into LocalStore -> card is READY
        let syncResult = try await engine.syncInbox()
        XCTAssertEqual(syncResult.captureCount, 1)
        XCTAssertEqual(syncResult.proposalCount, 1)
        let directoryMap = [humanActorId: TestKeys.npub, cosActorId: cosNpub]
        let readyCards = try await reopenedStore.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        XCTAssertEqual(readyCards.count, 1)
        XCTAssertEqual(readyCards[0].preparationState, .ready)
        let readyProposal = try XCTUnwrap(readyCards[0].proposal)

        // 5. Enqueue selection with exact operationId; simulate transient timeout after commit, then drain retry!
        let selOpId = UUID().uuidString.lowercased()
        let selPayload = PersonalInboxProtocol.encodeSelectionOutboxPayload(capture: readyCards[0].capture, proposal: readyProposal, option: readyProposal.options[0])
        let fenced = try await reopenedStore.writer.enqueuePersonalInboxSelection(
            workspaceId: workspaceId, captureItemId: capId, processingGeneration: 1, operationId: selOpId, payloadJson: selPayload
        )
        XCTAssertTrue(fenced)
        server.loseNextTxResponse = true
        let firstDrain = try await engine.drainOutbox(includeFailed: false, onlyCaptureItemId: capId)
        XCTAssertEqual(firstDrain.flushedCount, 0)
        XCTAssertEqual(firstDrain.remainingCount, 1)

        // Retry drain using exact persisted operationId -> replays committed receipt with ZERO duplicate destination!
        let retryDrain = try await engine.drainOutbox(includeFailed: true, onlyCaptureItemId: capId)
        XCTAssertEqual(retryDrain.flushedCount, 1)
        XCTAssertEqual(retryDrain.remainingCount, 0)
        XCTAssertEqual(server.tableRows("messages").count, 2)
        XCTAssertEqual(server.tableRows("capture_selections").first?["operation_id"]?.text, selOpId)

        let activeAfter = try await reopenedStore.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        XCTAssertTrue(activeAfter.isEmpty)
        let processedAfter = try await reopenedStore.reader.personalInboxProcessedCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap, queryText: "strategy")
        XCTAssertEqual(processedAfter.count, 1)
        XCTAssertEqual(processedAfter[0].handoff?.destinationChannelId, strategyChannelId)
        XCTAssertNotNil(processedAfter[0].handoff?.destinationThreadId)
    }

    // MARK: Lifecycle integration (actual runtime catch-up -> PersonalInboxSender -> engine)

    /// The pieces `NativeWorkspaceRuntime` builds for one boundary: the workspace SyncEngine, read/write gates, the Inbox
    /// sender, the `CoreApplicationRuntime` whose completed catch-up kicks it, and `WorkspaceSync` whose core poll schedules it.
    private struct LifecycleRuntime {
        let store: LocalStore
        let boundary: WorkspaceBoundary
        let engine: SyncEngine
        let writeActivity: WorkspaceActivity
        let sender: PersonalInboxSender
        let runtime: CoreApplicationRuntime
        let sync: WorkspaceSync

        /// One tick of the existing 20 s core poll (`NativeWorkspaceRuntime.startCorePolling`), then wait for its follow-up work.
        func pollTick() async {
            _ = await sync.refreshCoreApplication(priority: .background, force: true)
            await engine.waitUntilIdle()
        }
    }

    private func makeLifecycleRuntime(server: SyntheticGenericServer, directory: URL, identity: IdentityService) throws -> LifecycleRuntime {
        let schema = try CoreApplicationSchema.bundled()
        let origin = try TowerOrigin("https://fresh.example")
        let connection = ConnectionRecord(origin: origin, signerNpub: TestKeys.npub, towerNpub: serviceNpub)
        let workspace = WorkspaceRecord(id: workspaceId, appNpub: schema.appNpub, label: "Fresh", slug: nil,
                                        towerBaseURL: origin.description, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let activity = WorkspaceActivity(enabled: true), writeActivity = WorkspaceActivity(enabled: true)
        let backendBoundary = try CoreBackendBoundary(origin: origin, signerNpub: TestKeys.npub, serviceNpub: serviceNpub)
        let backend = try CoreBackendClient(client: TowerClient(origin: origin, transport: WorkspaceHTTPTransport(base: server, activity: activity), signer: identity),
                                            boundary: backendBoundary, writeActivity: writeActivity) { backendBoundary }
        let app = try CoreApplicationClient(backend: backend, boundary: boundary, schema: schema) { boundary }
        let store = try LocalStore(directory: directory)
        let engine = SyncEngine(parent: SyncEngine(), namespace: boundary.id, connectionNamespace: boundary.connectionNamespace, activity: activity)
        // Same wiring as NativeWorkspaceRuntime: the Inbox's Chief of Staff comes from the cached Settings assignment.
        let assignment = ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: boundary, ownerNpub: TestKeys.npub)
        let sender = PersonalInboxSender(engine: engine, inbox: CorePersonalInboxEngine(app: app, store: store), writeActivity: writeActivity, assignment: assignment)
        let runtime = CoreApplicationRuntime(app: app, store: store, activity: activity, writeActivity: writeActivity, connectionId: connection.id,
                                             caughtUp: { await sender.kickIfNeeded(force: true) })
        let sync = WorkspaceSync(store: store, engine: engine, identity: identity, transport: server, boundary: boundary, coreApplication: runtime)
        return LifecycleRuntime(store: store, boundary: boundary, engine: engine, writeActivity: writeActivity, sender: sender, runtime: runtime, sync: sync)
    }

    /// Saves a capture exactly as `AppModel.captureToPersonalInbox` does: local row and outbox first, stable IDs from the boundary.
    private func enqueueCapture(_ text: String, at capturedAt: String, in life: LifecycleRuntime) async throws -> (operationId: String, captureId: String, messageId: String) {
        let operationId = UUID().uuidString.lowercased()
        let captureId = PersonalInboxProtocol.stableId(boundaryId: life.boundary.id, kind: "capture-item", key: operationId)
        let messageId = PersonalInboxProtocol.stableId(boundaryId: life.boundary.id, kind: "capture-message", key: operationId)
        let payload = String(decoding: try CoreJSON.object(["raw_text": .string(text), "operation_id": .string(operationId), "captured_at": .string(capturedAt)]).canonicalData(), as: UTF8.self)
        try await life.store.writer.enqueuePersonalInboxCapture(
            workspaceId: workspaceId, channelId: try CoreCanonicalIds.personalInboxChannel(workspace: workspaceId, app: life.boundary.appNpub, ownerNpub: TestKeys.npub),
            captureId: captureId, messageId: messageId,
            threadId: PersonalInboxProtocol.stableId(boundaryId: life.boundary.id, kind: "capture-thread", key: operationId),
            operationId: operationId, body: text, payloadJson: payload, capturedAt: capturedAt)
        return (operationId, captureId, messageId)
    }

    /// The assigned CoS publishes a valid proposal for `captureId` on the server (as Autopilot/Cloud would).
    private func publishProposal(server: SyntheticGenericServer, captureId: String, messageId: String, channelId: String) -> String {
        let proposalId = UUID().uuidString.lowercased()
        let mentions = [PersonalInboxMention(type: "agent", npub: cosNpub, label: "Rick")]
        let option = PersonalInboxOption(
            id: UUID().uuidString.lowercased(), proposalId: proposalId, optionKey: "opt_1", presentationOrder: 1, isRecommendation: true, isChatHandoff: false,
            label: "Plan it in #strategy", rationale: "Strategy work", actionKind: "send_channel_message", payloadVersion: 1,
            destinationScopeId: strategyScopeId, destinationChannelId: strategyChannelId, destinationThreadId: nil, destinationLabel: "Strategy / #strategy",
            preparedBody: "@[Rick](mention:agent:\(cosNpub)) Plan the offsite agenda in #strategy.", preparedMentions: mentions,
            actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}")
        let digest = PersonalInboxProtocol.canonicalProposalDigest(
            captureItemId: captureId, processingGeneration: "1", sourceMessageId: messageId, sourceRowVersion: "1", assignmentRevision: "1",
            contractVersion: 1, skillVersion: personalInboxSkillVersion, interpretation: "Offsite planning", topicsEvidence: [], coverageGaps: [], options: [option])
        server.seedRow(table: "capture_proposals", id: proposalId, containerId: channelId, createdByActorId: cosActorId, data: [
            "capture_item_id": .string(captureId), "processing_generation": .string("1"), "source_message_id": .string(messageId),
            "source_row_version": .string("1"), "assignment_revision": .string("1"), "preparing_actor_npub": .string(cosNpub),
            "contract_version": .integer(1), "skill_version": .string(personalInboxSkillVersion), "interpretation": .string("Offsite planning"),
            "commentary_message_id": .null, "topics_evidence_json": .string("[]"), "coverage_gaps_json": .string("[]"), "content_sha256": .string(digest),
        ])
        server.seedRow(table: "proposal_options", id: option.id, containerId: channelId, createdByActorId: cosActorId, data: [
            "proposal_id": .string(proposalId), "option_key": .string(option.optionKey), "presentation_order": .integer(1),
            "is_recommendation": .bool(true), "is_chat_handoff": .bool(false), "label": .string(option.label), "rationale": .string("Strategy work"),
            "action_kind": .string(option.actionKind), "payload_version": .integer(1), "destination_scope_id": .string(strategyScopeId),
            "destination_channel_id": .string(strategyChannelId), "destination_thread_id": .null, "destination_label": .string(option.destinationLabel),
            "prepared_body": .string(option.preparedBody), "prepared_mentions_json": .string(PersonalInboxProtocol.encodeMentionsJSON(mentions)),
            "action_payload_json": .string("{}"), "referenced_sources_json": .string("[]"), "preconditions_json": .string("{}"),
        ])
        return proposalId
    }

    private func makeServer() throws -> SyntheticGenericServer {
        let server = SyntheticGenericServer(
            workspaceId: workspaceId, schema: try CoreApplicationSchema.bundled(), serviceNpub: serviceNpub, humanActorId: humanActorId, humanNpub: TestKeys.npub,
            cosActorId: cosActorId, cosNpub: cosNpub, cos2ActorId: cos2ActorId, cos2Npub: cos2Npub, intruderActorId: intruderActorId, intruderNpub: intruderNpub,
            strategyScopeId: strategyScopeId, strategyChannelId: strategyChannelId)
        // The viewer's DM display scope already exists, as on a workspace that has been opened before.
        let displayScope = try CoreCanonicalIds.directMessageScope(workspace: workspaceId, app: server.appNpub, viewer: TestKeys.npub)
        server.seedResource(displayScope, parent: nil, owner: humanActorId)
        server.seedResource(strategyScopeId, parent: nil, owner: humanActorId)
        server.seedRow(table: "scopes", id: displayScope, containerId: displayScope, createdByActorId: humanActorId, data: ["name": .string("Direct messages"), "kind": .string("dm")])
        return server
    }

    func testFreshReadinessSurvivesOfflineRecheckButIsRevokedWhenInstallationChanges() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let directory = temporaryDirectory()
        let first = try makeLifecycleRuntime(server: server, directory: directory, identity: identity)
        await first.pollTick()
        let returning = try makeLifecycleRuntime(server: server, directory: directory, identity: identity)
        let authority = returning.runtime.writeAuthority
        let remembered = try await returning.store.reader.rememberedWorkspaceWriteDeadline(boundary: returning.boundary, authority: authority)
        let deadline = try XCTUnwrap(remembered)
        returning.writeActivity.pause()
        returning.writeActivity.resume(until: deadline)

        server.offline = true
        do {
            try await returning.runtime.catchUp()
            XCTFail("The live validation should fail while offline")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        XCTAssertTrue(returning.writeActivity.usesRememberedDeadline)

        server.offline = false
        server.installationHashOverride = String(repeating: "a", count: 64)
        do {
            try await returning.runtime.catchUp()
            XCTFail("A changed manifest must stop the remembered write lease")
        } catch let error as FreshCoreError {
            XCTAssertEqual(error.code, "application_update_required")
        }
        XCTAssertFalse(returning.writeActivity.isEnabled)
        let cleared = try await returning.store.reader.rememberedWorkspaceWriteDeadline(boundary: returning.boundary, authority: authority)
        XCTAssertNil(cleared)
    }

    func testRuntimeCatchUpDrivesInboxThroughOutageReopenReadyProposalAndUncertainSelectionWithoutDuplicates() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let directory = temporaryDirectory()
        let channelId = try CoreCanonicalIds.personalInboxChannel(workspace: workspaceId, app: server.appNpub, ownerNpub: TestKeys.npub)

        // 1. Activation catch-up through the poll path, then online first use: provision with an explicit CoS/runtime and capture.
        var life = try makeLifecycleRuntime(server: server, directory: directory, identity: identity)
        await life.pollTick()
        XCTAssertGreaterThan(server.syncRequests, 0, "the real CoreApplicationRuntime journal ran")
        _ = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot")
        let first = try await enqueueCapture("Book the offsite venue", at: "2026-12-07T04:00:00.000Z", in: life)
        let firstReport = try await life.sender.run(onlyCaptureItemId: first.captureId, provisionIfMissing: true)
        XCTAssertNil(firstReport.error)
        XCTAssertEqual(firstReport.flushed, 1)
        XCTAssertNotNil(server.getRow("capture_items", first.captureId))
        let firstMention = server.tableRows("message_mentions").first { $0["message_id"]?.text == first.messageId }
        XCTAssertEqual(firstMention?["mentioned_actor_id"]?.text, cosActorId, "the capture carries the current CoS structured routing mention")

        // The projected system Inbox scope and private channel never appear as ordinary navigation.
        await life.pollTick()
        let keys = try PersonalInboxKeys(boundary: life.boundary)
        let scopes = try await life.store.reader.scopes(workspaceId: workspaceId)
        let channels = try await life.store.reader.channels(workspaceId: workspaceId)
        XCTAssertTrue(scopes.contains { $0.id == keys.scopeId } && channels.contains { $0.id == keys.channelId }, "the Inbox records are projected locally")
        XCTAssertTrue(SidebarNavigation.isPersonalInboxScope(try XCTUnwrap(scopes.first { $0.id == keys.scopeId })), "recognised by its canonical ID")
        XCTAssertTrue(SidebarNavigation.isPersonalInboxChannel(try XCTUnwrap(channels.first { $0.id == keys.channelId })))
        let groups = SidebarNavigation.groups(scopes: scopes, channels: channels, personalOrder: [])
        XCTAssertFalse(groups.contains { $0.id == keys.scopeId }, "no Inbox scope in navigation")
        XCTAssertFalse(groups.flatMap(\.channels).contains { $0.id == keys.channelId }, "no npub channel in navigation")
        XCTAssertTrue(groups.contains { $0.id == strategyScopeId } || !scopes.contains { $0.id == strategyScopeId }, "ordinary scopes remain")

        // 2. Transient outage while the workspace stays open: the capture is saved and visible immediately, the send is uncertain.
        server.offline = true
        let second = try await enqueueCapture("Draft the offsite agenda", at: "2026-12-07T04:05:00.000Z", in: life)
        let offlineReport = try await life.sender.run(onlyCaptureItemId: second.captureId)
        XCTAssertNotNil(offlineReport.error, "a transport failure is reported, not discarded")
        await life.sender.kick() // as AppModel.syncPersonalInbox does after every user run
        await life.engine.waitUntilIdle()
        let offlineStatus = await life.engine.snapshot
        XCTAssertNotNil(offlineStatus.errors[PersonalInboxSender.key], "the background failure is shown and backs off")
        let queued = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(queued.map(\.operationId), [second.operationId])
        XCTAssertEqual(queued.first?.state, "queued", "never attempted while the backend was unreachable")
        let offlineCards = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: [:])
        XCTAssertEqual(offlineCards.map(\.capture.id), [first.captureId, second.captureId], "FIFO by original capture time")
        XCTAssertTrue(offlineCards[1].isPendingOffline)
        await life.pollTick() // the poll fails during the outage and sends nothing
        XCTAssertNil(server.getRow("capture_items", second.captureId))

        // 3. The app closes and reopens while still offline: the queued capture survives with its exact operation.
        life = try makeLifecycleRuntime(server: server, directory: directory, identity: identity)
        let reopened = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(reopened.map(\.operationId), [second.operationId])
        let reopenedCards = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: [:])
        XCTAssertEqual(reopenedCards.count, 2)

        // 4. Network returns with the same workspace open and the Inbox screen not visible: only the core poll runs,
        //    and its completed catch-up bypasses the Inbox key's backoff.
        await life.sender.kick() // still offline: the reopened runtime records a failure and backs off this key
        await life.engine.waitUntilIdle()
        let backedOff = await life.engine.failureCount(PersonalInboxSender.key)
        XCTAssertGreaterThan(backedOff, 0)
        server.offline = false
        let transactionsBefore = server.transactions.count
        await life.pollTick()
        let drained = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(drained.count, 0, "the catch-up hook drained the outbox")
        XCTAssertEqual(server.getRow("messages", second.messageId)?["client_request_id"]?.text, second.operationId, "sent with its original operation ID")
        XCTAssertEqual(server.tableRows("capture_items").count, 2)
        XCTAssertEqual(server.transactions.count, transactionsBefore + 1, "exactly one capture transaction, no duplicate")
        await life.pollTick()
        XCTAssertEqual(server.transactions.count, transactionsBefore + 1, "a quiet poll adds no Inbox requests")

        // 5. The CoS publishes a proposal; the next journal catch-up projects it and the card becomes Ready offscreen.
        let proposalId = publishProposal(server: server, captureId: second.captureId, messageId: second.messageId, channelId: channelId)
        await life.pollTick()
        // Provenance is checked against the authority saved by the catch-up, before any separate members refresh has run.
        let projected = try await life.store.reader.directoryMembers(workspaceId: workspaceId)
        XCTAssertTrue(projected.isEmpty, "no typed members refresh ran in this lifecycle")
        let directoryMap: [String: String] = [:]
        let authorityDirectory = try await life.store.reader.personalInboxDirectory(workspaceId: workspaceId)
        XCTAssertEqual(authorityDirectory[cosActorId], cosNpub, "the catch-up saved the server authority directory")
        let readyCards = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        let ready = try XCTUnwrap(readyCards.first { $0.capture.id == second.captureId })
        XCTAssertEqual(ready.preparationState, .ready)
        XCTAssertEqual(ready.proposal?.id, proposalId)
        XCTAssertEqual(readyCards.map(\.capture.id), [first.captureId, second.captureId], "preparation never reorders cards")

        // 6. Immediate human-signed choice; the commit's response is lost, so the outcome is uncertain.
        let proposal = try XCTUnwrap(ready.proposal)
        let selectionOperation = UUID().uuidString.lowercased()
        let selectionPayload = PersonalInboxProtocol.encodeSelectionOutboxPayload(capture: ready.capture, proposal: proposal, option: proposal.options[0])
        let firstTap = try await life.store.writer.enqueuePersonalInboxSelection(
            workspaceId: workspaceId, captureItemId: second.captureId, processingGeneration: 1, operationId: selectionOperation, payloadJson: selectionPayload)
        let secondTap = try await life.store.writer.enqueuePersonalInboxSelection(
            workspaceId: workspaceId, captureItemId: second.captureId, processingGeneration: 1, operationId: UUID().uuidString.lowercased(), payloadJson: selectionPayload)
        XCTAssertTrue(firstTap)
        XCTAssertFalse(secondTap, "a second tap reuses the first operation")
        server.loseNextTxResponse = true
        let lost = try await life.sender.run(onlyCaptureItemId: second.captureId, hydrate: false)
        XCTAssertNotNil(lost.error)
        let uncertain = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(uncertain.map(\.operationId), [selectionOperation])
        XCTAssertEqual(uncertain.first?.state, "uncertain", "an unknown outcome is not a failure")
        let submitting = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        XCTAssertEqual(submitting.first { $0.capture.id == second.captureId }?.preparationState, .submitting)
        let destinationMessages = server.tableRows("messages").filter { $0["container_id"]?.text == strategyChannelId }
        XCTAssertEqual(destinationMessages.count, 1, "the destination was committed once before the response was lost")

        // 7. The next lifecycle catch-up replays the frozen transaction; the capture becomes Processed with no second destination.
        await life.pollTick()
        let afterReplay = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: true)
        XCTAssertTrue(afterReplay.isEmpty)
        XCTAssertEqual(server.tableRows("messages").filter { $0["container_id"]?.text == strategyChannelId }.count, 1)
        XCTAssertEqual(server.tableRows("capture_selections").map { $0["operation_id"]?.text }, [selectionOperation])
        let active = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        XCTAssertEqual(active.map(\.capture.id), [first.captureId])
        let processed = try await life.store.reader.personalInboxProcessedCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: directoryMap)
        XCTAssertEqual(processed.map(\.capture.id), [second.captureId])
        XCTAssertEqual(processed.first?.handoff?.destinationChannelId, strategyChannelId)
        XCTAssertEqual(processed.first?.selection?.selectedOutgoingBody, proposal.options[0].preparedBody, "the exact selected bytes are retained")
    }

    func testClosedWritesOrLockedIdentityKeepInboxQueuedUntilTheLifecycleReopensThem() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        await life.pollTick()
        let capture = try await enqueueCapture("Call the venue", at: "2026-12-07T05:00:00.000Z", in: life)

        life.writeActivity.pause()
        let closed = try await life.sender.run(onlyCaptureItemId: capture.captureId, provisionIfMissing: true)
        XCTAssertTrue(closed.skipped)
        XCTAssertTrue(server.transactions.isEmpty, "nothing is sent while writes are closed")

        life.writeActivity.resume()
        await identity.lock()
        await life.sender.kickIfNeeded(force: true)
        await life.engine.waitUntilIdle()
        XCTAssertTrue(server.transactions.isEmpty, "a locked identity never signs")
        let stillQueued = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(stillQueued.first?.state, "queued")
    }

    func testInboxFailureDuringCatchUpStaysOnItsOwnKeyAndNeverPausesWorkspaceSync() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        await life.pollTick()
        _ = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot")
        _ = try await life.sender.run() // hydrate once, so the next catch-up kicks only for queued work
        let capture = try await enqueueCapture("Renew the domain", at: "2026-12-07T06:00:00.000Z", in: life)

        server.denyDestinationTx = true // the next transaction is refused with 403
        await life.pollTick()

        try await life.runtime.catchUp() // workspace sync itself still succeeds
        XCTAssertTrue(life.writeActivity.isEnabled, "an Inbox failure never closes the workspace's writes")
        let status = await life.engine.snapshot
        XCTAssertNotNil(status.errors[PersonalInboxSender.key], "the recoverable Inbox error is recorded on its own key")
        XCTAssertNil(status.errors["core-journal"])
        XCTAssertTrue(status.connectionFailures.isEmpty, "a refused Inbox write is not a connection failure")
        let failed = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: true)
        XCTAssertEqual(failed.map(\.operationId), [capture.operationId])
        XCTAssertEqual(failed.first?.state, "failed")
        XCTAssertNotNil(failed.first?.errorMessage)
        let cards = try await life.store.reader.personalInboxActiveCards(try PersonalInboxKeys(workspaceId: workspaceId, appNpub: server.appNpub, ownerNpub: TestKeys.npub), memberNpubsByActorId: [:])
        XCTAssertEqual(cards.map(\.capture.id), [capture.captureId], "the capture is kept for retry")

        // A user Retry sends the same operation once the refusal is resolved.
        let retried = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertNil(retried.error)
        XCTAssertEqual(server.getRow("messages", capture.messageId)?["client_request_id"]?.text, capture.operationId)
    }

    func testForeignOwnedMisparentedOrInheritingCanonicalInboxNeverReceivesCaptures() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        await life.pollTick()
        let keys = try PersonalInboxKeys(boundary: life.boundary)
        server.seedResource(keys.scopeId, parent: nil, owner: humanActorId, allowMemberPrivateChildren: true)
        server.seedRow(table: "scopes", id: keys.scopeId, containerId: keys.scopeId, createdByActorId: humanActorId, data: ["name": .string("Inbox"), "kind": .string("custom")])
        let capture = try await enqueueCapture("Private thought", at: "2026-12-07T07:00:00.000Z", in: life)

        // Another member pre-created the canonical channel (readable to the viewer) and a binding claiming the viewer.
        server.seedResource(keys.channelId, parent: keys.scopeId, owner: intruderActorId)
        server.seedRow(table: "inbox_bindings", id: keys.bindingId, containerId: keys.channelId, createdByActorId: intruderActorId, data: [
            "owner_actor_id": .string(humanActorId), "owner_npub": .string(TestKeys.npub), "inbox_scope_id": .string(keys.scopeId),
            "assigned_cos_actor_id": .string(intruderActorId), "assigned_cos_npub": .string(intruderNpub), "assignment_revision": .string("1"),
            "runtime_kind": .string("autopilot"), "provisioning_state": .string("active"),
        ])
        func attempt(_ expected: String, _ note: String) async throws {
            let report = try await life.sender.run(onlyCaptureItemId: capture.captureId, provisionIfMissing: true)
            XCTAssertTrue(report.error?.contains(expected) == true, "\(note): \(report.error ?? "no error")")
            XCTAssertTrue(server.tableRows("capture_items").isEmpty, "\(note): no capture reached the channel")
            XCTAssertTrue(server.tableRows("messages").filter { $0["container_id"]?.text == keys.channelId }.isEmpty)
            let binding = try await life.store.reader.personalInboxBinding(keys)
            XCTAssertNil(binding, "\(note): the binding is never adopted locally")
            let queued = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
            XCTAssertEqual(queued.map(\.operationId), [capture.operationId], "\(note): the thought stays queued on this device")
        }
        try await attempt("inbox_channel_foreign_owner", "foreign-owned channel")

        // The viewer owns the channel but the binding row was created by someone else.
        server.seedResource(keys.channelId, parent: keys.scopeId, owner: humanActorId)
        try await attempt("inbox_binding_foreign", "foreign-created binding")

        // A correctly created binding, but the channel sits under another scope or inherits permissions.
        server.seedRow(table: "inbox_bindings", id: keys.bindingId, containerId: keys.channelId, createdByActorId: humanActorId, data: [
            "owner_actor_id": .string(humanActorId), "owner_npub": .string(TestKeys.npub), "inbox_scope_id": .string(keys.scopeId),
            "assignment_revision": .string("0"), "provisioning_state": .string("unassigned"),
        ])
        server.seedResource(keys.channelId, parent: strategyScopeId, owner: humanActorId)
        try await attempt("inbox_channel_parent_mismatch", "unexpected parent")
        server.seedResource(keys.channelId, parent: keys.scopeId, owner: humanActorId, inherit: [.string("read")])
        try await attempt("inbox_channel_inherits_permissions", "inherited readers")

        // Direct grants to anyone but the owner and the assigned CoS, or CoS manage, are refused.
        server.seedResource(keys.channelId, parent: keys.scopeId, owner: humanActorId)
        server.setGrants(keys.channelId, [.object(["principal_type": .string("actor"), "principal_id": .string(intruderActorId), "read": .bool(true), "write": .bool(false), "manage": .bool(false)])])
        try await attempt("inbox_channel_unexpected_grants", "third-party reader grant")
        server.setGrants(keys.channelId, [.object(["principal_type": .string("workspace"), "principal_id": .string(workspaceId), "read": .bool(true), "write": .bool(false), "manage": .bool(false)])])
        try await attempt("inbox_channel_unexpected_grants", "workspace-wide grant")

        // Once the server proves a private child owned by the viewer, the same queued operation is sent once.
        server.setGrants(keys.channelId, [.object(["principal_type": .string("actor"), "principal_id": .string(humanActorId), "read": .bool(true), "write": .bool(true), "manage": .bool(true)])])
        let report = try await life.sender.run(onlyCaptureItemId: capture.captureId)
        XCTAssertNil(report.error)
        XCTAssertEqual(server.getRow("messages", capture.messageId)?["client_request_id"]?.text, capture.operationId)
    }

    func testExplicitAssignmentAcceptsTheEnrolledAgentsExistingGrantButNoOtherPrincipal() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        await life.pollTick()
        let unassigned = try await life.sender.inbox.assignChiefOfStaff(agentNpub: nil, displayName: nil, runtimeKind: nil)
        XCTAssertNil(unassigned.assignedCosNpub)
        // Agent enrolment on the Inbox channel already gave the agent a contributor grant before the binding names it.
        server.setGrants(unassigned.channelId, [.object(["principal_type": .string("actor"), "principal_id": .string(cosActorId), "read": .bool(true), "write": .bool(true), "manage": .bool(false)])])
        let assigned = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot")
        XCTAssertEqual(assigned.assignedCosNpub, cosNpub)
        XCTAssertEqual(server.grantsByResource[unassigned.channelId]?.compactMap { $0["principal_id"]?.text }, [cosActorId])

        // Reassigning to an agent that is enrolled but unassigned is accepted; a manage grant or another principal is not.
        server.setGrants(unassigned.channelId, [
            .object(["principal_type": .string("actor"), "principal_id": .string(cosActorId), "read": .bool(true), "write": .bool(true), "manage": .bool(false)]),
            .object(["principal_type": .string("actor"), "principal_id": .string(cos2ActorId), "read": .bool(true), "write": .bool(false), "manage": .bool(false)]),
        ])
        let reassigned = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cos2Npub, displayName: "Nova", runtimeKind: "autopilot")
        XCTAssertEqual(reassigned.assignedCosNpub, cos2Npub)
        XCTAssertEqual(server.grantsByResource[unassigned.channelId]?.compactMap { $0["principal_id"]?.text }, [cos2ActorId], "the old CoS is revoked")
        server.setGrants(unassigned.channelId, [
            .object(["principal_type": .string("actor"), "principal_id": .string(cos2ActorId), "read": .bool(true), "write": .bool(true), "manage": .bool(false)]),
            .object(["principal_type": .string("actor"), "principal_id": .string(intruderActorId), "read": .bool(true), "write": .bool(false), "manage": .bool(false)]),
        ])
        do { _ = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot"); XCTFail("expected refusal") }
        catch let error as PersonalInboxValidationError { XCTAssertEqual(error.code, "inbox_channel_unexpected_grants") }
    }

    /// Only Settings can change the binding, even when the locally selected agent is valid.
    func testSenderPreservesNewerBindingAndOnlyExplicitSettingsCanClear() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        let keys = try PersonalInboxKeys(boundary: life.boundary)
        let preferences = PreferenceTower(workspace: workspaceId)
        preferences.key = WorkspaceSync.personalChiefKey
        preferences.loseResponse = false
        let sync = WorkspaceSync(store: life.store, engine: life.engine, identity: identity, transport: StubTransport(preferences.handle), boundary: life.boundary)
        let sender = PersonalInboxSender(engine: life.engine, inbox: life.sender.inbox, writeActivity: life.writeActivity, personalSync: sync)
        try await life.store.writer.replaceMembers(workspaceId: workspaceId, [
            MemberRecord(workspaceId: workspaceId, actorId: cosActorId, npub: cosNpub, kind: "agent", displayName: "Rick")
        ])
        func binding() async throws -> PersonalInboxBinding? { try await life.store.reader.personalInboxBinding(keys) }
        func derived() async throws -> PersonalInboxChiefOfStaff { await sender.derivedChiefOfStaff(binding: try await binding()) }
        func activeIds() async throws -> [String] { try await life.store.reader.personalInboxActiveCards(keys, memberNpubsByActorId: [:]).map(\.capture.id) }

        let capture = try await enqueueCapture("Captured before any assignment", at: "2026-12-01T08:00:00Z", in: life)

        // Unknown assignment: the capture is sent unassigned; nothing is asked or invented.
        var cos = try await derived()
        XCTAssertFalse(cos.isAssigned)
        let firstReport = try await sender.run(provisionIfMissing: true)
        let first = try await binding()
        XCTAssertNotNil(first, "provisioned unassigned: \(String(describing: firstReport.error))")
        XCTAssertNil(first?.assignedCosNpub)

        // Explicit Settings assignment updates both the preference and the binding.
        _ = try await sync.personalChief(life.boundary, choice: cosNpub, expected: 0, settingsInbox: sender)
        cos = try await derived()
        XCTAssertEqual(cos.npub, cosNpub)
        XCTAssertEqual(cos.displayName, "Rick")
        XCTAssertNil(cos.runtimeKind, "no runtime is invented; that is a connection problem")
        let reconcileReport = try await sender.run()
        let reconciled = try await binding()
        XCTAssertEqual(reconciled?.assignedCosNpub, cosNpub, "report: \(reconcileReport)")
        XCTAssertNil(reconciled?.runtimeKind)
        let ids = try await activeIds()
        XCTAssertEqual(ids, [capture.captureId])

        // Another device has bound Nova while Rick remains a valid directory member.
        let newer = try await sender.inbox.assignChiefOfStaff(agentNpub: cos2Npub, displayName: "Nova", runtimeKind: "cloud")
        let queued = try await enqueueCapture("Hold for verification", at: "2026-12-01T08:01:00Z", in: life)
        for value in [cosNpub, nil] {
            preferences.value = value
            preferences.version = value == nil ? 0 : 1
            let held = try await sender.run()
            XCTAssertEqual(held.flushed, 0)
            XCTAssertEqual(held.remaining, 1)
            let preserved = try await binding()
            XCTAssertEqual(preserved?.assignedCosNpub, cos2Npub)
            XCTAssertEqual(preserved?.assignmentRevision, newer.assignmentRevision)
        }
        _ = try await sync.personalChief(life.boundary, choice: cosNpub, expected: 0, settingsInbox: sender)

        // Connect after enrolment is runtime-only: Autopilot is recorded for the SAME agent; it never reselects.
        let connected = try await sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot")
        XCTAssertEqual(connected.assignedCosNpub, cosNpub)
        XCTAssertEqual(connected.runtimeKind, "autopilot")
        cos = try await derived()
        XCTAssertEqual(cos.runtimeKind, "autopilot")
        _ = try await sender.run()
        let stillRick = try await binding()
        XCTAssertEqual(stillRick?.assignedCosNpub, cosNpub)

        // A cache miss leaves the binding exactly as it is; only an explicit Settings unassignment unassigns the Inbox.
        try await life.store.writer.setState(WorkspaceSync.personalChiefKey + ":" + life.boundary.id, nil)
        _ = try await sender.run()
        let unknown = try await binding()
        XCTAssertEqual(unknown?.assignedCosNpub, cosNpub)
        _ = try await sync.personalChief(life.boundary, choice: "", expected: 1, settingsInbox: sender)
        _ = try await sender.run()
        let unassigned = try await binding()
        XCTAssertNil(unassigned?.assignedCosNpub)

        let idsAfter = try await activeIds()
        XCTAssertEqual(Set(idsAfter), [capture.captureId, queued.captureId])
    }

    func testSettingsRetryFinishesExplicitRevokeAfterFailureOrLostResponseAndDropsSupersededIntent() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        let keys = try PersonalInboxKeys(boundary: life.boundary)
        let preferences = PreferenceTower(workspace: workspaceId)
        preferences.key = WorkspaceSync.personalChiefKey
        preferences.loseResponse = false
        let sync = WorkspaceSync(store: life.store, engine: life.engine, identity: identity,
                                 transport: StubTransport(preferences.handle), boundary: life.boundary)
        let sender = PersonalInboxSender(engine: life.engine, inbox: life.sender.inbox, writeActivity: life.writeActivity, personalSync: sync)
        try await life.store.writer.replaceMembers(workspaceId: workspaceId, [
            MemberRecord(workspaceId: workspaceId, actorId: cosActorId, npub: cosNpub, kind: "agent", displayName: "Rick")
        ])
        let boundary = life.boundary
        let model = await MainActor.run {
            PersonalChiefSettingsModel(sync: sync, boundary: boundary, inbox: { sender }, isCurrent: { true })
        }
        func grants() -> [String] { server.grantsByResource[keys.channelId]?.compactMap { $0["principal_id"]?.text } ?? [] }
        await model.refresh()
        for failure in ["binding", "preference", "superseded"] {
            await model.save(cosNpub)
            XCTAssertEqual(grants(), [cosActorId])
            if failure == "preference" {
                preferences.loseResponse = true
            } else {
                server.failRowStatusByKey["inbox_bindings:\(keys.bindingId)"] = 500
            }
            await model.save("")
            let failureMessage = await model.personalError
            XCTAssertNotNil(failureMessage)
            XCTAssertEqual(preferences.value, "")
            XCTAssertEqual(grants(), [cosActorId])
            server.failRowStatusByKey.removeAll()
            let mutationCount = preferences.mutations.count
            await model.refresh()
            XCTAssertEqual(preferences.mutations.count, mutationCount)
            XCTAssertEqual(grants(), [cosActorId])
            let saved = try await sync.cachedChief(life.boundary)
            if failure == "preference" {
                XCTAssertEqual(saved.pending?.value, "")
            } else {
                XCTAssertEqual(saved.bindingIntent?.value, "")
                XCTAssertEqual(grants(), [cosActorId])
            }
            if failure == "superseded" {
                preferences.version += 1 // Same empty value, newer revision from another device.
                await model.retry()
                let conflict = await model.personalError
                XCTAssertNotNil(conflict)
            }
            await model.retry()
            let retried = await model.preference
            let retryError = await model.personalError
            XCTAssertNil(retryError)
            XCTAssertNil(retried.pending)
            XCTAssertNil(retried.bindingIntent)
            XCTAssertEqual(grants(), failure == "superseded" ? [cosActorId] : [])
            if failure == "preference" { XCTAssertEqual(preferences.mutations.last, saved.pending?.id) }
        }
    }

    func testRetryPreparesAFailedCaptureAgainOnceAndNeverAdvancesStaleConflictingOrPendingCaptures() async throws {
        let server = try makeServer()
        let identity = try await makeIdentity()
        let life = try makeLifecycleRuntime(server: server, directory: temporaryDirectory(), identity: identity)
        await life.pollTick()
        let binding = try await life.sender.inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: "Rick", runtimeKind: "autopilot")
        let capture = try await enqueueCapture("Plan the retreat", at: "2026-12-07T08:00:00.000Z", in: life)
        _ = try await life.sender.run(onlyCaptureItemId: capture.captureId, provisionIfMissing: true)
        let original = try XCTUnwrap(server.getRow("capture_items", capture.captureId))
        // One row per (capture, generation, assignment, producer), as the manifest's unique key requires; status changes update it.
        var preparationIds: [Int: String] = [:]
        func preparation(_ generation: Int, status: String, lease: String = "2026-01-01T00:00:00Z") {
            let id = preparationIds[generation] ?? UUID().uuidString.lowercased(); preparationIds[generation] = id
            let version = (server.getRow("capture_preparations", id)?["row_version"]?.text).flatMap(Int.init).map { $0 + 1 } ?? 1
            server.seedRow(table: "capture_preparations", id: id, containerId: binding.channelId, createdByActorId: cosActorId, data: [
                "capture_item_id": .string(capture.captureId), "processing_generation": .string(String(generation)), "source_row_version": .string("1"),
                "assignment_revision": .string("1"), "assigned_producer_actor_id": .string(cosActorId), "assigned_producer_npub": .string(cosNpub),
                "runtime_kind": .string("autopilot"), "status": .string(status), "attempt_operation_id": .string(UUID().uuidString.lowercased()),
                "lease_expires_at": .string(lease), "coverage_json": .string("{}"),
            ], rowVersion: String(version))
        }
        func retry(_ generation: Int64) async throws -> Bool {
            let op = UUID().uuidString.lowercased()
            let payload = String(decoding: try CoreJSON.object(["capture_item_id": .string(capture.captureId), "processing_generation": .string(String(generation))]).canonicalData(), as: UTF8.self)
            return try await life.store.writer.enqueuePersonalInboxRetry(workspaceId: workspaceId, captureItemId: capture.captureId, processingGeneration: generation, operationId: op, payloadJson: payload)
        }
        func generation() -> String? { server.getRow("capture_items", capture.captureId)?["processing_generation"]?.text }

        // A failed preparation is prepared again under the next generation; the original capture fields are untouched.
        preparation(1, status: "failed")
        let firstTap = try await retry(1), secondTap = try await retry(1)
        XCTAssertTrue(firstTap); XCTAssertFalse(secondTap, "a double tap records one operation")
        var before = server.transactions.count
        let advanced = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertNil(advanced.error)
        XCTAssertEqual(generation(), "2"); XCTAssertEqual(server.transactions.count, before + 1)
        let row = try XCTUnwrap(server.getRow("capture_items", capture.captureId))
        for field in ["source_message_id", "source_thread_id", "source_row_version", "captured_at"] { XCTAssertEqual(row[field], original[field], field) }
        XCTAssertEqual(row["active_proposal_id"], .null)

        // A stale request from another device for generation 1 refreshes instead of advancing again.
        before = server.transactions.count
        _ = try await retry(1)
        _ = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertEqual(generation(), "2"); XCTAssertEqual(server.transactions.count, before)

        // An active, unexpired preparation is not prepared again.
        preparation(2, status: "preparing", lease: "2099-01-01T00:00:00Z")
        _ = try await retry(2)
        _ = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertEqual(generation(), "2"); XCTAssertEqual(server.transactions.count, before)

        // A lost answer replays the same operation: exactly one advance.
        preparation(2, status: "failed")
        let lostTap = try await retry(2)
        XCTAssertTrue(lostTap)
        server.loseNextTxResponse = true
        let lost = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId, hydrate: false)
        XCTAssertNotNil(lost.error)
        let uncertain = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId)
        XCTAssertEqual(uncertain.map(\.kind), ["retry"]); XCTAssertEqual(uncertain.first?.state, "uncertain")
        _ = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertEqual(generation(), "3"); XCTAssertEqual(server.transactions.count, before + 1)

        // A concurrent change (CAS conflict) reconciles without a bump.
        preparation(3, status: "expired")
        _ = try await retry(3)
        server.forceRowConflictOnNextTx = true
        _ = try await life.sender.run(includeFailed: true, onlyCaptureItemId: capture.captureId)
        XCTAssertEqual(generation(), "3")
        let afterConflict = try await life.store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: true)
        XCTAssertTrue(afterConflict.isEmpty)

        // A queued choice or an unsent offline capture is reconciled with its own operation, never re-prepared.
        let selectionQueued = try await life.store.writer.enqueuePersonalInboxSelection(workspaceId: workspaceId, captureItemId: capture.captureId,
                                                                                         processingGeneration: 3, operationId: UUID().uuidString.lowercased(), payloadJson: "{}")
        XCTAssertTrue(selectionQueued)
        let refusedForSelection = try await retry(3)
        XCTAssertFalse(refusedForSelection)
        server.offline = true
        let offline = try await enqueueCapture("Unsent thought", at: "2026-12-07T08:30:00.000Z", in: life)
        let payload = String(decoding: try CoreJSON.object(["capture_item_id": .string(offline.captureId), "processing_generation": .string("1")]).canonicalData(), as: UTF8.self)
        let refusedOffline = try await life.store.writer.enqueuePersonalInboxRetry(workspaceId: workspaceId, captureItemId: offline.captureId, processingGeneration: 1,
                                                                                  operationId: UUID().uuidString.lowercased(), payloadJson: payload)
        XCTAssertFalse(refusedOffline)
    }
}
