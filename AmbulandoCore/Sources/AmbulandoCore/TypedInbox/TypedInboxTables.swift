import Foundation

/// One write to an Inbox table. `key` is the row id; `container` is the Inbox channel and travels on an insert.
public struct TypedRowOp: Sendable, Equatable {
    public let table: String, key: String, kind: String, expectedRowVersion: String, data: CoreJSON, container: String?
    public init(_ table: String, _ key: String, _ kind: String, _ expectedRowVersion: String, _ data: CoreJSON = .object([:]), container: String? = nil) {
        self.table = table; self.key = key; self.kind = kind; self.expectedRowVersion = expectedRowVersion; self.data = data; self.container = container
    }
}

/// A committed row and the Inbox table it belongs to.
public struct TypedRow: Sendable, Equatable {
    public let table: String
    public let row: CoreJSON
}

public enum TypedWrite: Sendable, Equatable {
    case committed(rows: [TypedRow], replayed: Bool)
    /// CAS or unique-constraint conflict: nothing was applied; `current` is the row Tower holds when readable.
    case conflict(code: String?, current: CoreJSON?)
    case failed(status: Int, code: String?)

    public var isTransientFailure: Bool {
        guard case .failed(let status, _) = self else { return false }
        return status == 408 || status == 425 || status == 429 || (500...599).contains(status)
    }
}

public struct TypedInboxTablesError: Error, Equatable, Sendable, LocalizedError {
    public let status: Int, code: String?
    public var errorDescription: String? { "HTTP \(status) \(code ?? "")".trimmingCharacters(in: .whitespaces) }
}

/// The Inbox tables of one typed workspace through App Data v5 (`/apps/{app}/tables/...`, `/batch`), always reading and writing
/// with the approved profile's `x-nstack-app-data-manifest-version`. A write is sent exactly as planned, so the same mutation id
/// always has the same bytes and a lost answer is answered from Tower's receipt.
///
/// Typed Inbox tables have no filterable `container_id` column: rows are listed unfiltered (the container policy already limits
/// them to the Inbox channel the actor may read) and narrowed by the caller.
public struct TypedInboxTables: Sendable {
    public static let names = ["inbox_bindings", "capture_items", "capture_preparations", "capture_proposals", "proposal_options", "capture_selections", "capture_handoffs"]

    let client: TowerClient
    let base: String
    let profileVersion: Int64
    /// The tables this client may touch; the Inbox's own by default, the Chief of Staff's for the topic index.
    let allowed: [String]

    public init(client: TowerClient, workspaceId: String, appNpub: String, profileVersion: Int64, allowed: [String] = TypedInboxTables.names) {
        self.allowed = allowed
        self.client = client
        self.base = "/api/v5/workspaces/\(workspaceId.lowercased())/apps/\(appNpub)"
        self.profileVersion = profileVersion
    }

    private var header: String { String(profileVersion) }

    private func safe(_ value: String) throws {
        guard AppDataTransport.isSafeToken(value) else { throw TypedInboxTablesError(status: 0, code: "unsafe_id") }
    }

    private static func opObject(_ op: TypedRowOp) -> [String: CoreJSON] {
        var m: [String: CoreJSON] = ["expected_row_version": .string(op.expectedRowVersion)]
        if op.kind != "delete" { m["data"] = op.data }
        if let container = op.container { m["container_id"] = .string(container) }
        return m
    }

    /// The exact request body of one row write (also what the wire replay compares).
    static func rowBody(_ op: TypedRowOp, mutationId: String) -> CoreJSON {
        var m = opObject(op); m["client_mutation_id"] = .string(mutationId)
        return .object(m)
    }

    static func batchBody(mutationId: String, ops: [TypedRowOp]) -> CoreJSON {
        .object(["client_mutation_id": .string(mutationId), "ops": .array(ops.map { op in
            var m = opObject(op); m["table"] = .string(op.table); m["key"] = .string(op.key); m["kind"] = .string(op.kind)
            return .object(m)
        })])
    }

    private static func object(_ data: Data) -> CoreJSON? { (try? CoreJSON.parse(data)).flatMap { $0.fields == nil ? nil : $0 } }

