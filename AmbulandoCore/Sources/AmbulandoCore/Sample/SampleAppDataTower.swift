import Foundation

/// In-process stand-in for the App Data v5 routes of ONE workspace that has activated release 2 of the Ambulando manifest
/// (`-AmbulandoFixtureAppData`): capabilities with profile negotiation (storage manifest 2), keyset query of the viewer's own rows,
/// row POST/PATCH with exact decimal row-version CAS, receipts by client mutation id, and the natural-key unique constraint.
/// It exists so the real app can be driven on the generic route with no network; it is not NStack. Every request is logged with its
/// profile header so a check can prove which route carried the inbox.
public final class SampleAppDataTower: @unchecked Sendable {
    public let workspaceId: String, appNpub: String, actorId: String
    private let lock = NSLock()
    private var rows: [String: [String: [String: Any]]] = [:]
    private var receipts: [String: (hash: String, result: [String: Any])] = [:]
    private var log: [(method: String, path: String, header: String?, body: [String: Any]?)] = []
    private var clock = 0
    // Source-revision snapshots (draft provider, fixture only): the parent's own revision comes from `parentRevision`, children are added by the check.
    private var children: [String: [(id: String, revision: Int64, deleted: Bool)]] = [:]
    private var refusals: [String: (Int, String)] = [:]
    private var captures = 0
    /// The profile header the (draft, fixture-only) provider selection uses. Never a production pin.
    public static let snapshotHeader = "3"
    /// The approved manifest version in storage: 2 by default; 3 (`-AmbulandoFixtureProfile3`) lets header 3 select the injected DRAFT read profile 3.
    public var storageManifest = 2
    /// The revision of a parent record, or nil when the parent is unknown to this workspace (404, neutral). Set by the fixture.
    public var parentRevision: @Sendable (String) -> Int64? = { _ in nil }

    public init(workspaceId: String, appNpub: String, actorId: String = "a942733d-a8b4-44d2-b18f-6a1ef8c1f4d9") {
        self.workspaceId = workspaceId; self.appNpub = appNpub; self.actorId = actorId
    }

    /// `METHOD path [profile header]` per request, oldest first.
    public var requestLog: [String] { lock.withLock { log.map { "\($0.method) \($0.path)" + ($0.header.map { " [profile \($0)]" } ?? "") } } }
    /// Row writes (insert / update) the viewer's app made, oldest first.
    public var writes: [(table: String, key: String, kind: String, data: [String: Any])] {
        lock.withLock { log.compactMap { entry in
            guard entry.method == "POST" || entry.method == "PATCH", let range = entry.path.range(of: "/tables/"), entry.path.contains("/rows/") else { return nil }
            let parts = entry.path[range.upperBound...].split(separator: "/").map(String.init)
            guard parts.count == 3 else { return nil }
            return (parts[0], parts[2], entry.method == "POST" ? "insert" : "update", entry.body?["data"] as? [String: Any] ?? [:])
        } }
    }
    public func rowsOf(_ table: String) -> [[String: Any]] { lock.withLock { (rows[table] ?? [:]).values.sorted { ($0["id"] as! String) < ($1["id"] as! String) } } }
    /// The viewer's row for a resource in the legacy table.
    public func row(type: String, resource: String) -> [String: Any]? {
        rowsOf(type == "file" ? "file_resource_view_states" : "resource_view_states").first { $0["resource_type"] as? String == type && $0["resource_id"] as? String == resource }
    }

    /// A retained child revision of `parent` (a comment), tombstones included. The child may reuse the parent's UUID.
    public func addChild(parent: String, id: String, revision: Int64, deleted: Bool = false) {
        lock.withLock { children[parent, default: []].append((id, revision, deleted)); captures += 1 }
    }
    /// A refused capture for `parent` (retention incomplete, quota, …) until cleared.
    public func refuse(parent: String, status: Int, code: String) { lock.withLock { refusals[parent] = (status, code) } }
    public func clearRefusal(parent: String) { lock.withLock { refusals[parent] = nil; captures += 1 } }
    /// What a capture of `parent` would answer right now (head nonce, parent revision, every child), for failure diagnostics.
    public func snapshotState(parent: String) -> String {
        lock.withLock {
            let kids = (children[parent] ?? []).map { "\($0.id.suffix(6)):\($0.revision)\($0.deleted ? "(deleted)" : "")" }
            return "head=h\(captures) parentRevision=\(parentRevision(parent).map(String.init) ?? "nil") children=\(kids) refusal=\(refusals[parent].map { "\($0.0) \($0.1)" } ?? "none")"
        }
    }
    /// Snapshot requests answered so far, per parent.
    public func snapshotRequests(parent: String) -> Int { lock.withLock { log.filter { $0.method == "POST" && $0.path.hasSuffix("/snapshot") && ($0.body?["parent_id"] as? String) == parent }.count } }

