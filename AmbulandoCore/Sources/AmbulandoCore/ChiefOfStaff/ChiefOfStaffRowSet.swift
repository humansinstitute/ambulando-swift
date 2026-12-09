import Foundation

/// A local copy of one cohort's `cos_*` rows, exactly as NStack returned them (never Files, never derived data).
///
/// It is the working set the topic index renders from before any network answer, and the base the `changed_at` delta reads merge into.
/// Rows are keyed by their NStack row id, so a changed row replaces its older copy. The set is persisted sealed in the boundary's
/// `LocalContentSnapshot` (account/backend/workspace/app + slot), so it cannot be used under another identity or workspace.
struct ChiefOfStaffRowSet: @unchecked Sendable {
    static let version = 1
    static let deltaTables = ["cos_topics", "cos_evidence"]
    static let smallTables = ["cos_corrections", "cos_coverage"]
    /// Deleted rows are not returned by a delta query, so a copy older than this is replaced by a full read (swapped in without a blank).
    static let fullSyncInterval: TimeInterval = 24 * 3600
    /// A cohort channel verified (discovery and grants) within this window is read directly by its cached id.
    static let verificationInterval: TimeInterval = 600
    /// A delta restarts a little before the newest `changed_at` so a row committed late with an earlier server time is not missed.
    static let cursorOverlap: TimeInterval = 120

    var channelId: String
    var channelRaw: Data
    var profileVersion: Int64
    var verifiedAt: Date
    var fullSyncAt: Date
    var status: [String: Any]?
    var rows: [String: [String: [String: Any]]] = [:]
    var cursors: [String: String] = [:]
    var complete: Set<String> = []

    init(channelId: String, channelRaw: Data, profileVersion: Int64, verifiedAt: Date, fullSyncAt: Date) {
        self.channelId = channelId; self.channelRaw = channelRaw; self.profileVersion = profileVersion
        self.verifiedAt = verifiedAt; self.fullSyncAt = fullSyncAt
    }

    /// Rows of a table in the order the server returns them (`changed_at`, then id), so documents are stable between reads.
    func list(_ table: String) -> [[String: Any]] {
        (rows[table] ?? [:]).values.sorted {
            let a = ($0["changed_at"] as? String ?? "", $0["id"] as? String ?? ""), b = ($1["changed_at"] as? String ?? "", $1["id"] as? String ?? "")
            return a < b
        }
    }

    var isComplete: Bool { Set(Self.deltaTables + Self.smallTables).isSubset(of: complete) }

    // MARK: Cursors

    /// The value a delta query filters `changed_at >= …` on: the newest row's time less the overlap (the text format is the server's).
    static func cursor(after changedAt: String) -> String {
        guard let date = ChiefOfStaffContract.parseTimestamp(changedAt) else { return changedAt }
        return format(date.addingTimeInterval(-cursorOverlap))
    }

    static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'+00:00'"
        return f.string(from: date)
    }

    // MARK: Persistence (JSON, LZFSE-compressed; the sealed snapshot adds encryption and the boundary)

    func encoded() throws -> Data {
        var tables: [String: [[String: Any]]] = [:]
        for (table, byId) in rows { tables[table] = Array(byId.values) }
        var object: [String: Any] = [
            "v": Self.version, "channel_id": channelId, "channel": String(decoding: channelRaw, as: UTF8.self), "profile_version": String(profileVersion),
            "verified_at": Self.format(verifiedAt), "full_sync_at": Self.format(fullSyncAt), "cursors": cursors, "complete": Array(complete).sorted(), "tables": tables,
        ]
        if let status { object["status"] = status }
        let json = try JSONSerialization.data(withJSONObject: object)
        return try (json as NSData).compressed(using: .lzfse) as Data
    }

    static func decode(_ data: Data) -> ChiefOfStaffRowSet? {
        guard let json = try? (data as NSData).decompressed(using: .lzfse) as Data,
              let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any], o["v"] as? Int == version,
              let channelId = o["channel_id"] as? String, let channel = o["channel"] as? String,
              let profile = (o["profile_version"] as? String).flatMap(Int64.init),
              let verified = (o["verified_at"] as? String).flatMap(ChiefOfStaffContract.parseTimestamp),
              let full = (o["full_sync_at"] as? String).flatMap(ChiefOfStaffContract.parseTimestamp),
              let tables = o["tables"] as? [String: [[String: Any]]]
        else { return nil }
        var set = ChiefOfStaffRowSet(channelId: channelId, channelRaw: Data(channel.utf8), profileVersion: profile, verifiedAt: verified, fullSyncAt: full)
        set.status = o["status"] as? [String: Any]
        set.cursors = o["cursors"] as? [String: String] ?? [:]
        set.complete = Set((o["complete"] as? [String]) ?? [])
        for (table, list) in tables {
            var byId: [String: [String: Any]] = [:]
            for row in list { if let id = row["id"] as? String { byId[id] = row } }
            set.rows[table] = byId
        }
        return set
    }

    static func slot(cohortId: String) -> String { "chief-of-staff.rows.v1." + String(SHA256Hex.of(cohortId).prefix(24)) }
}

/// Collects rows from the concurrent table reads into one set. Reads call `merge` page by page; the service decides when to persist and
/// publish a `snapshot()`, so the readers know about neither.
final class ChiefOfStaffRowAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var set: ChiefOfStaffRowSet
    private var didChange = false

    init(_ set: ChiefOfStaffRowSet) { self.set = set }

    var changed: Bool { lock.withLock { didChange } }
    func snapshot() -> ChiefOfStaffRowSet { lock.withLock { set } }

    /// Adds or replaces rows (a newer copy of the same id wins); `replace` starts the table afresh (a table read in full each time).
    func merge(table: String, rows: [[String: Any]], cursor: String?, complete: Bool, replace: Bool = false) {
        lock.withLock {
            var byId = replace ? [:] : (set.rows[table] ?? [:])
            var seen = Set<String>()
            for row in rows {
                guard let id = row["id"] as? String else { continue }
                seen.insert(id)
                if let old = byId[id], NSDictionary(dictionary: old).isEqual(to: row) { continue }
                byId[id] = row; didChange = true
            }
            if replace, Set((set.rows[table] ?? [:]).keys) != seen { didChange = true }
            set.rows[table] = byId
            if let cursor { set.cursors[table] = cursor }
            if complete { set.complete.insert(table) }
        }
    }

    func setStatus(_ row: [String: Any]) {
        lock.withLock {
            if let old = set.status, NSDictionary(dictionary: old).isEqual(to: row) { return }
            set.status = row; didChange = true
        }
    }

    func finish(profileVersion: Int64, fullSyncAt: Date?) -> ChiefOfStaffRowSet {
        lock.withLock {
            if set.profileVersion != profileVersion { didChange = true }
            set.profileVersion = profileVersion
            if let fullSyncAt { set.fullSyncAt = fullSyncAt }
            return set
        }
    }
}