    public func write(_ op: TypedRowOp, mutationId: String) async throws -> TypedWrite {
        try safe(op.key); try safe(mutationId)
        guard allowed.contains(op.table) else { throw TypedInboxTablesError(status: 0, code: "unknown_table") }
        let method: String
        switch op.kind { case "insert": method = "POST"; case "update": method = "PATCH"; case "delete": method = "DELETE"; default: throw TypedInboxTablesError(status: 0, code: "bad_kind") }
        let r = try await client.exchange(method: method, path: "\(base)/tables/\(op.table)/rows/\(op.key)", appNpub: nil,
                                          jsonBody: try Self.rowBody(op, mutationId: mutationId).canonicalData(), appDataManifestVersion: header)
        let o = Self.object(r.body)
        switch r.status {
        case 200...299: return .committed(rows: o?["row"].map { [TypedRow(table: op.table, row: $0)] } ?? [], replayed: o?["replayed"]?.flag == true)
        case 409, 422: return .conflict(code: o?["code"]?.text, current: o?["row"])
        default: return .failed(status: r.status, code: o?["code"]?.text)
        }
    }

    /// Atomic: every operation or none. Used for the claim and the finish of a selection.
    public func batch(mutationId: String, _ ops: [TypedRowOp]) async throws -> TypedWrite {
        try safe(mutationId)
        guard (1...100).contains(ops.count), ops.allSatisfy({ allowed.contains($0.table) }) else { throw TypedInboxTablesError(status: 0, code: "bad_batch") }
        for op in ops { try safe(op.key) }
        let r = try await client.exchange(method: "POST", path: "\(base)/batch", appNpub: nil,
                                          jsonBody: try Self.batchBody(mutationId: mutationId, ops: ops).canonicalData(), appDataManifestVersion: header)
        let o = Self.object(r.body)
        switch r.status {
        case 200...299 where o?["status"]?.text == "committed":
            // Results come back in the order of the operations; the table is taken from the operation, never guessed from the row.
            let results = o?["results"]?.values ?? []
            let rows = results.enumerated().compactMap { index, result -> TypedRow? in
                guard index < ops.count, let row = result["row"] else { return nil }
                return TypedRow(table: ops[index].table, row: row)
            }
            return .committed(rows: rows, replayed: o?["replayed"]?.flag == true)
        case 409, 422: return .conflict(code: o?["code"]?.text, current: o?["row"])
        default: return .failed(status: r.status, code: o?["code"]?.text)
        }
    }

    /// One visible row, or nil for the neutral 404.
    public func read(_ table: String, _ key: String) async throws -> CoreJSON? {
        try safe(key)
        guard allowed.contains(table) else { throw TypedInboxTablesError(status: 0, code: "unknown_table") }
        let r = try await client.exchange(method: "GET", path: "\(base)/tables/\(table)/rows/\(key)", appNpub: nil, jsonBody: nil, appDataManifestVersion: header)
        if r.status == 404 { return nil }
        guard (200...299).contains(r.status) else { throw TypedInboxTablesError(status: r.status, code: Self.object(r.body)?["code"]?.text) }
        return Self.object(r.body)?["row"]
    }

    /// Every visible live row of `table`, paged to its end. A runaway list throws instead of truncating.
    public func rows(_ table: String, maxPages: Int = 50) async throws -> [CoreJSON] {
        try await filteredRows(table, maxPages: maxPages) { $0 }
    }

    func filteredRows(_ table: String, maxPages: Int = .max, transform: (CoreJSON) -> CoreJSON?) async throws -> [CoreJSON] {
        guard allowed.contains(table) else { throw TypedInboxTablesError(status: 0, code: "unknown_table") }
        var seen = Set<String>()
        var out: [CoreJSON] = [], after: String?, pages = 0
        while true {
            pages += 1
            guard pages <= maxPages else { throw TypedInboxTablesError(status: 0, code: "too_many_pages") }
            var body: [String: CoreJSON] = ["where": .array([]), "order": .array([.object(["column": .string("id"), "direction": .string("asc")])]), "limit": .integer(200)]
            if let after { body["after"] = .string(after) }
            let r = try await client.exchange(method: "POST", path: "\(base)/tables/\(table)/query", appNpub: nil,
                                              jsonBody: try CoreJSON.object(body).canonicalData(), appDataManifestVersion: header)
            guard (200...299).contains(r.status), let o = Self.object(r.body), let page = o["rows"]?.values else {
                throw TypedInboxTablesError(status: r.status, code: Self.object(r.body)?["code"]?.text)
            }
            if table == RemoteReview.table, o["reset_required"]?.flag == true || o["access_changed"]?.flag == true {
                throw TypedInboxTablesError(status: r.status, code: "remote_access_changed")
            }
            out += page.compactMap { $0["deleted_at"]?.text == nil ? transform($0) : nil }
            if o["has_more"]?.flag != true { return out }
            guard let next = o["after"]?.text, !next.isEmpty, seen.insert(next).inserted else { throw TypedInboxTablesError(status: r.status, code: "malformed_cursor") }
            after = next
        }
    }
}
