import Foundation
@testable import AmbulandoCore

/// A stateful, in-process stand-in for the NStack App Data v5 routes of ONE workspace on ONE Tower origin. It follows the
/// documented contract (docs/contract/app-data-v5.md): CAS with decimal-string versions, neutral 404, receipts keyed by client
/// mutation id and request hash, tombstones, keyset query pages, a bounded snapshot followed by deltas, and atomic batches.
/// No network is touched; every request is recorded.
final class FakeAppDataTower: @unchecked Sendable {
    enum Injection: Equatable {
        case status(Int, String)
        /// Commit the write but answer with a transport failure, like a lost response.
        case dropResponseAfterCommit
    }

    let origin: String, workspaceId: String, appNpub: String
    let actorId = "a942733d-a8b4-44d2-b18f-6a1ef8c1f4d9"
    private let lock = NSLock()
    private(set) var requests: [(method: String, path: String, body: [String: Any]?)] = []
    private var rows: [String: [String: [String: Any]]] = [:]
    private var receipts: [String: (hash: String, result: [String: Any])] = [:]
    private var journal: [(position: Int, table: String, row: [String: Any])] = []
    private var position = 0
    private var injections: [(match: String, injection: Injection)] = []
    private var clock = 0
    /// What `GET …/capabilities` answers.
    enum CapabilityMode: Equatable {
        case ready, notInstalled, neutral, notReady, unverifiedBinding, manifestMismatch(String), transient(String)
    }
    var capabilityMode: CapabilityMode = .ready
    var manifestSha256 = AppDataRelease.manifestSha256
    /// The approved manifest version in storage. At 2 a header-2 request is served the release 2 profile and anything else the legacy one.
    var storageVersion = 1
    /// The profile header of every request, in order (nil when absent).
    private(set) var profileHeaders: [String?] = []
    /// A server that predates profile negotiation: it ignores the header and serves its one manifest.
    var predatesNegotiation = false
    /// What the release 2 read profile reports about itself.
    var readProfileVerified = true
    /// A server that refuses an explicit request for release 2 although its storage says it could serve it.
    var rejectsProfileTwo = false
    /// The storage manifest digest reported at storage version 3 (default: the reviewed storage-3 digest).
    var storageShaOverride: String?
    /// Source-revision snapshot pages per parent id (each page a ready JSON body), served at `sources/<alias>/snapshot` for the selection header.
    var snapshotPages: [String: [Data]] = [:]
    /// A refusal for a parent's snapshot (status, code).
    var snapshotRefusals: [String: (Int, String)] = [:]
    var snapshotHeader = "3"
    /// Tables this workspace serves. Anything else answers the neutral 404.
    var served: Set<String>
    var snapshotRowLimit = 2000
    var queryPageCap = 200
    var resetNextSync = false

    init(origin: String, workspaceId: String, appNpub: String, served: Set<String> = [AppDataFamily.resourceViewState.table]) {
        self.origin = origin; self.workspaceId = workspaceId; self.appNpub = appNpub; self.served = served
    }

    /// The workspace has no registration or approved manifest: capabilities says `not_installed` and no table answers.
    func uninstall() { capabilityMode = .notInstalled; served = [] }

    func inject(_ injection: Injection, matching path: String) { lock.withLock { injections.append((path, injection)) } }

    var recorded: [(method: String, path: String, body: [String: Any]?)] { lock.withLock { requests } }
    func rowsOf(_ table: String) -> [[String: Any]] { lock.withLock { (rows[table] ?? [:]).values.sorted { ($0["id"] as! String) < ($1["id"] as! String) } } }
    func requestCount(_ method: String? = nil) -> Int { recorded.filter { method == nil || $0.method == method }.count }

    /// Another device's write (no receipt, no CAS), for conflict tests.
    @discardableResult
    func external(_ table: String, id: String, data: [String: Any], deleted: Bool = false) -> [String: Any] {
        lock.withLock {
            var row = rows[table]?[id] ?? baseRow(id: id, version: 0)
            for (k, v) in data { row[k] = v }
            row["row_version"] = String((Int(row["row_version"] as! String) ?? 0) + 1)
            row["updated_at"] = stamp()
            if deleted { row["deleted_at"] = stamp() }
            rows[table, default: [:]][id] = row
            position += 1; journal.append((position, table, row))
            return row
        }
    }

    private func stamp() -> String { clock += 1; return String(format: "2026-11-02T10:00:%02d.000000+00:00", clock % 60) }

    private func baseRow(id: String, version: Int) -> [String: Any] {
        ["id": id, "workspace_id": workspaceId, "row_version": String(version), "created_at": "2026-11-01T10:00:00.000000+00:00", "created_by_actor_id": actorId,
         "updated_at": "2026-11-01T10:00:00.000000+00:00", "updated_by_actor_id": actorId, "deleted_at": NSNull(), "container_id": NSNull()]
    }

