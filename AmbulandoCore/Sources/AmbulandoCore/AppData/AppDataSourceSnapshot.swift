import Foundation

/// Source-revision snapshots: the exact, stable activity token of a record whose activity is its own revision plus every retained child
/// revision, deleted children included (a file: `file.row_version` + the sum of all its comment revisions). An installation-approved provider
/// serves one full recapture per request chain; the app reduces it. Nothing is approximated: a chain that is incomplete, changed head,
/// repeated a cursor, overflowed signed 64 bits or broke the parent/child discipline yields no token and the caller withholds freshness.
///
/// Wire (`POST …/apps/{app}/sources/{alias}/snapshot`, header `x-nstack-app-data-manifest-version: <profile that selects the provider>`):
/// request `{parent_id, limit?: 1…200, after?: opaque}`; reply `{head, rows: [{source_role: parent|child, source_id, parent_id, revision: decimal,
/// deleted}], after: null|string, complete, completeness: "complete_retained", recovery: "full_recapture"}`. `head` is a nonce that must stay
/// identical across the pages of one capture; it is not a replay token.
public enum AppDataSourceSnapshot {
    public enum Failure: Error, Equatable, Sendable {
        case malformed(String)
        case headChanged
        case repeatedCursor
        case tooManyPages
        case duplicateRow(String)
        case wrongParent(String)
        case missingParent
        case overflow
    }

    public struct Row: Equatable, Sendable {
        public enum Role: String, Sendable { case parent, child }
        public let role: Role
        public let sourceId: String
        public let parentId: String
        public let revision: Int64
        public let deleted: Bool
    }

    public struct Page: Equatable, Sendable {
        public let head: String
        public let rows: [Row]
        public let after: String?
        public let complete: Bool
    }

    /// Strict page parser. Revisions are canonical positive decimal strings inside signed 64 bits; roles, completeness and recovery are exact.
    public static func parse(_ data: Data) throws -> Page {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Failure.malformed("body") }
        guard let head = object["head"] as? String, !head.isEmpty, head.utf8.count <= 256 else { throw Failure.malformed("head") }
        guard object["completeness"] as? String == "complete_retained" else { throw Failure.malformed("completeness") }
        guard object["recovery"] as? String == "full_recapture" else { throw Failure.malformed("recovery") }
        guard let complete = object["complete"] as? Bool else { throw Failure.malformed("complete") }
        let after: String?
        if object["after"] is NSNull || object["after"] == nil { after = nil }
        else if let cursor = object["after"] as? String, !cursor.isEmpty { after = cursor }
        else { throw Failure.malformed("after") }
        // A finished capture names no next page, and an unfinished one must name one.
        guard complete == (after == nil) else { throw Failure.malformed("complete/after") }
        guard let raw = object["rows"] as? [[String: Any]] else { throw Failure.malformed("rows") }
        let rows = try raw.map { r -> Row in
            guard let roleName = r["source_role"] as? String, let role = Row.Role(rawValue: roleName) else { throw Failure.malformed("source_role") }
            guard let id = r["source_id"] as? String, AppDataCodec.isUUID(id), let parent = r["parent_id"] as? String, AppDataCodec.isUUID(parent) else { throw Failure.malformed("ids") }
            guard let text = r["revision"] as? String, AppDataCodec.isBigint(text), let revision = Int64(text), revision > 0 else { throw Failure.malformed("revision") }
            guard let deleted = r["deleted"] as? Bool else { throw Failure.malformed("deleted") }
            return Row(role: role, sourceId: id.lowercased(), parentId: parent.lowercased(), revision: revision, deleted: deleted)
        }
        return Page(head: head, rows: rows, after: after, complete: complete)
    }

    /// Collects the pages of one capture atomically. Nothing is readable until the last page has arrived under the same head.
    public struct Accumulator: Sendable {
        public static let maxPages = 500
        public let parentId: String
        private var head: String?
        private var rows: [String: Row] = [:]
        private var cursors = Set<String>()
        private var pages = 0
        public private(set) var finished = false

        public init(parentId: String) { self.parentId = parentId.lowercased() }

        /// Adds the next page; returns true when the capture is complete.
        public mutating func add(_ page: Page) throws -> Bool {
            guard !finished else { throw Failure.malformed("page after completion") }
            pages += 1
            guard pages <= Self.maxPages else { throw Failure.tooManyPages }
            if let head { guard head == page.head else { throw Failure.headChanged } } else { head = page.head }
            for row in page.rows {
                guard row.parentId == parentId else { throw Failure.wrongParent(row.sourceId) }
                // The role is part of the identity: a child may reuse the UUID of its parent.
                let key = "\(row.role.rawValue):\(row.sourceId)"
                guard rows[key] == nil else { throw Failure.duplicateRow(key) }
                if row.role == .parent, row.sourceId != parentId { throw Failure.wrongParent(row.sourceId) }
                rows[key] = row
            }
            if let next = page.after { guard cursors.insert(next).inserted else { throw Failure.repeatedCursor } }
            finished = page.complete
            return finished
        }

        /// The exact token: the parent's revision plus every retained child revision, tombstones included, in checked signed 64-bit arithmetic.
        /// A deleted parent has no card, so it has no token (nil).
        public func token() throws -> Int64? {
            guard finished else { throw Failure.malformed("incomplete capture") }
            guard let parent = rows["parent:\(parentId)"] else { throw Failure.missingParent }
            if parent.deleted { return nil }
            var sum = parent.revision
            for row in rows.values where row.role == .child {
                let (next, overflow) = sum.addingReportingOverflow(row.revision)
                guard !overflow else { throw Failure.overflow }
                sum = next
            }
            return sum
        }
    }
}