    private func stamp() -> String { clock += 1; return String(format: "2026-10-26T11:00:%02d.000000+00:00", clock % 60) }

    /// Nil when the request is not addressed to this workspace and app.
    public func handle(_ request: URLRequest) -> (Int, Any)? {
        guard let url = request.url, url.path.hasPrefix("/api/v5/workspaces/") else { return nil }
        let prefix = "/api/v5/workspaces/\(workspaceId)/apps/\(appNpub)/"
        guard url.path.hasPrefix(prefix) else { return (404, ["code": "unavailable"]) }
        let suffix = String(url.path.dropFirst(prefix.count)), method = request.httpMethod ?? "GET"
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let header = request.value(forHTTPHeaderField: "x-nstack-app-data-manifest-version")
        return lock.withLock {
            log.append((method, url.path, header, body))
            if suffix.hasPrefix("sources/") { return snapshot(suffix, method: method, header: header, body: body) }
            if let header, !(["1", "2", "3"].contains(header)) { return (400, ["code": "unsupported_read_profile"]) }
            if let header, let n = Int(header), n > storageManifest { return (409, ["code": "unsupported_read_profile"]) }
            let readProfile = header.flatMap(Int.init) ?? 1
            let release2 = readProfile >= 2
            if suffix == "capabilities", method == "GET" { return capabilities(readProfile: readProfile) }
            let parts = suffix.split(separator: "/").map(String.init)
            let served = release2 ? ["resource_view_states", "file_resource_view_states"] : ["resource_view_states"]
            guard parts.count >= 3, parts[0] == "tables", served.contains(parts[1]) else { return (404, ["code": "unavailable"]) }
            let table = parts[1]
            if parts[2] == "query", method == "POST" { return query(table, body ?? [:]) }
            guard parts[2] == "rows", parts.count == 4 else { return (404, ["code": "unavailable"]) }
            let key = parts[3]
            if method == "GET" { if let r = rows[table]?[key], r["deleted_at"] is NSNull { return (200, ["row": r]) }; return (404, ["code": "unavailable"]) }
            guard method == "POST" || method == "PATCH", let body, let mutation = body["client_mutation_id"] as? String else { return (404, ["code": "unavailable"]) }
            let hash = AppDataCodec.canonicalJSON([method, table, key, body])
            if let receipt = receipts[mutation] {
                guard receipt.hash == hash else { return (409, ["code": "mutation_id_reused"]) }
                var replay = receipt.result; replay["replayed"] = true; return (200, replay)
            }
            let expected = body["expected_row_version"] as? String ?? "0", data = body["data"] as? [String: Any] ?? [:]
            var row: [String: Any]
            if method == "POST" {
                if let current = rows[table]?[key] { return (409, ["conflict": true, "row_version": current["row_version"]!, "row": current]) }
                if (rows[table] ?? [:]).values.contains(where: { $0["resource_type"] as? String == data["resource_type"] as? String && $0["resource_id"] as? String == data["resource_id"] as? String }) {
                    return (422, ["code": "constraint_violation"])
                }
                row = ["id": key, "workspace_id": workspaceId, "row_version": "1", "created_at": stamp(), "created_by_actor_id": actorId, "updated_by_actor_id": actorId,
                       "deleted_at": NSNull(), "container_id": NSNull(), "viewed_activity_version": "0", "inbox_version": 0,
                       "inbox_dismissed_activity_version": NSNull(), "inbox_unread_activity_version": NSNull()]
                row["updated_at"] = row["created_at"]
            } else {
                guard var current = rows[table]?[key], current["deleted_at"] is NSNull else { return (409, ["conflict": true, "row_version": "0", "row": NSNull()]) }
                guard current["row_version"] as? String == expected else { return (409, ["conflict": true, "row_version": current["row_version"]!, "row": current]) }
                if let next = data["viewed_activity_version"] as? String, let new = Int64(next), let old = Int64(current["viewed_activity_version"] as? String ?? "0"), new < old {
                    return (409, ["code": "monotonic_violation"])
                }
                current["row_version"] = String((Int(expected) ?? 0) + 1); current["updated_at"] = stamp()
                row = current
            }
            for (k, v) in data { row[k] = v }
            rows[table, default: [:]][key] = row
            let result: [String: Any] = ["status": "committed", "client_mutation_id": mutation, "row": row, "replayed": false]
            receipts[mutation] = (hash, result)
            return (200, result)
        }
    }