    func handler() -> StubTransport.Handler {
        { [self] request in try handle(request) ?? (404, ["code": "unavailable"]) }
    }

    /// Nil when the request is not addressed to this origin/workspace/app.
    func handle(_ request: URLRequest) throws -> (Int, Any)? {
        guard let url = request.url, url.absoluteString.hasPrefix(origin), url.path.hasPrefix("/api/v5/workspaces/") else { return nil }
        let prefix = "/api/v5/workspaces/\(workspaceId)/apps/\(appNpub)/"
        guard url.path.hasPrefix(prefix) else { return (404, ["code": "unavailable"]) }
        let suffix = String(url.path.dropFirst(prefix.count)), method = request.httpMethod ?? "GET"
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return try lock.withLock {
            requests.append((method, url.path, body))
            let header = request.value(forHTTPHeaderField: AppDataTransport.profileHeader)
            profileHeaders.append(header)
            let answersBeforeProfiles: Bool = { switch capabilityMode { case .notInstalled, .neutral, .transient: return true; default: return false } }()
            if suffix.hasPrefix("sources/") {
                guard header == snapshotHeader, method == "POST", let parent = body?["parent_id"] as? String, let pages = snapshotPages[parent] else { return (404, ["code": "unavailable"]) }
                if let refusal = snapshotRefusals[parent] { return (refusal.0, ["code": refusal.1]) }
                let index = (body?["after"] as? String).flatMap { Int($0.dropFirst()) } ?? 0
                guard index < pages.count else { return (409, ["code": "cursor_invalid"]) }
                return (200, try JSONSerialization.jsonObject(with: pages[index]))
            }
            if predatesNegotiation || answersBeforeProfiles { readProfile = 1 }
            else {
                if let header, !["1", "2", "3"].contains(header) { return (400, ["code": "unsupported_read_profile"]) }
                if let header, Int(header)! > storageVersion || rejectsProfileTwo && header == "2" { return (409, ["code": "unsupported_read_profile"]) }
                readProfile = Int(header ?? "") ?? 1
            }
            if let i = injections.firstIndex(where: { url.path.contains($0.match) }) {
                let (_, injection) = injections.remove(at: i)
                switch injection {
                case .status(let status, let code): return (status, ["code": code])
                case .dropResponseAfterCommit:
                    _ = try route(method, suffix, body)
                    throw URLError(.networkConnectionLost)
                }
            }
            return try route(method, suffix, body)
        }
    }

    /// The profile of the request being served. Release 1 sees only the legacy table.
    private var readProfile = 1

    private func table(_ name: String) -> AppDataFamily? {
        guard served.contains(name), readProfile >= 2 || name == AppDataFamily.resourceViewState.table else { return nil }
        return AppDataFamily.forTable(name)
    }