/// The provider aliases a build may call. Empty in production until the manager confirms an approved selection; tests inject their own.
public enum AppDataSourceAliases {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var allowed = Set<String>()
    public static func allow(_ alias: String) { lock.withLock { _ = allowed.insert(alias) } }
    public static func reset() { lock.withLock { allowed = [] } }
    public static func isAllowed(_ alias: String) -> Bool { lock.withLock { allowed.contains(alias) } }
}

/// What a snapshot capture came to. Anything but `.token` leaves the card's activity unproven: the caller keeps its pending state and shows no
/// file controls, never a partial or approximate token.
public enum AppDataSourceOutcome: Equatable, Sendable {
    case token(Int64, head: String)
    /// The parent is gone (deleted): no card.
    case gone
    /// Held: not available to this actor or this profile (404), unknown profile (409 unsupported), retention incomplete or reset (409),
    /// bounds (413), quota (429), an unusable reply, or a transport failure. Never a partial claim.
    case withheld(String)
}

extension AppDataClient {
    /// One full recapture of `parentId`'s revisions through `alias`, all pages under one head. `profileHeader` is the approved profile that selects
    /// the provider; the alias must be on the build's allowlist.
    public func sourceSnapshot(alias: String, parentId: String, profileHeader: String, pageLimit: Int = 200) async -> AppDataSourceOutcome {
        guard AppDataSourceAliases.isAllowed(alias), AppDataTransport.isSafeToken(alias), AppDataCodec.isUUID(parentId), (1...200).contains(pageLimit) else { return .withheld("not_enabled") }
        var accumulator = AppDataSourceSnapshot.Accumulator(parentId: parentId)
        var after: String?
        var head: String?
        do {
            while true {
                var body: [String: Any] = ["parent_id": parentId.lowercased(), "limit": pageLimit]
                if let after { body["after"] = after }
                let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                let path = "\(context.base)/sources/\(alias)/snapshot"
                let reply = try await client.exchange(method: "POST", path: path, appNpub: nil, jsonBody: data, appDataManifestVersion: profileHeader)
                switch reply.status {
                case 200: break
                case 404: return .withheld("unavailable")
                case 409: return .withheld(AppDataTransport.code(reply.body) ?? "conflict")
                case 413: return .withheld("bounds")
                case 429: return .withheld("quota")
                default: return .withheld("http_\(reply.status)")
                }
                let page = try AppDataSourceSnapshot.parse(reply.body)
                head = page.head
                if try accumulator.add(page) { break }
                after = page.after
            }
            guard let token = try accumulator.token(), let head else { return .gone }
            return .token(token, head: head)
        } catch let failure as AppDataSourceSnapshot.Failure {
            return .withheld("invalid_\(failure)")
        } catch { return .withheld("transport") }
    }
}

/// Freshness of derived source tokens. Process memory only: a cold launch has no lease, so nothing derived in an earlier process is ever trusted. A token is
/// usable only while its lease (a local MONOTONIC time, not the wall clock) has not expired and no hint, reconnect, sync or reset has invalidated it since its capture.
public actor AppDataSourceTokens {
    private var tokens: [String: (value: Int64, head: String, at: TimeInterval)] = [:]
    /// Bumped by every invalidation; a command that decided under one generation must not be sent under another.
    private var generation = 0
    private let ttl: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    public init(ttl: TimeInterval = 120, clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.ttl = ttl; self.clock = clock }
    /// The process-wide cache the sync owner fills and the commands consult.
    public static let shared = AppDataSourceTokens()
    public func store(_ parentId: String, token: Int64, head: String) { tokens[parentId.lowercased()] = (token, head, clock()) }
    private func live(_ parentId: String) -> (value: Int64, head: String, at: TimeInterval)? {
        guard let held = tokens[parentId.lowercased()], clock() - held.at < ttl else { return nil }
        return held
    }
    public func fresh(_ parentId: String) -> Int64? { live(parentId)?.value }
    /// A source hint for this record.
    public func invalidate(_ parentId: String) { tokens[parentId.lowercased()] = nil; generation += 1 }
    /// Reconnect, access change, sync start or reset: nothing derived before it is trusted.
    public func invalidateAll() { tokens = [:]; generation += 1 }
    /// The fresh token with the generation it was read under, or nil while no complete, unexpired capture is trusted.
    public func witness(_ parentId: String) -> (token: Int64, generation: Int)? { live(parentId).map { ($0.value, generation) } }
    /// Whether nothing was invalidated since `witness` and the lease has not expired (checked again immediately before the final send).
    public func stillCurrent(_ parentId: String, generation seen: Int) -> Bool { generation == seen && live(parentId) != nil }
}