    private func snapshot(_ suffix: String, method: String, header: String?, body: [String: Any]?) -> (Int, Any) {
        let parts = suffix.split(separator: "/").map(String.init)
        guard method == "POST", parts.count == 3, parts[2] == "snapshot", header == Self.snapshotHeader, let parent = body?["parent_id"] as? String,
              let revision = parentRevision(parent) else { return (404, ["code": "unavailable"]) }
        if let refusal = refusals[parent] { return (refusal.0, ["code": refusal.1]) }
        func row(_ role: String, _ id: String, _ rev: Int64, _ deleted: Bool) -> [String: Any] {
            ["source_role": role, "source_id": id, "parent_id": parent, "revision": String(rev), "deleted": deleted]
        }
        let kids = children[parent] ?? []
        let first = ["head": "h\(captures)", "rows": [row("parent", parent, revision, false)], "after": kids.isEmpty ? (NSNull() as Any) : ("p1" as Any), "complete": kids.isEmpty,
                     "completeness": "complete_retained", "recovery": "full_recapture"] as [String: Any]
        guard (body?["after"] as? String) == "p1" else { return (200, first) }
        return (200, ["head": "h\(captures)", "rows": kids.map { row("child", $0.id, $0.revision, $0.deleted) }, "after": NSNull(), "complete": true,
                      "completeness": "complete_retained", "recovery": "full_recapture"] as [String: Any])
    }

    private func capabilities(readProfile: Int) -> (Int, Any) {
        func table(_ name: String) -> [String: Any] { ["name": name, "profile": "MR", "key_scope": "actor", "policy_mode": "owner_only", "binding": ["state": "active", "verified": true]] }
        let profile: AppDataProfile = readProfile >= 3 ? .draft3 : readProfile == 2 ? .v53 : .v52
        let release2 = readProfile >= 2
        return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": profile.manifestVersion, "manifest_sha256": profile.manifestSha256, "ready": true,
                      "storage_manifest_version": String(storageManifest), "storage_manifest_sha256": storageManifest >= 3 ? AppDataProfile.draft3.manifestSha256 : AppDataProfile.v53.manifestSha256,
                      "read_profile": ["version": profile.manifestVersion, "verified": true, "selection": "x-nstack-app-data-manifest-version"],
                      "tables": release2 ? [table("resource_view_states"), table("file_resource_view_states")] : [table("resource_view_states")],
                      "limits": ["snapshot": ["max_rows": 2000, "max_bytes": 8_000_000], "batch": ["max_ops": 100]],
                      "features": ["manifest_read_profiles_v1", "atomic_batch"]])
    }

    private func query(_ table: String, _ body: [String: Any]) -> (Int, Any) {
        let limit = min(body["limit"] as? Int ?? 100, 200)
        var live = (rows[table] ?? [:]).values.filter { $0["deleted_at"] is NSNull }
        for f in body["where"] as? [[String: Any]] ?? [] where f["op"] as? String == "eq" { live = live.filter { "\($0[f["column"] as! String] ?? "")" == "\(f["value"] ?? "")" } }
        let page = Array(live.sorted { ($0["id"] as! String) < ($1["id"] as! String) }.prefix(limit))
        return (200, ["rows": page, "after": NSNull(), "has_more": false])
    }
}
