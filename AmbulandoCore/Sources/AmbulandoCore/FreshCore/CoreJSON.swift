import Foundation
import CoreFoundation

public struct FreshCoreError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let status: Int?
    public init(_ code: String, status: Int? = nil) { self.code = code; self.status = status }
    public var errorDescription: String? {
        switch code {
        case "agent_comment_execution_unavailable": return "Agent execution from comments is unavailable. Remove the agent mention to save this comment; person mentions are supported."
        case "application_update_required": return "This workspace needs an app storage update. Cached work is still available."
        case "application_newer_installed": return "This workspace uses a newer Ambulando data model. Update Ambulando to open it."
        case "application_upgrade_unavailable": return "This version of Ambulando cannot safely update this workspace's data model."
        case "application_already_installed": return "This workspace is already set up for this version of Ambulando."
        case "installation_base_changed": return "The workspace changed while the review was prepared. Review the update again."
        case "application_runtime_validation_pending": return "This fresh workspace is awaiting native workflow validation."
        case "private_object_request_invalid": return "This private upload needs a valid target and must be between 1 byte and 8 MiB."
        case "object_integrity_mismatch": return "The content does not match its saved digest and size."
        case "backend_boundary_changed", "installation_boundary_changed", "identity_changed": return "The connection or signing identity changed. Return to the original workspace to retry."
        case "workspace_access_removed": return "Workspace access is no longer available. Local drafts and pending changes are preserved."
        case "fresh_operation_unsupported": return "This action is not yet available for this app workspace."
        case "stale_file_version": return "A newer File version is available. Your changes remain private."
        default:
            let safe = String(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }.prefix(80))
            return "The app workspace could not complete this action (\(safe)). Your local work is preserved."
        }
    }
}

/// Bounded, lossless JSON values keep generic rows and future app columns intact.
public enum CoreJSON: Sendable, Equatable, Codable {
    case object([String: CoreJSON]), array([CoreJSON]), string(String), integer(Int64), decimal(String), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self), abs(Double(i)) <= 9_007_199_254_740_991 { self = .integer(i) }
        else if let n = try? c.decode(Decimal.self) {
            let text = NSDecimalNumber(decimal: n).stringValue
            guard NSDecimalNumber(decimal: n).doubleValue.isFinite else { throw FreshCoreError("unsupported_json_number") }
            self = .decimal(text)
        }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([CoreJSON].self) { self = .array(a) }
        else if let o = try? c.decode([String: CoreJSON].self) { self = .object(o) }
        else { throw FreshCoreError("unsupported_json_number") }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .string(let s): try c.encode(s)
        case .integer(let i): try c.encode(i)
        case .decimal(let s): guard let n = Decimal(string: s, locale: Locale(identifier: "en_US_POSIX")) else { throw FreshCoreError("unsupported_json_number") }; try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> CoreJSON? { if case .object(let o) = self { o[key] } else { nil } }
    public var text: String? { if case .string(let s) = self { s } else { nil } }
    public var number: Int64? { if case .integer(let i) = self { i } else { nil } }
    public var flag: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var values: [CoreJSON]? { if case .array(let a) = self { a } else { nil } }
    public var fields: [String: CoreJSON]? { if case .object(let o) = self { o } else { nil } }

    /// ECMAScript sorted-object canonical bytes, including array-index property ordering.
    /// Fractions use the same bounded six-significant-digit subset as Android.
    public func canonicalData() throws -> Data { Data(try canonical(depth: 0).utf8) }
    /// Cross-client manifests use Android's bounded decimal subset; ordinary row geometry retains decimal precision.
    public func manifestCanonicalData() throws -> Data {
        func validate(_ value: CoreJSON) throws {
            switch value {
            case .decimal(let text):
                guard let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { throw FreshCoreError("unsupported_manifest_number") }
                let digits = text.filter { $0.isNumber }.drop(while: { $0 == "0" }).count
                let number = NSDecimalNumber(decimal: decimal).doubleValue
                guard digits <= 6, abs(number) >= 0.000001, abs(number) <= 1_000_000,
                      Decimal(string: String(number), locale: Locale(identifier: "en_US_POSIX")) == decimal else { throw FreshCoreError("unsupported_manifest_number") }
            case .object(let o): for child in o.values { try validate(child) }
            case .array(let a): for child in a { try validate(child) }
            default: break
            }
        }
        try validate(self)
        return try canonicalData()
    }

    private func canonical(depth: Int) throws -> String {
        guard depth <= 64 else { throw FreshCoreError("json_depth_limit") }
        func index(_ s: String) -> UInt32? { guard let n = UInt32(s), n != UInt32.max, String(n) == s else { return nil }; return n }
        switch self {
        case .object(let o):
            let keys = o.keys.sorted { a, b in
                switch (index(a), index(b)) {
                case (let x?, let y?): return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.utf16.lexicographicallyPrecedes(b.utf16)
                }
            }
            return "{" + (try keys.map { NostrSerialization.quote($0) + ":" + (try o[$0]!.canonical(depth: depth + 1)) }).joined(separator: ",") + "}"
        case .array(let a): return "[" + (try a.map { try $0.canonical(depth: depth + 1) }).joined(separator: ",") + "]"
        case .string(let s): return NostrSerialization.quote(s)
        case .integer(let i): guard abs(Double(i)) <= 9_007_199_254_740_991 else { throw FreshCoreError("unsupported_json_number") }; return String(i)
        case .decimal(let s):
            guard let n = Decimal(string: s, locale: Locale(identifier: "en_US_POSIX")), NSDecimalNumber(decimal: n).doubleValue.isFinite else { throw FreshCoreError("unsupported_json_number") }
            return NSDecimalNumber(decimal: n).stringValue
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        }
    }
    public static func parse(_ data: Data, limit: Int = 2_000_000) throws -> CoreJSON {
        guard data.count <= limit else { throw FreshCoreError("json_size_limit") }
        // Bound nesting before Foundation decoding allocates a recursive tree.
        var depth = 0, quoted = false, escaped = false
        for b in data {
            if quoted { if escaped { escaped = false } else if b == 92 { escaped = true } else if b == 34 { quoted = false } }
            else if b == 34 { quoted = true }
            else if b == 123 || b == 91 { depth += 1; guard depth <= 64 else { throw FreshCoreError("json_depth_limit") } }
            else if b == 125 || b == 93 { depth -= 1; guard depth >= 0 else { throw FreshCoreError("invalid_json") } }
        }
        guard depth == 0, !quoted else { throw FreshCoreError("invalid_json") }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

enum CoreValidation {
    static func uuid(_ s: String) throws -> String {
        guard UUID(uuidString: s)?.uuidString.lowercased() == s else { throw FreshCoreError("invalid_core_uuid") }; return s
    }
    static func npub(_ s: String) throws -> String {
        guard let h = NostrKeys.publicKeyHex(npub: s), NostrKeys.npub(publicKeyHex: h) == s else { throw FreshCoreError("invalid_core_identity") }; return s
    }
    static func hash(_ s: String) -> Bool { s.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func token(_ s: String) -> Bool { !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,58,95].contains($0) } }
}
