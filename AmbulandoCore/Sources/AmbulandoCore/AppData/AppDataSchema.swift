import Foundation

/// The only Ambulando family that travels through NStack App Data v5 ("generic") instead of the typed Flight Deck PG routes.
/// The declaration mirrors the approved release manifest (`ambulando-app-data.release.v5.2`, source tower 76e9762): the table is
/// actor-keyed and `owner_only`, so a row is only ever reachable by its creator and an id is never shared between actors.
/// Pins, scope order, feeds and every other family stay typed. `AppDataSchemaTests` compares this file with the manifest fixture
/// so drift is a failing test, not a silent mismatch.
public enum AppDataFamily: String, CaseIterable, Sendable, Hashable {
    case resourceViewState = "resource_view_state"

    public var table: String { "resource_view_states" }

    public static func forTable(_ table: String) -> AppDataFamily? { allCases.first { $0.table == table } }

    /// Declared indexes (every table also has the implicit `id, created_by_actor_id` tie-break index).
    var indexes: [[String]] { [["resource_type", "resource_id"]] }

    var columns: [String: AppDataColumn] {
        ["resource_type": .text(16, ["thread", "task", "document"], immutable: true), "resource_id": .uuid(immutable: true),
         "scope_id": .uuid(), "channel_id": .uuid(), "viewed_activity_version": .bigint(hasDefault: true)]
    }
}

/// One declared column. `validate` mirrors `validateValue` of the reference grammar so a bad write never leaves the device.
public struct AppDataColumn: Sendable, Equatable {
    public enum Kind: String, Sendable { case uuid, text, bigint }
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
    static func bigint(hasDefault: Bool = false) -> Self { .init(kind: .bigint, nullable: false, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }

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
