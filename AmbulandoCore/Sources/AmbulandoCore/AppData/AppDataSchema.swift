import Foundation

/// The Ambulando families that can travel through NStack App Data v5 ("generic") instead of the typed Flight Deck PG
/// routes. Declarations mirror the released stage-1 manifest (`ambulando-app-data` v5.1 artefact): every table is
/// actor-keyed and `owner_only`, so a row is only ever reachable by its creator and an id is never shared between actors.
/// `AppDataSchemaTests` compares this file with the manifest fixture so drift is a failing test, not a silent mismatch.
public enum AppDataFamily: String, CaseIterable, Sendable, Hashable {
    case personalPin = "personal_pin"
    case resourceViewState = "resource_view_state"
    case scopeOrder = "scope_order"
    case feedSubscription = "feed_subscription"
    case feedItemState = "feed_item_state"

    public var table: String {
        switch self {
        case .personalPin: "personal_pins"
        case .resourceViewState: "resource_view_states"
        case .scopeOrder: "scope_orders"
        case .feedSubscription: "feed_subscriptions"
        case .feedItemState: "feed_item_states"
        }
    }

    public static func forTable(_ table: String) -> AppDataFamily? { allCases.first { $0.table == table } }

    /// Declared indexes (every table also has the implicit `id, created_by_actor_id` tie-break index).
    var indexes: [[String]] {
        switch self {
        case .personalPin: [["resource_type", "resource_id"], ["pinned"]]
        case .resourceViewState: [["resource_type", "resource_id"]]
        case .scopeOrder: []
        case .feedSubscription: [["status"]]
        case .feedItemState: [["subscription_id"]]
        }
    }

    var columns: [String: AppDataColumn] {
        switch self {
        case .personalPin:
            ["resource_type": .text(16, ["thread", "task", "document", "channel"], immutable: true), "resource_id": .uuid(immutable: true),
             "thread_id": .uuid(nullable: true), "channel_id": .uuid(nullable: true), "scope_id": .uuid(nullable: true),
             "root_record_id": .uuid(nullable: true), "pinned": .bool(), "pinned_at": .timestamp(nullable: true), "order_position": .int(nullable: true)]
        case .resourceViewState:
            ["resource_type": .text(16, ["thread", "task", "document"], immutable: true), "resource_id": .uuid(immutable: true),
             "scope_id": .uuid(), "channel_id": .uuid(), "viewed_activity_version": .bigint(hasDefault: true)]
        case .scopeOrder:
            ["scope_ids": .json(hasDefault: true)]
        case .feedSubscription:
            ["schema_version": .int(hasDefault: true), "source": .json(), "source_key": .text(64, nil, immutable: true),
             "title": .text(256, nil, nullable: true), "status": .text(16, ["active", "unsubscribed"], hasDefault: true)]
        case .feedItemState:
            ["schema_version": .int(hasDefault: true), "subscription_id": .uuid(immutable: true), "item_id": .text(2048, nil, immutable: true),
             "read": .bool(hasDefault: true), "dismissed": .bool(hasDefault: true), "saved": .bool(hasDefault: true)]
        }
    }
}

/// One declared column. `validate` mirrors `validateValue` of the reference grammar so a bad write never leaves the device.
public struct AppDataColumn: Sendable, Equatable {
    public enum Kind: String, Sendable { case uuid, text, bool, int, bigint, timestamptz, json }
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
    static func bool(hasDefault: Bool = false) -> Self { .init(kind: .bool, nullable: false, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }
    static func int(nullable: Bool = false, hasDefault: Bool = false) -> Self { .init(kind: .int, nullable: nullable, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }
    static func bigint(hasDefault: Bool = false) -> Self { .init(kind: .bigint, nullable: false, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }
    static func timestamp(nullable: Bool = false) -> Self { .init(kind: .timestamptz, nullable: nullable, immutable: false, enumValues: nil, maxLen: nil, hasDefault: false) }
    static func json(hasDefault: Bool = false) -> Self { .init(kind: .json, nullable: false, immutable: false, enumValues: nil, maxLen: nil, hasDefault: hasDefault) }

    func validate(_ value: Any, column: String, family: AppDataFamily) throws {
        if value is NSNull { guard nullable else { throw AppDataError.invalid("null_forbidden", "\(family.rawValue).\(column)") }; return }
        switch kind {
        case .text:
            guard let s = value as? String, s.count <= (maxLen ?? 0), !s.contains("\0"), enumValues.map({ $0.contains(s) }) ?? true
            else { throw AppDataError.invalid("bad_text", "\(family.rawValue).\(column)") }
        case .uuid:
            guard let s = value as? String, AppDataCodec.isUUID(s) else { throw AppDataError.invalid("bad_uuid", "\(family.rawValue).\(column)") }
        case .int:
            guard let n = AppDataCodec.strictInt(value), (-2_147_483_648...2_147_483_647).contains(n) else { throw AppDataError.invalid("bad_int", "\(family.rawValue).\(column)") }
        case .bigint:
            guard let s = value as? String, AppDataCodec.isBigint(s) else { throw AppDataError.invalid("bad_bigint", "\(family.rawValue).\(column)") }
        case .bool:
            guard AppDataCodec.isBool(value) else { throw AppDataError.invalid("bad_bool", "\(family.rawValue).\(column)") }
        case .timestamptz:
            guard let s = value as? String, AppDataCodec.isTimestamp(s) else { throw AppDataError.invalid("bad_timestamp", "\(family.rawValue).\(column)") }
        case .json:
            try AppDataCodec.validateJSONColumn(family: family, column: column, value)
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
