import Foundation

/// A v5 request before signing: the transport signs a fresh NIP-98 event over exactly the encoded body.
public struct AppDataRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let body: Data?

    public var object: [String: Any]? { body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
}

/// The request header that selects an approved read profile of the workspace's manifest (`2` = release 2).
extension AppDataTransport { public static let profileHeader = "x-nstack-app-data-manifest-version" }

/// Where a request is addressed. The app npub is part of the path; it is never inferred from a header.
public struct AppDataContext: Sendable, Hashable {
    public let workspaceId: String
    public let appNpub: String
    /// The approved release this workspace's capabilities proved. It decides the columns a write may carry and whether the
    /// profile header travels (release 1 is the headerless legacy read profile).
    public let profile: AppDataProfile

    public init(workspaceId: String, appNpub: String, profile: AppDataProfile = .v52) throws {
        guard AppDataCodec.isUUID(workspaceId), NostrKeys.isValidNpub(appNpub) else { throw AppDataError.invalid("bad_context", "") }
        self.workspaceId = workspaceId.lowercased(); self.appNpub = appNpub; self.profile = profile
    }

    var base: String { "/api/v5/workspaces/\(workspaceId)/apps/\(appNpub)" }
}

/// One v5 row exactly as the server serialized it, with the typed projection when it is a live row of a known family.
public struct AppDataRow: Sendable, Equatable {
    public let family: AppDataFamily
    public let id: String
    public let owner: String?
    public let rowVersion: String
    public let tombstone: Bool
    public let generic: Data
    public let typed: Data?

    public var typedObject: [String: Any]? { typed.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    public var genericObject: [String: Any] { (try? JSONSerialization.jsonObject(with: generic) as? [String: Any]) ?? [:] }
}

public enum AppDataMutationResult: Sendable, Equatable {
    /// `replayed` means the receipt of an earlier identical attempt answered. `row` is nil when read authority was lost since.
    case committed(mutationId: String, replayed: Bool, row: AppDataRow?)
    /// The CAS failed. `current` is the visible row, nil when it does not exist or is not readable.
    case conflict(currentRowVersion: String, current: AppDataRow?)
    case constraintViolation
    case failed(status: Int, code: String?, retryable: Bool)
}

public struct AppDataPage: Sendable, Equatable {
    public var upserts: [AppDataRow] = []
    public var deletes: [AppDataRow] = []
    public var hasMore = false
    public var after: String?
}

/// One /sync page. `reset` means drop the generic cache and start again (access changed or epoch moved).
public enum AppDataSyncPage: Sendable, Equatable {
    public struct Page: Sendable, Equatable {
        public var phase: String
        public var upserts: [AppDataRow]
        public var deletes: [AppDataRow]
        public var unknownTables: [String]
        public var hasMore: Bool
        public var cursor: String?
    }
    case page(Page)
    case reset(accessRevision: String?)
}

/// Pure request builders and response parsers for the NStack App Data v5 routes. Nothing here signs or sends.
public enum AppDataTransport {
    static let mutationId = try! NSRegularExpression(pattern: "^[A-Za-z0-9._:-]{1,128}$")

    static func isSafeToken(_ s: String) -> Bool { mutationId.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    static func encode(_ object: [String: Any]) throws -> Data {
        // Sorted keys keep a retried request byte-identical, which keeps its receipt hash identical.
        do { return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) }
        catch { throw AppDataError.invalid("unencodable", "") }
    }

    static func rowPath(_ ctx: AppDataContext, _ family: AppDataFamily, _ key: String) throws -> String {
        guard isSafeToken(key) else { throw AppDataError.invalid("bad_key", key) }
        return "\(ctx.base)/tables/\(family.table)/rows/\(key)"
    }

    /// `GET …/capabilities`: read-only status of the approved manifest and its verified table bindings (any current member).
    public static func capabilities(_ ctx: AppDataContext) -> AppDataRequest { AppDataRequest(method: "GET", path: "\(ctx.base)/capabilities", body: nil) }

    public static func read(_ ctx: AppDataContext, _ family: AppDataFamily, key: String) throws -> AppDataRequest {
        AppDataRequest(method: "GET", path: try rowPath(ctx, family, key), body: nil)
    }

