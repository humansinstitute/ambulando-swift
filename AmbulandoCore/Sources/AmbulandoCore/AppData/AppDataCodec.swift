import CryptoKit
import Foundation

/// Typed Flight Deck PG record shape <-> generic App Data row for the one generic family. "Typed" is the shape the typed
/// resource-view-state routes deliver (the shape `ViewStateRecord` already consumes); "generic" is a v5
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
        case .resourceViewState, .fileResourceViewState:
            var typed: Object = ["workspace_id": try r("workspace_id"), "viewer_actor_id": try r("created_by_actor_id"), "resource_type": try r("resource_type"),
                    "resource_id": try r("resource_id"), "scope_id": try r("scope_id"), "channel_id": try r("channel_id"),
                    "viewed_activity_version": try counterToTyped(row["viewed_activity_version"]), "row_version": version,
                    "created_at": try r("created_at"), "updated_at": try r("updated_at")]
            // Release 2 rows carry the viewer's personal inbox state; a release 1 row has none of these keys and keeps its exact shape.
            if let inbox = row["inbox_version"] {
                guard let n = strictInt(inbox), n >= 0 else { throw AppDataError.invalid("bad_int", "inbox_version") }
                typed["inbox_version"] = n
                for key in ["inbox_dismissed_activity_version", "inbox_unread_activity_version"] {
                    typed[key] = (row[key] == nil || row[key] is NSNull) ? NSNull() : try counterToTyped(row[key])
                }
            }
            return typed
        }
    }

    // MARK: Typed -> generic

    /// The row key and `data` for a typed record. System fields are never included.
    public static func toGeneric(_ family: AppDataFamily, _ typed: Object) throws -> (key: String, data: Object) {
        switch family {
        case .resourceViewState, .fileResourceViewState:
            let type = typed["resource_type"] as? String ?? "", resource = try requireUUID(typed["resource_id"], "resource_id")
            let data: Object = ["resource_type": type, "resource_id": resource, "scope_id": try requireUUID(typed["scope_id"], "scope_id"),
                                "channel_id": try requireUUID(typed["channel_id"], "channel_id"),
                                "viewed_activity_version": try counterToWire(typed["viewed_activity_version"] ?? 0)]
            return (derivedRowId("resource_view_state", type, resource), try validateRow(family, data))
        }
    }

    /// The key a client uses when it first creates a row for a natural key.
    public enum NewRowKey {
        /// Both partitions derive the key from the resource, as the server's adapter does, so an adapter row and a client row never differ.
        public static func resourceViewState(type: String, resourceId: String) -> String { derivedRowId("resource_view_state", type, resourceId) }
    }

    // MARK: Validation

    /// Every declared non-defaulted column must be present, no unknown column may appear, and each value must satisfy its declaration.
    public static func validateRow(_ family: AppDataFamily, _ data: Object, profile: AppDataProfile = .v52) throws -> Object {
        let columns = family.columns(for: profile)
        guard !columns.isEmpty else { throw AppDataError.invalid("family_not_in_profile", family.rawValue) }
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
    public static func validateUpdate(_ family: AppDataFamily, _ data: Object, profile: AppDataProfile = .v52) throws {
        guard !data.isEmpty else { throw AppDataError.invalid("empty_update", family.rawValue) }
        for (name, value) in data {
            guard let def = family.columns(for: profile)[name] else { throw AppDataError.invalid("unknown_column", "\(family.rawValue).\(name)") }
            if def.immutable { throw AppDataError.invalid("immutable_column", "\(family.rawValue).\(name)") }
            try def.validate(value, column: name, family: family)
        }
    }

}

private extension Character { var isASCIIDigit: Bool { isASCII && isNumber } }
