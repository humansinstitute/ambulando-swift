import Foundation
import CoreFoundation

/// Construct once per document with a store bound to a verified workspace, channel,
/// actor and file. Only return public row JSON. An unavailable store never falls
/// back to page memory or browser storage.
public struct QuickDataBridge: Sendable {
    public enum Operation: Sendable, Equatable {
        case get(String), list(String?), set(String, Int64, Data)
        case add(String, Data), changeOwn(String, String, Int64, Data?)
    }

    public enum Failure: Error { case invalid, conflict }
    private let execute: @Sendable (Operation) async throws -> Data

    public init(execute: @escaping @Sendable (Operation) async throws -> Data) {
        self.execute = execute
    }

    public func handle(_ body: String) async -> String {
        var seq: Int64 = 0
        do {
            guard body.utf8.count <= 65536,
                  let req = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
            else { throw Failure.invalid }
            seq = try Self.number(req["seq"], minimum: 1)
            let result = try await execute(Self.operation(req))
            _ = try JSONSerialization.jsonObject(with: result, options: .fragmentsAllowed)
            guard let text = String(data: result, encoding: .utf8) else { throw Failure.invalid }
            return #"{"seq":\#(seq),"result":\#(text)}"#
        } catch Failure.conflict {
            return #"{"seq":\#(seq),"error":"Conflict"}"#
        } catch {
            return #"{"seq":\#(seq),"error":"Quick Data unavailable"}"#
        }
    }

    private static func number(_ value: Any?, minimum: Int64) throws -> Int64 {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let i = Int64(n.stringValue), (minimum...9007199254740991).contains(i)
        else { throw Failure.invalid }
        return i
    }

    private static func operation(_ req: [String: Any]) throws -> Operation {
        func fields(_ allowed: String...) throws {
            guard Set(req.keys).isSubset(of: allowed + ["op", "seq"]) else { throw Failure.invalid }
        }
        func name(_ key: String) throws -> String {
            guard let s = req[key] as? String, (1...128).contains(s.utf8.count),
                  s.utf8.allSatisfy({ byte in
                      (48...57).contains(byte) || (65...90).contains(byte) ||
                      (97...122).contains(byte) || [45,46,58,95].contains(byte)
                  }) else { throw Failure.invalid }
            return s
        }
        func payload(object: Bool) throws -> Data {
            guard let value = req["data"], !object || value is [String: Any] else { throw Failure.invalid }
            let data = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
            guard data.count <= 32768 else { throw Failure.invalid }
            return data
        }
        let op = try name("op")
        switch op {
        case "get":
            try fields("key")
            return .get(try name("key"))
        case "list":
            try fields("collection")
            return .list(req["collection"] == nil ? nil : try name("collection"))
        case "set":
            try fields("key", "version", "data")
            return try .set(name("key"), number(req["version"], minimum: 0), payload(object: false))
        case "add":
            try fields("collection", "data")
            return try .add(name("collection"), payload(object: true))
        case "update", "delete":
            if op == "update" { try fields("collection", "id", "version", "data") }
            else { try fields("collection", "id", "version") }
            return try .changeOwn(name("collection"), name("id"), number(req["version"], minimum: 1),
                                  op == "update" ? payload(object: true) : nil)
        default: throw Failure.invalid
        }
    }
}