    public enum Operation: @unchecked Sendable {
        case insert(data: [String: Any])
        case update(data: [String: Any], expectedRowVersion: String)
        case delete(expectedRowVersion: String)
    }

    /// Create (expected version 0), CAS update (partial data) or tombstone delete. Validation happens before anything is sent.
    public static func mutation(_ ctx: AppDataContext, family: AppDataFamily, key: String, mutationId id: String, _ operation: Operation) throws -> AppDataRequest {
        guard isSafeToken(id) else { throw AppDataError.invalid("bad_mutation_id", "") }
        var body: [String: Any] = ["client_mutation_id": id]
        switch operation {
        case .insert(let data):
            body["expected_row_version"] = "0"
            body["data"] = try AppDataCodec.validateRow(family, data, profile: ctx.profile)
            return AppDataRequest(method: "POST", path: try rowPath(ctx, family, key), body: try encode(body))
        case .update(let data, let expected):
            let version = try AppDataCodec.versionToWire(expected)
            guard version != "0" else { throw AppDataError.invalid("expected_version_required", "") }
            try AppDataCodec.validateUpdate(family, data, profile: ctx.profile)
            body["expected_row_version"] = version; body["data"] = data
            return AppDataRequest(method: "PATCH", path: try rowPath(ctx, family, key), body: try encode(body))
        case .delete(let expected):
            let version = try AppDataCodec.versionToWire(expected)
            guard version != "0" else { throw AppDataError.invalid("expected_version_required", "") }
            body["expected_row_version"] = version
            return AppDataRequest(method: "DELETE", path: try rowPath(ctx, family, key), body: try encode(body))
        }
    }

    /// One operation of an atomic batch: 1-100 writes applied in order in one transaction under one receipt.
    public struct BatchOp: @unchecked Sendable {
        public let family: AppDataFamily, key: String, operation: Operation
        public init(_ plan: AppDataPlan) { family = plan.family; key = plan.key; operation = plan.operation }
    }

    public static func batch(_ ctx: AppDataContext, mutationId id: String, ops: [BatchOp]) throws -> AppDataRequest {
        guard isSafeToken(id) else { throw AppDataError.invalid("bad_mutation_id", "") }
        guard (1...100).contains(ops.count), Set(ops.map { "\($0.family.table)/\($0.key)" }).count == ops.count else { throw AppDataError.invalid("bad_batch", "") }
        let wire = try ops.map { op -> [String: Any] in
            guard isSafeToken(op.key) else { throw AppDataError.invalid("bad_key", op.key) }
            switch op.operation {
            case .insert(let data): return ["table": op.family.table, "key": op.key, "kind": "insert", "expected_row_version": "0", "data": try AppDataCodec.validateRow(op.family, data, profile: ctx.profile)]
            case .update(let data, let version):
                try AppDataCodec.validateUpdate(op.family, data, profile: ctx.profile)
                let v = try AppDataCodec.versionToWire(version)
                guard v != "0" else { throw AppDataError.invalid("expected_version_required", "") }
                return ["table": op.family.table, "key": op.key, "kind": "update", "expected_row_version": v, "data": data]
            case .delete(let version):
                let v = try AppDataCodec.versionToWire(version)
                guard v != "0" else { throw AppDataError.invalid("expected_version_required", "") }
                return ["table": op.family.table, "key": op.key, "kind": "delete", "expected_row_version": v]
            }
        }
        return AppDataRequest(method: "POST", path: "\(ctx.base)/batch", body: try encode(["client_mutation_id": id, "ops": wire]))
    }

    public enum BatchResult: Sendable, Equatable {
        /// One entry per op; nil when read authority was lost since a replay.
        case committed(replayed: Bool, rows: [AppDataRow?])
        case conflict(failedIndex: Int, currentRowVersion: String, current: AppDataRow?)
        case failed(status: Int, code: String?, retryable: Bool)
    }

