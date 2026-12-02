import Foundation

/// The only Ambulando family that travels through NStack App Data v5 ("generic") instead of the typed Flight Deck PG routes.
/// The declaration mirrors the approved release manifests (`ambulando-app-data.release.v5.2`, source tower 76e9762, and the additive v5.3): the table is
/// actor-keyed and `owner_only`, so a row is only ever reachable by its creator and an id is never shared between actors.
/// Pins, scope order, feeds and every other family stay typed. `AppDataSchemaTests` compares this file with the manifest fixture
/// so drift is a failing test, not a silent mismatch.
public enum AppDataFamily: String, CaseIterable, Sendable, Hashable {
    case resourceViewState = "resource_view_state"
    /// The app-owned actor-keyed partition that holds file read positions and inbox state. The legacy table's enum never gains `file`,
    /// so a client that does not negotiate release 2 never sees a file row.
    case fileResourceViewState = "file_resource_view_state"

    public var table: String { self == .resourceViewState ? "resource_view_states" : "file_resource_view_states" }

    public static func forTable(_ table: String) -> AppDataFamily? { allCases.first { $0.table == table } }

    /// Declared indexes (every table also has the implicit `id, created_by_actor_id` tie-break index).
    var indexes: [[String]] { [["resource_type", "resource_id"]] }

    /// The declaration of the first approved release (manifest 1).
    var columns: [String: AppDataColumn] { columns(for: .v52) }

    /// The declaration of one approved release. Release 2 is additive: the personal inbox columns appear on the legacy table (all
    /// nullable or defaulted, so rows written under release 1 stay valid) and the file partition exists with the same columns.
    func columns(for profile: AppDataProfile) -> [String: AppDataColumn] {
        guard profile.families.contains(self) else { return [:] }
        var declared: [String: AppDataColumn] = [
            "resource_type": .text(16, self == .resourceViewState ? ["thread", "task", "document"] : ["file"], immutable: true), "resource_id": .uuid(immutable: true),
            "scope_id": .uuid(), "channel_id": .uuid(), "viewed_activity_version": .bigint(hasDefault: true)]
        if profile.hasInbox {
            declared["inbox_version"] = .int(hasDefault: true)
            declared["inbox_dismissed_activity_version"] = .bigint(nullable: true)
            declared["inbox_unread_activity_version"] = .bigint(nullable: true)
        }
        return declared
    }
}

/// One declared column. `validate` mirrors `validateValue` of the reference grammar so a bad write never leaves the device.
public struct AppDataColumn: Sendable, Equatable {
    public enum Kind: String, Sendable { case uuid, text, bigint, int }
    public let kind: Kind
    public let nullable: Bool
    public let immutable: Bool
    public let enumValues: [String]?
    public let maxLen: Int?
    public let hasDefault: Bool

    static func uuid(nullable: Bool = false, immutable: Bool = false) -> Self { .init(kind: .uuid, nullable: nullable, immutable: immutable, enumValues: nil, maxLen: nil, hasDefault: false) }
    static func text(_ max: Int, _ values: [String]?, nullable: Bool = false, immutable: Bool = false, hasDefault: Bool = false) -> Self {
        .init(kind: .text, nullable: nullable, immutable: immutable, enumValues: values, maxLen: max, hasDefault: hasDefault)
    }
    static func bigint(nullable: Bool = false, hasDefault: Bool = false) -> Self { .init(kind: .bigint, nullable: nullable, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }
    static func int(hasDefault: Bool = false) -> Self { .init(kind: .int, nullable: false, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }

    func validate(_ value: Any, column: String, family: AppDataFamily) throws {
        if value is NSNull { guard nullable else { throw AppDataError.invalid("null_forbidden", "\(family.rawValue).\(column)") }; return }
        switch kind {
        case .text:
            guard let s = value as? String, s.count <= (maxLen ?? 0), !s.contains("\0"), enumValues.map({ $0.contains(s) }) ?? true
            else { throw AppDataError.invalid("bad_text", "\(family.rawValue).\(column)") }
        case .uuid:
            guard let s = value as? String, AppDataCodec.isUUID(s) else { throw AppDataError.invalid("bad_uuid", "\(family.rawValue).\(column)") }
        case .bigint:
            guard let s = value as? String, AppDataCodec.isBigint(s) else { throw AppDataError.invalid("bad_bigint", "\(family.rawValue).\(column)") }
        case .int:
            guard let n = AppDataCodec.strictInt(value), n >= 0, n <= 2_147_483_647 else { throw AppDataError.invalid("bad_int", "\(family.rawValue).\(column)") }
        }
    }
}

/// Everything the generic layer can refuse. `invalid` means the request never leaves the device.
public enum AppDataError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalid(String, String)
    case unsupported(String)
    case malformed(String)
    case unavailable
    case snapshotLimit
    case rateLimited
    case hostingBlocked
    case resetRequired(String)
    case http(Int, String?)

    public var description: String {
        switch self {
        case .invalid(let code, let detail): "\(code): \(detail)"
        case .unsupported(let what): "unsupported: \(what)"
        case .malformed(let what): "malformed: \(what)"
        case .unavailable: "unavailable"
        case .snapshotLimit: "snapshot_limit"
        case .rateLimited: "rate_limited"
        case .hostingBlocked: "hosting_blocked"
        case .resetRequired(let why): "reset_required: \(why)"
        case .http(let status, let code): "http \(status)" + (code.map { " (\($0))" } ?? "")
        }
    }
}
