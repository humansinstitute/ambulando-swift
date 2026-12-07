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
    /// The approved manifest version in storage: 2 by default; 3 reports the reviewed storage 3 digest behind release 2.
    public var storageManifest = 2
    /// The typed Personal Inbox manifest (version 3 over this fixture's storage 2): staged by `PUT manifest`, approved by `POST manifest/approve`.
    private var inboxStaged = false
    private var inboxApproved = false
    public var typedInboxApproved: Bool { lock.withLock { inboxApproved } }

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
            if suffix == "manifest" || suffix == "manifest/approve" { return manifestRoute(suffix, method: method, body: body) }
            if let header, !(["1", "2"] + (inboxApproved ? ["3"] : [])).contains(header) { return (400, ["code": "unsupported_read_profile"]) }
            if let header, let n = Int(header), n > (inboxApproved ? 3 : storageManifest) { return (409, ["code": "unsupported_read_profile"]) }
            if header == "3" { return suffix == "capabilities" && method == "GET" ? capabilities(readProfile: 3) : (404, ["code": "unavailable"]) }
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

    /// `PUT manifest` stages exactly the reviewed typed Inbox manifest over installed storage 2; `POST manifest/approve` approves that staged version.
    private func manifestRoute(_ suffix: String, method: String, body: [String: Any]?) -> (Int, Any) {
        guard !inboxApproved else { return (409, ["code": "manifest_conflict"]) }
        if suffix == "manifest", method == "PUT" {
            guard body?["expected_manifest_version"] as? Int == 2, let manifest = body?["manifest"], let data = try? JSONSerialization.data(withJSONObject: manifest),
                  let json = try? CoreJSON.parse(data), let digest = (try? json.manifestCanonicalData()).map({ SHA256Hex.of($0) }),
                  digest == TypedInboxPackage.reviewedVersion3Sha256 else { return (409, ["code": "manifest_conflict"]) }
            inboxStaged = true
            return (200, ["checksum": digest, "manifest_version": 3, "approved": false])
        }
        guard suffix == "manifest/approve", method == "POST", inboxStaged, body?["manifest_version"] as? Int == 3 else { return (409, ["code": "approval_order_conflict"]) }
        inboxApproved = true
        return (200, ["checksum": TypedInboxPackage.reviewedVersion3Sha256, "approved": true])
    }

    private func capabilities(readProfile: Int) -> (Int, Any) {
        func table(_ name: String) -> [String: Any] { ["name": name, "profile": "MR", "key_scope": "actor", "policy_mode": "owner_only", "binding": ["state": "active", "verified": true]] }
        let profile: AppDataProfile = readProfile >= 2 ? .v53 : .v52
        let release2 = readProfile >= 2
        let inbox = readProfile >= 3 && inboxApproved
        return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": profile.manifestVersion, "manifest_sha256": profile.manifestSha256, "ready": true,
                      "storage_manifest_version": String(inboxApproved ? 3 : storageManifest),
                      "storage_manifest_sha256": inboxApproved ? TypedInboxPackage.reviewedVersion3Sha256 : storageManifest >= 3 ? AppDataCompatibility.storage3Sha256 : AppDataProfile.v53.manifestSha256,
                      "read_profile": ["version": profile.manifestVersion, "verified": true, "selection": "x-nstack-app-data-manifest-version"],
                      "tables": (release2 ? [table("resource_view_states"), table("file_resource_view_states")] : [table("resource_view_states")]) + (inbox ? TypedInboxTables.names.map(table) : []),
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