    public static func parseBatch(status: Int, body: Data) throws -> BatchResult {
        let object = json(body)
        if status == 409, object?["conflict"] as? Bool == true, let index = object?["failed_index"] as? Int {
            let family = (object?["table"] as? String).flatMap(AppDataFamily.forTable)
            let current = try family.flatMap { f in try (object?["row"] as? [String: Any]).map { try row(f, $0) } }
            return .conflict(failedIndex: index, currentRowVersion: try AppDataCodec.versionToWire(object?["row_version"] as Any), current: current)
        }
        if status == 200, object?["status"] as? String == "committed", let results = object?["results"] as? [[String: Any]] {
            let rows = try results.map { r -> AppDataRow? in
                guard r["unavailable"] as? Bool != true, let raw = r["row"] as? [String: Any], let f = (r["table"] as? String).flatMap(AppDataFamily.forTable) else { return nil }
                return try row(f, raw)
            }
            return .committed(replayed: object?["replayed"] as? Bool ?? false, rows: rows)
        }
        return .failed(status: status, code: code(body), retryable: [408, 429, 502, 503, 504].contains(status))
    }

    public struct Filter: @unchecked Sendable {
        public enum Op: String, Sendable { case eq, neq, isNull = "is_null", `in`, lt, lte, gt, gte, prefix }
        public let column: String, op: Op, value: Any
        public init(_ column: String, _ op: Op = .eq, _ value: Any) { self.column = column; self.op = op; self.value = value }
    }

    /// Keyset query. Mirrors the engine's index rule so an unindexed query fails here instead of as a 400.
    public static func query(_ ctx: AppDataContext, _ family: AppDataFamily, where filters: [Filter] = [], orderBy: String = "id",
                             descending: Bool = false, after: String? = nil, limit: Int = 100) throws -> AppDataRequest {
        guard (1...200).contains(limit), filters.count <= 8 else { throw AppDataError.invalid("bad_query", "") }
        let columns = family.columns(for: ctx.profile)
        let tie = ["id", "created_by_actor_id"]
        guard orderBy == "id" || (columns[orderBy].map { !$0.nullable } ?? false) else { throw AppDataError.invalid("bad_order", orderBy) }
        for f in filters where f.column != "id" && f.column != "created_by_actor_id" && columns[f.column] == nil { throw AppDataError.invalid("bad_filter", f.column) }
        let equality = filters.filter { $0.op == .eq }.map(\.column).filter { $0 != orderBy }
        let indexes = [tie] + family.indexes.map { index in index + tie.filter { !index.contains($0) } }
        let used = Set(filters.map(\.column) + [orderBy])
        let ok = indexes.contains { index in
            equality.allSatisfy { index.prefix(equality.count).contains($0) } && index.count > equality.count && index[equality.count] == orderBy
                && used.allSatisfy { (equality + [orderBy]).contains($0) }
        }
        guard ok else { throw AppDataError.invalid("index_required", family.rawValue) }
        var body: [String: Any] = ["where": filters.map { f -> [String: Any] in ["column": f.column, "op": f.op.rawValue, "value": f.value] },
                                   "order": [["column": orderBy, "direction": descending ? "desc" : "asc"]], "limit": limit]
        if let after { body["after"] = after }
        return AppDataRequest(method: "POST", path: "\(ctx.base)/tables/\(family.table)/query", body: try encode(body))
    }

    public static func sync(_ ctx: AppDataContext, cursor: String? = nil, limit: Int = 100) throws -> AppDataRequest {
        guard (1...200).contains(limit) else { throw AppDataError.invalid("bad_query", "") }
        var body: [String: Any] = ["limit": limit]
        if let cursor { body["cursor"] = cursor }
        return AppDataRequest(method: "POST", path: "\(ctx.base)/sync", body: try encode(body))
    }

    // MARK: Responses

