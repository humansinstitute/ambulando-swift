import CryptoKit
import Foundation

/// Typed Flight Deck PG record shape <-> generic App Data row, per family. "Typed" is the shape Tower record sync
/// delivers (the shape `PinRecord`, `ViewStateRecord` and the scope-order reader already consume); "generic" is a v5
/// row whose system fields are server-derived and whose bigint and row_version values are decimal strings.
/// Behaviour matches the reference JS mapping (`ambulando/sol src/app-data/mapping.js`); `AppDataParityTests` replays its
/// output as fixtures.
public enum AppDataCodec {
    public typealias Object = [String: Any]

    // MARK: Scalars

    static func isUUID(_ s: String) -> Bool {
        guard s.utf8.count == 36 else { return false }
        for (i, b) in s.utf8.enumerated() {
            if [8, 13, 18, 23].contains(i) { if b != 45 { return false } }
            else if !((48...57).contains(b) || (97...102).contains(b) || (65...70).contains(b)) { return false }
        }
        return true
    }

    static func isBool(_ v: Any) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }

    static func strictInt(_ v: Any) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        if CFNumberIsFloatType(n) { let d = n.doubleValue; return d.rounded() == d && abs(d) < 9_007_199_254_740_992 ? Int(d) : nil }
        return n.int64Value >= Int64(Int.min) ? Int(exactly: n.int64Value) : nil
    }

    /// `^-?(0|[1-9][0-9]{0,18})$` within the signed 64-bit range.
    static func isBigint(_ s: String) -> Bool {
        let digits = s.hasPrefix("-") ? String(s.dropFirst()) : s
        guard !digits.isEmpty, digits.count <= 19, digits.allSatisfy(\.isASCIIDigit), digits == "0" || digits.first != "0" else { return false }
        return Int64(s) != nil
    }

    static func isTimestamp(_ s: String) -> Bool {
        s.range(of: #"^\d{4}-\d\d-\d\dT.*(?:Z|[+-]\d\d:\d\d)$"#, options: .regularExpression) != nil && AppDataTime.parse(s) != nil
    }

    /// Row versions are decimal strings on the wire. Typed holders keep a safe integer.
    public static func versionToNumber(_ v: Any?) throws -> Int {
        if let s = v as? String, s.range(of: "^[1-9][0-9]*$", options: .regularExpression) != nil, let n = Int(s), n <= 9_007_199_254_740_991 { return n }
        if let n = v.flatMap(strictInt), n >= 1, n <= 9_007_199_254_740_991 { return n }
        throw AppDataError.invalid("bad_row_version", String(describing: v ?? "nil"))
    }

    public static func versionToWire(_ v: Any) throws -> String {
        if let s = v as? String, s.range(of: "^(0|[1-9][0-9]*)$", options: .regularExpression) != nil { return s }
        if let n = strictInt(v), n >= 0 { return String(n) }
        throw AppDataError.invalid("bad_row_version", String(describing: v))
    }

    /// Typed activity counters were JSON numbers; exact decimal text is kept when a value exceeds a safe integer.
    static func counterToTyped(_ v: Any?) throws -> Any {
        guard let s = v as? String, isBigint(s), let n = Int64(s) else { throw AppDataError.invalid("bad_counter", String(describing: v ?? "nil")) }
        return abs(n) <= 9_007_199_254_740_991 ? n as Any : s as Any
    }

    static func counterToWire(_ v: Any?) throws -> String {
        if let s = v as? String, s.range(of: #"^(0|[1-9][0-9]{0,18})$"#, options: .regularExpression) != nil, Int64(s) != nil { return s }
        if let n = v.flatMap(strictInt), n >= 0 { return String(n) }
        throw AppDataError.invalid("bad_counter", String(describing: v ?? "nil"))
    }

    static func requireUUID(_ v: Any?, _ label: String) throws -> String {
        guard let s = v as? String, isUUID(s) else { throw AppDataError.invalid("bad_uuid", label) }
        return s.lowercased()
    }

    static func uuidOrNull(_ v: Any?, _ label: String) throws -> Any {
        guard let v, !(v is NSNull) else { return NSNull() }
        return try requireUUID(v, label)
    }

    static func orNull(_ v: Any?) -> Any { v ?? NSNull() }

    // MARK: Canonical JSON and deterministic ids

    /// `JSON.stringify` of a key-sorted structure: the exact bytes the reference hashes for derived ids and source digests.
    public static func canonicalJSON(_ value: Any) -> String {
        switch value {
        case is NSNull: return "null"
        case let s as String: return quote(s)
        case let a as [Any]: return "[" + a.map(canonicalJSON).joined(separator: ",") + "]"
        case let o as [String: Any]: return "{" + o.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }.map { quote($0) + ":" + canonicalJSON(o[$0]!) }.joined(separator: ",") + "}"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return CFNumberIsFloatType(n) && n.doubleValue.rounded() != n.doubleValue ? "\(n.doubleValue)" : "\(n.int64Value)"
        default: return "null"
        }
    }

    private static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    static func sha256Bytes(_ s: String) -> [UInt8] { Array(SHA256.hash(data: Data(s.utf8))) }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// Deterministic uuid-shaped key from a family's natural key (version nibble 5, RFC variant).
    public static func derivedRowId(_ family: String, _ parts: Any...) -> String {
        let bytes = sha256Bytes(canonicalJSON([family] + parts))
        var h = Array(hex(Array(bytes[0..<16])))
        h[12] = "5"
        h[16] = Array("89ab")[Int(bytes[8] & 3)]
        let s = String(h)
        return "\(s.prefix(8))-\(s.dropFirst(8).prefix(4))-\(s.dropFirst(12).prefix(4))-\(s.dropFirst(16).prefix(4))-\(s.dropFirst(20))"
    }

    // MARK: Generic -> typed

    public static func toTyped(_ family: AppDataFamily, _ row: Object) throws -> Object {
        if row["deleted_at"] is String { throw AppDataError.invalid("tombstone_has_no_typed_row", family.rawValue) }
        func r(_ k: String) throws -> Any { guard let v = row[k] else { throw AppDataError.malformed("row.\(k)") }; return v }
        let version = try versionToNumber(row["row_version"])
        switch family {
        case .personalPin:
            let type = row["resource_type"] as? String ?? "", resource = row["resource_id"] as? String ?? ""
            try pinInvariant(type, resource, row["thread_id"] as? String)
            return ["id": try r("id"), "workspace_id": try r("workspace_id"), "actor_id": try r("created_by_actor_id"), "row_version": version,
                    "thread_id": orNull(row["thread_id"]), "resource_type": type, "resource_id": resource, "channel_id": orNull(row["channel_id"]),
                    "scope_id": orNull(row["scope_id"]), "root_record_id": orNull(row["root_record_id"]), "pinned": try r("pinned"),
                    "pinned_at": orNull(row["pinned_at"]), "order_position": orNull(row["order_position"]), "updated_at": try r("updated_at")]
        case .resourceViewState:
            return ["workspace_id": try r("workspace_id"), "viewer_actor_id": try r("created_by_actor_id"), "resource_type": try r("resource_type"),
                    "resource_id": try r("resource_id"), "scope_id": try r("scope_id"), "channel_id": try r("channel_id"),
                    "viewed_activity_version": try counterToTyped(row["viewed_activity_version"]), "row_version": version,
                    "created_at": try r("created_at"), "updated_at": try r("updated_at")]
        case .scopeOrder:
            return ["id": try r("created_by_actor_id"), "workspace_id": try r("workspace_id"), "actor_id": try r("created_by_actor_id"), "row_version": version,
                    "scope_ids": try r("scope_ids"), "updated_at": try r("updated_at")]
        case .feedSubscription:
            let source = try normalizeFeedSource(try r("source"))
            guard sourceKeyDigest(source) == row["source_key"] as? String else { throw AppDataError.invalid("source_key_mismatch", String(describing: row["id"] ?? "")) }
            return ["id": try r("id"), "schema_version": try r("schema_version"), "workspace_id": try r("workspace_id"),
                    "reader_actor_id": try r("created_by_actor_id"), "source": source, "source_key": typedSourceKey(source), "title": orNull(row["title"]),
                    "status": try r("status"), "row_version": version, "created_at": try r("created_at"), "updated_at": try r("updated_at")]
        case .feedItemState:
            return ["id": try r("id"), "schema_version": try r("schema_version"), "workspace_id": try r("workspace_id"),
                    "reader_actor_id": try r("created_by_actor_id"), "subscription_id": try r("subscription_id"), "item_id": try r("item_id"),
                    "read": try r("read"), "dismissed": try r("dismissed"), "saved": try r("saved"),
                    "row_version": version, "updated_at": try r("updated_at")]
        }
    }

    // MARK: Typed -> generic

    /// The row key and `data` for a typed record. System fields are never included.
    public static func toGeneric(_ family: AppDataFamily, _ typed: Object) throws -> (key: String, data: Object) {
        switch family {
        case .personalPin:
            // Legacy rows predate resource_type/resource_id; the thread id is the identity.
            let type = (typed["resource_type"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "thread"
            let resource = try requireUUID(typed["resource_id"] ?? typed["thread_id"], "resource_id")
            let thread: String? = type == "thread" ? resource : nil
            if let t = typed["thread_id"] as? String, type == "thread", t.lowercased() != resource { throw AppDataError.invalid("pin_thread_invariant", resource) }
            try pinInvariant(type, resource, thread)
            let data: Object = ["resource_type": type, "resource_id": resource, "thread_id": orNull(thread), "channel_id": try uuidOrNull(typed["channel_id"], "channel_id"),
                                "scope_id": try uuidOrNull(typed["scope_id"], "scope_id"), "root_record_id": try uuidOrNull(typed["root_record_id"], "root_record_id"),
                                "pinned": typed["pinned"] as Any, "pinned_at": orNull(typed["pinned_at"] is NSNull ? nil : typed["pinned_at"]),
                                "order_position": orNull(typed["order_position"] is NSNull ? nil : typed["order_position"])]
            return (try requireUUID(typed["id"], "id"), try validateRow(family, data))
        case .resourceViewState:
            let type = typed["resource_type"] as? String ?? "", resource = try requireUUID(typed["resource_id"], "resource_id")
            let data: Object = ["resource_type": type, "resource_id": resource, "scope_id": try requireUUID(typed["scope_id"], "scope_id"),
                                "channel_id": try requireUUID(typed["channel_id"], "channel_id"),
                                "viewed_activity_version": try counterToWire(typed["viewed_activity_version"] ?? 0)]
            return (derivedRowId("resource_view_state", type, resource), try validateRow(family, data))
        case .scopeOrder:
            let ids = try ((typed["scope_ids"] as? [Any]) ?? []).enumerated().map { try requireUUID($1, "scope_ids[\($0)]") }
            return (derivedRowId("scope_order"), try validateRow(family, ["scope_ids": ids]))
        case .feedSubscription:
            let source = try normalizeFeedSource(typed["source"] as Any)
            let data: Object = ["schema_version": typed["schema_version"] ?? 1, "source": source, "source_key": sourceKeyDigest(source),
                                "title": orNull(typed["title"] is NSNull ? nil : typed["title"]), "status": typed["status"] as Any]
            return (try requireUUID(typed["id"], "id"), try validateRow(family, data))
        case .feedItemState:
            let item = try itemId(typed["item_id"])
            let data: Object = ["schema_version": typed["schema_version"] ?? 1, "subscription_id": try requireUUID(typed["subscription_id"], "subscription_id"),
                                "item_id": item, "read": typed["read"] as Any, "dismissed": typed["dismissed"] as Any, "saved": typed["saved"] as Any]
            return (try requireUUID(typed["id"], "id"), try validateRow(family, data))
        }
    }

    /// The key a client uses when it first creates a row for a natural key.
    public enum NewRowKey {
        public static func personalPin(type: String, resourceId: String) -> String { derivedRowId("personal_pin", type, resourceId) }
        public static func resourceViewState(type: String, resourceId: String) -> String { derivedRowId("resource_view_state", type, resourceId) }
        public static var scopeOrder: String { derivedRowId("scope_order") }
        public static func feedSubscription(source: Any) throws -> String { derivedRowId("feed_subscription", sourceKeyDigest(try normalizeFeedSource(source))) }
        public static func feedItemState(subscriptionId: String, itemId: String) throws -> String { derivedRowId("feed_item_state", subscriptionId, try AppDataCodec.itemId(itemId)) }
    }

    // MARK: Validation

    /// Every declared non-defaulted column must be present, no unknown column may appear, and each value must satisfy its declaration.
    public static func validateRow(_ family: AppDataFamily, _ data: Object) throws -> Object {
        let columns = family.columns
        for key in data.keys where columns[key] == nil { throw AppDataError.invalid("unknown_column", "\(family.rawValue).\(key)") }
        for (name, def) in columns {
            guard let value = data[name] else {
                if !def.nullable, !def.hasDefault { throw AppDataError.invalid("required_column", "\(family.rawValue).\(name)") }
                continue
            }
            try def.validate(value, column: name, family: family)
        }
        return data
    }

    /// A partial update: only mutable declared columns, each valid, and at least one.
    public static func validateUpdate(_ family: AppDataFamily, _ data: Object) throws {
        guard !data.isEmpty else { throw AppDataError.invalid("empty_update", family.rawValue) }
        for (name, value) in data {
            guard let def = family.columns[name] else { throw AppDataError.invalid("unknown_column", "\(family.rawValue).\(name)") }
            if def.immutable { throw AppDataError.invalid("immutable_column", "\(family.rawValue).\(name)") }
            try def.validate(value, column: name, family: family)
        }
    }

    static func validateJSONColumn(family: AppDataFamily, column: String, _ value: Any) throws {
        let bytes = Data(canonicalJSON(value).utf8).count
        switch (family, column) {
        case (.scopeOrder, "scope_ids"):
            guard bytes <= 65_536, let ids = value as? [Any], ids.count <= 1000, ids.allSatisfy({ ($0 as? String)?.count == 36 })
            else { throw AppDataError.invalid("bad_json", "scope_order.scope_ids") }
        case (.feedSubscription, "source"):
            guard bytes <= 16_384, let object = value as? Object, (try? normalizeFeedSource(object)) != nil else { throw AppDataError.invalid("bad_json", "feed_subscription.source") }
        default: throw AppDataError.invalid("bad_json", "\(family.rawValue).\(column)")
        }
    }

    static let pinTypes = ["thread", "task", "document", "channel"]

    static func pinInvariant(_ type: String, _ resource: String, _ thread: String?) throws {
        guard pinTypes.contains(type) else { throw AppDataError.invalid("bad_pin_type", type) }
        if type == "thread" ? thread != resource : thread != nil { throw AppDataError.invalid("pin_thread_invariant", "\(type):\(resource)") }
    }

    static func itemId(_ v: Any?) throws -> String {
        guard let s = v as? String, !s.isEmpty, s.utf8.count <= 2048 else { throw AppDataError.invalid("bad_item_id", "") }
        return s
    }

    // MARK: Feed sources

    /// Same normalisation Tower applies on subscribe. URLs whose WHATWG normal form cannot be reproduced exactly here are refused
    /// rather than hashed differently from other clients (non-ASCII, whitespace, dot segments, percent escapes).
    public static func normalizeFeedSource(_ source: Any) throws -> Object {
        guard let s = source as? Object else { throw AppDataError.invalid("bad_feed_source", "") }
        let keys = Set(s.keys)
        if s["kind"] as? String == "wapp" {
            guard keys.isSubset(of: ["kind", "autopilot_connection_id", "installation_id", "feed_id", "endpoint", "format"]),
                  let connection = s["autopilot_connection_id"] as? String, isUUID(connection), let installation = s["installation_id"] as? String, isUUID(installation),
                  let feed = s["feed_id"] as? String, feed.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression) != nil, feed != "list",
                  s["endpoint"] as? String == "/feed/\(feed)", s["format"] as? String == "jsonfeed-1.1"
            else { throw AppDataError.invalid("bad_feed_source", "") }
            return ["kind": "wapp", "autopilot_connection_id": connection.lowercased(), "installation_id": installation.lowercased(), "feed_id": feed,
                    "endpoint": "/feed/\(feed)", "format": "jsonfeed-1.1"]
        }
        if s["kind"] as? String == "public" {
            guard keys.isSubset(of: ["kind", "url", "format"]), let raw = s["url"] as? String, raw.count <= 4096, let format = s["format"] as? String,
                  ["jsonfeed-1.1", "rss"].contains(format), let url = normalizedURL(raw) else { throw AppDataError.invalid("bad_feed_source", "") }
            return ["kind": "public", "url": url, "format": format]
        }
        throw AppDataError.invalid("bad_feed_source", "")
    }

    private static func normalizedURL(_ raw: String) -> String? {
        guard raw.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }), !raw.contains("%"), var c = URLComponents(string: raw),
              let scheme = c.scheme?.lowercased(), ["https", "http"].contains(scheme), let host = c.host?.lowercased(), !host.isEmpty,
              c.user == nil, c.password == nil else { return nil }
        let segments = c.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(".") , !segments.contains("..") else { return nil }
        c.scheme = scheme; c.host = host; c.fragment = nil
        if (scheme == "https" && c.port == 443) || (scheme == "http" && c.port == 80) { c.port = nil }
        if c.path.isEmpty { c.path = "/" }
        return c.string
    }

    public static func typedSourceKey(_ source: Object) -> [Any] {
        source["kind"] as? String == "wapp"
            ? ["wapp", source["autopilot_connection_id"] as Any, source["installation_id"] as Any, source["feed_id"] as Any]
            : ["public", source["url"] as Any]
    }

    public static func sourceKeyDigest(_ source: Object) -> String { hex(sha256Bytes(canonicalJSON(typedSourceKey(source)))) }
}

private extension Character { var isASCIIDigit: Bool { isASCII && isNumber } }

/// ISO-8601 timestamps with microsecond fractions, as Postgres emits them.
enum AppDataTime {
    static func parse(_ s: String) -> Date? {
        let a = ISO8601DateFormatter(); a.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let b = ISO8601DateFormatter(); b.formatOptions = [.withInternetDateTime]
        // Fractions longer than milliseconds are truncated for parsing only; the wire string is never rewritten.
        let trimmed = s.replacingOccurrences(of: #"(\.\d{3})\d+"#, with: "$1", options: .regularExpression)
        return a.date(from: trimmed) ?? b.date(from: trimmed)
    }
}