    private func capabilities() -> (Int, Any) {
        func table(_ name: String = "resource_view_states", verified: Bool = true, state: String = "active") -> [String: Any] {
            ["name": name, "profile": "MR", "key_scope": "actor", "policy_mode": "owner_only", "binding": ["state": state, "verified": verified]]
        }
        let release2 = readProfile >= 2
        func body(ready: Bool = true, sha: String? = nil, tables: [[String: Any]]? = nil) -> [String: Any] {
            var answer: [String: Any] = ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": readProfile >= 3 ? "3" : release2 ? "2" : "1",
             "manifest_sha256": sha ?? (readProfile >= 3 ? AppDataProfile.draft3.manifestSha256 : release2 ? AppDataProfile.v53.manifestSha256 : manifestSha256), "ready": ready,
             "tables": tables ?? (release2 ? [table(), table("file_resource_view_states")] : [table()]),
             "limits": ["snapshot": ["max_rows": snapshotRowLimit, "max_bytes": 8_000_000], "batch": ["max_ops": 100]], "features": ["atomic_batch"]]
            if storageVersion >= 2, !predatesNegotiation {
                answer["storage_manifest_version"] = String(storageVersion)
                answer["storage_manifest_sha256"] = storageVersion >= 3 ? (storageShaOverride ?? AppDataCompatibility.storage3Sha256) : AppDataProfile.v53.manifestSha256
                answer["read_profile"] = ["version": readProfile >= 3 ? "3" : release2 ? "2" : "1", "verified": release2 ? readProfileVerified : true, "selection": "x-nstack-app-data-manifest-version"]
                answer["features"] = ["manifest_read_profiles_v1", "atomic_batch"]
            }
            return answer
        }
        switch capabilityMode {
        case .ready: return (200, body())
        case .notInstalled: return (404, ["code": "not_installed"])
        case .neutral: return (404, ["code": "unavailable"])
        case .notReady: return (200, body(ready: false))
        case .unverifiedBinding: return (200, body(ready: true, tables: [table(verified: false)]))
        case .manifestMismatch(let sha): return (200, body(sha: sha))
        case .transient(let code): return (503, ["code": code])
        }
    }

    private func route(_ method: String, _ suffix: String, _ body: [String: Any]?) throws -> (Int, Any) {
        if suffix == "capabilities", method == "GET" { return capabilities() }
        if suffix == "sync", method == "POST" { return sync(body ?? [:]) }
        if suffix == "batch", method == "POST" { return batch(body ?? [:]) }
        let parts = suffix.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "tables", table(parts[1]) != nil else { return (404, ["code": "unavailable"]) }
        let name = parts[1]
        if parts[2] == "query", method == "POST" { return query(name, body ?? [:]) }
        guard parts[2] == "rows", parts.count == 4 else { return (404, ["code": "unavailable"]) }
        let key = parts[3]
        if method == "GET" { if let r = rows[name]?[key], r["deleted_at"] is NSNull { return (200, ["row": r]) }; return (404, ["code": "unavailable"]) }
        let kind = ["POST": "insert", "PATCH": "update", "DELETE": "delete"][method]
        guard let kind, let body, let mutation = body["client_mutation_id"] as? String else { return (404, ["code": "unavailable"]) }
        let hash = AppDataCodec.canonicalJSON([method, name, key, body])
        if let receipt = receipts[mutation] {
            guard receipt.hash == hash else { return (409, ["code": "mutation_id_reused"]) }
            var replay = receipt.result; replay["replayed"] = true; return (200, replay)
        }
        switch apply(name, key, kind, body) {
        case .conflict(let payload): return (409, payload)
        case .constraint: return (422, ["code": "constraint_violation"])
        case .refused(let code): return (409, ["code": code])
        case .row(let row):
            let result: [String: Any] = ["status": "committed", "client_mutation_id": mutation, "row": row, "replayed": false]
            receipts[mutation] = (hash, result)
            return (200, result)
        }
    }

    private enum Applied { case row([String: Any]), conflict([String: Any]), constraint, refused(String) }

    private static let natural: [String: [String]] = ["resource_view_states": ["resource_type", "resource_id"], "file_resource_view_states": ["resource_type", "resource_id"]]

    private func apply(_ name: String, _ key: String, _ kind: String, _ body: [String: Any]) -> Applied {
        let expected = body["expected_row_version"] as? String ?? "0"
        let current = rows[name]?[key]
        let live = current.flatMap { $0["deleted_at"] is NSNull ? $0 : nil }
        switch kind {
        case "insert":
            if let current { return .conflict(["conflict": true, "row_version": current["row_version"]!, "row": live as Any]) }
            let data = body["data"] as? [String: Any] ?? [:]
            if let columns = Self.natural[name], (rows[name] ?? [:]).values.contains(where: { r in r["deleted_at"] is NSNull && columns.allSatisfy { "\(r[$0] ?? "")" == "\(data[$0] ?? "")" } }) { return .constraint }
            var row = baseRow(id: key, version: 1)
            for (k, v) in data { row[k] = v }
            row["created_at"] = stamp(); row["updated_at"] = row["created_at"]
            rows[name, default: [:]][key] = row
            position += 1; journal.append((position, name, row))
            return .row(row)
        default:
            guard var row = live else { return .conflict(["conflict": true, "row_version": "0", "row": NSNull()]) }
            guard row["row_version"] as? String == expected else { return .conflict(["conflict": true, "row_version": row["row_version"]!, "row": row]) }
            let patch = body["data"] as? [String: Any] ?? [:]
            // Declared `monotonic: increase`: a smaller watermark is refused, not a CAS conflict.
            if name.hasSuffix("resource_view_states"), let next = patch["viewed_activity_version"] as? String, let new = Int64(next), let old = Int64(row["viewed_activity_version"] as? String ?? "0"), new < old {
                return .refused("monotonic_violation")
            }
            for (k, v) in patch { row[k] = v }
            row["row_version"] = String((Int(expected) ?? 0) + 1); row["updated_at"] = stamp()
            if kind == "delete" { row["deleted_at"] = stamp() }
            rows[name, default: [:]][key] = row
            position += 1; journal.append((position, name, row))
            return .row(row)
        }
    }

    private func batch(_ body: [String: Any]) -> (Int, Any) {
        guard let mutation = body["client_mutation_id"] as? String, let ops = body["ops"] as? [[String: Any]], (1...100).contains(ops.count) else { return (400, ["code": "bad_batch"]) }
        let hash = AppDataCodec.canonicalJSON(["batch", body])
        if let receipt = receipts[mutation] {
            guard receipt.hash == hash else { return (409, ["code": "mutation_id_reused"]) }
            var replay = receipt.result; replay["replayed"] = true; return (200, replay)
        }
        let snapshot = (rows, journal, position)
        var results: [[String: Any]] = []
        for (index, op) in ops.enumerated() {
            guard let name = op["table"] as? String, table(name) != nil, let key = op["key"] as? String, let kind = op["kind"] as? String else { (rows, journal, position) = snapshot; return (404, ["code": "unavailable"]) }
            switch apply(name, key, kind, op) {
            case .row(let row): results.append(["table": name, "key": key, "row": row])
            case .constraint: (rows, journal, position) = snapshot; return (422, ["code": "constraint_violation"])
            case .refused(let code): (rows, journal, position) = snapshot; return (409, ["code": code])
            case .conflict(let payload):
                (rows, journal, position) = snapshot
                var out = payload; out["failed_index"] = index; out["table"] = name; out["key"] = key
                return (409, out)
            }
        }
        let result: [String: Any] = ["status": "committed", "client_mutation_id": mutation, "results": results, "replayed": false]
        receipts[mutation] = (hash, result)
        return (200, result)
    }

    private func query(_ name: String, _ body: [String: Any]) -> (Int, Any) {
        let limit = min(body["limit"] as? Int ?? 100, queryPageCap)
        let filters = body["where"] as? [[String: Any]] ?? []
        let after = body["after"] as? String
        if let after, !after.hasPrefix("q:") { return (409, ["code": "cursor_query_mismatch"]) }
        var live = (rows[name] ?? [:]).values.filter { $0["deleted_at"] is NSNull }
        for f in filters where f["op"] as? String == "eq" { live = live.filter { "\($0[f["column"] as! String] ?? "")" == "\(f["value"] ?? "")" } }
        var sorted = live.sorted { ($0["id"] as! String) < ($1["id"] as! String) }
        if let after { sorted = sorted.filter { ($0["id"] as! String) > String(after.dropFirst(2)) } }
        let page = Array(sorted.prefix(limit)), more = sorted.count > limit
        return (200, ["rows": page, "after": more ? "q:" + (page.last!["id"] as! String) : NSNull(), "has_more": more])
    }

    private func visible() -> [(String, [String: Any])] {
        var out: [(String, [String: Any])] = []
        for (name, byId) in rows where table(name) != nil { for row in byId.values { out.append((name, row)) } }
        return out.sorted { ($0.0, $0.1["id"] as! String) < ($1.0, $1.1["id"] as! String) }
    }

    private func sync(_ body: [String: Any]) -> (Int, Any) {
        if resetNextSync { resetNextSync = false; return (200, ["access_changed": ["access_revision": "9"], "reset_required": true, "rows": [], "cursor": NSNull()]) }
        let limit = min(body["limit"] as? Int ?? 100, 200)
        let cursor = body["cursor"] as? String
        if let cursor, cursor.hasPrefix("delta:") {
            let from = Int(cursor.dropFirst(6)) ?? 0
            let found = journal.filter { $0.position > from && table($0.table) != nil }
            let page = Array(found.prefix(limit)), more = found.count > limit
            let entries = page.map { ["position": String($0.position), "logical_table": $0.table, "id": "\(actorId)/\($0.row["id"]!)", "operation": $0.row["deleted_at"] is NSNull ? "upsert" : "delete", "row": $0.row] as [String: Any] }
            return (200, ["phase": "delta", "rows": entries, "has_more": more, "cursor": "delta:\(more ? page.last!.position : position)"])
        }
        let all = visible().filter { $0.1["deleted_at"] is NSNull }
        if cursor == nil, all.count > snapshotRowLimit { return (413, ["code": "snapshot_limit"]) }
        let p0 = cursor.flatMap { $0.hasPrefix("snap:") ? Int($0.split(separator: ":")[2]) : nil } ?? position
        let offset = cursor.flatMap { $0.hasPrefix("snap:") ? Int($0.split(separator: ":")[1]) : nil } ?? 0
        guard cursor == nil || cursor!.hasPrefix("snap:") else { return (409, ["code": "reset_required"]) }
        let page = Array(all.dropFirst(offset).prefix(limit)), more = all.count > offset + limit
        let entries = page.map { ["logical_table": $0.0, "id": "\(actorId)/\($0.1["id"]!)", "row": $0.1, "canonical_key": [:], "acl_context": [:]] as [String: Any] }
        return (200, ["phase": "snapshot", "rows": entries, "has_more": more, "cursor": more ? "snap:\(offset + limit):\(p0)" : "delta:\(p0)"])
    }
}