    static func json(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    static func code(_ data: Data) -> String? { json(data)?["code"] as? String ?? json(data)?["error"] as? String }

    /// A row object from the server. Tombstones carry no typed projection.
    public static func row(_ family: AppDataFamily, _ object: [String: Any]) throws -> AppDataRow {
        guard let id = object["id"] as? String, AppDataCodec.isUUID(id) || isSafeToken(id) else { throw AppDataError.malformed("row id") }
        let version = try AppDataCodec.versionToWire(object["row_version"] as Any)
        let owner = object["created_by_actor_id"] as? String
        let generic = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        if object["deleted_at"] is String { return AppDataRow(family: family, id: id, owner: owner, rowVersion: version, tombstone: true, generic: generic, typed: nil) }
        let typed = try AppDataCodec.toTyped(family, object)
        return AppDataRow(family: family, id: id, owner: owner, rowVersion: version, tombstone: false, generic: generic,
                          typed: try JSONSerialization.data(withJSONObject: typed, options: [.sortedKeys]))
    }

    /// HTTP status and body of a row write: committed, CAS conflict, constraint violation or classified failure.
    public static func parseMutation(_ family: AppDataFamily, status: Int, body: Data) throws -> AppDataMutationResult {
        let object = json(body)
        if status == 409, object?["conflict"] as? Bool == true {
            let current = try (object?["row"] as? [String: Any]).map { try row(family, $0) }
            return .conflict(currentRowVersion: try AppDataCodec.versionToWire(object?["row_version"] as Any), current: current)
        }
        if status == 200, object?["status"] as? String == "committed", let id = object?["client_mutation_id"] as? String {
            let replayed = object?["replayed"] as? Bool ?? false
            if object?["unavailable"] as? Bool == true { return .committed(mutationId: id, replayed: true, row: nil) }
            guard let raw = object?["row"] as? [String: Any] else { throw AppDataError.malformed("committed row") }
            return .committed(mutationId: id, replayed: replayed, row: try row(family, raw))
        }
        let code = code(body)
        if status == 422, code == "constraint_violation" { return .constraintViolation }
        // 404 `unavailable` is neutral: missing, denied and not-yours look alike. 402 is a hosting block, not a retry.
        return .failed(status: status, code: code, retryable: status == 429 || status == 502 || status == 503 || status == 504 || status == 408)
    }

    /// A single row read: the row, or nil for the neutral 404.
    public static func parseRead(_ family: AppDataFamily, status: Int, body: Data) throws -> AppDataRow? {
        if status == 404 { return nil }
        guard status == 200, let raw = json(body)?["row"] as? [String: Any] else { throw classify(status, body) }
        return try row(family, raw)
    }

    public static func parseQuery(_ family: AppDataFamily, status: Int, body: Data) throws -> AppDataPage {
        guard status == 200, let object = json(body), let rows = object["rows"] as? [[String: Any]] else { throw classify(status, body) }
        var page = AppDataPage()
        for raw in rows {
            let r = try row(family, raw)
            if r.tombstone { page.deletes.append(r) } else { page.upserts.append(r) }
        }
        page.hasMore = object["has_more"] as? Bool ?? false
        page.after = object["after"] as? String
        if page.hasMore, page.after?.isEmpty != false { throw AppDataError.malformed("query cursor") }
        return page
    }

    public static func parseSync(status: Int, body: Data) throws -> AppDataSyncPage {
        guard status == 200, let object = json(body) else { throw classify(status, body) }
        if object["reset_required"] as? Bool == true || object["access_changed"] != nil {
            return .reset(accessRevision: (object["access_changed"] as? [String: Any])?["access_revision"] as? String)
        }
        guard let rows = object["rows"] as? [[String: Any]], let phase = object["phase"] as? String else { throw AppDataError.malformed("sync page") }
        var page = AppDataSyncPage.Page(phase: phase, upserts: [], deletes: [], unknownTables: [], hasMore: object["has_more"] as? Bool ?? false, cursor: object["cursor"] as? String)
        for entry in rows {
            guard let table = entry["logical_table"] as? String, let family = AppDataFamily.forTable(table), let raw = entry["row"] as? [String: Any] else {
                page.unknownTables.append(entry["logical_table"] as? String ?? "?"); continue
            }
            let r = try row(family, raw)
            if r.tombstone || entry["operation"] as? String == "delete" { page.deletes.append(r) } else { page.upserts.append(r) }
        }
        guard page.cursor?.isEmpty == false else { throw AppDataError.malformed("sync cursor") }
        return .page(page)
    }

    /// Status semantics shared by every read path. Retryability stays with the caller; this only names the condition.
    public static func classify(_ status: Int, _ body: Data) -> AppDataError {
        let code = code(body)
        switch (status, code) {
        case (409, "reset_required"): return .resetRequired("reset_required")
        case (409, "cursor_query_mismatch"): return .resetRequired("cursor_query_mismatch")
        case (413, "snapshot_limit"): return .snapshotLimit
        case (413, _): return .http(413, code)
        case (429, _): return .rateLimited
        case (402, _): return .hostingBlocked
        case (404, _): return .unavailable
        default: return .http(status, code)
        }
    }
}
