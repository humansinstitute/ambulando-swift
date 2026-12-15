import CryptoKit
import Foundation

package enum FxError: Error { case invalid, unavailable, timeout, limit }

/// A closed, single-expression language. No user code, paths or host callbacks.
package struct FxProgram: Codable, Sendable {
    enum Operation: String, Codable { case uppercase, lowercase, count }
    let operation: Operation
    let input: String?
    package let file: String?
    package let directory: String?
    package let member: String?
    package let output: String?
    package let folder: String?
    let label: String

    package static func digest(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    package static func parse(_ source: String, digest: String) throws -> Self {
        let bytes = Data(source.utf8)
        guard bytes.count <= 8192, Self.digest(source) == digest else { throw FxError.invalid }
        let p = try JSONDecoder().decode(Self.self, from: bytes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard try encoder.encode(p) == bytes,
              [p.input, p.file, p.directory].compactMap({ $0 }).count == 1,
              (p.directory == nil) == (p.member == nil),
              p.folder == nil || p.output != nil,
              [p.file, p.directory].compactMap({ $0 }).allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }),
              [p.member, p.output, p.folder].compactMap({ $0 }).allSatisfy({
                  $0.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/) != nil
              }), !p.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, p.label.utf8.count <= 256
        else { throw FxError.invalid }
        return p
    }

    package func validate(keys: [String], permissions: [String]) throws {
        var required = [String]()
        if file != nil || directory != nil { required.append("fx.read") }
        if output != nil { required.append("fx.write") }
        guard keys == [input].compactMap({ $0 }), permissions.sorted() == required else { throw FxError.invalid }
    }

    package func transform(_ request: FxRequest) throws -> FxReply {
        let value: Any
        if let input {
            guard request.content == nil,
                  let object = try JSONSerialization.jsonObject(with: request.arguments) as? [String: Any],
                  object.count == 1, let item = object[input] else { throw FxError.invalid }
            value = item
        } else {
            guard let content = request.content, let text = String(data: content, encoding: .utf8) else { throw FxError.invalid }
            value = text
        }
        let transformed: Any
        switch (operation, value) {
        case (.uppercase, let text as String): transformed = text.uppercased()
        case (.lowercase, let text as String): transformed = text.lowercased()
        case (.count, let text as String): transformed = text.count
        case (.count, let items as [Any]): transformed = items.count
        case (.count, let fields as [String: Any]): transformed = fields.count
        default: throw FxError.invalid
        }
        let data = try JSONSerialization.data(withJSONObject: transformed, options: .fragmentsAllowed)
        let result = "\(label) \(transformed)"
        guard data.count <= 32768, result.utf16.count <= 32768 else { throw FxError.limit }
        return FxReply(result: result, data: data)
    }
}

package struct FxRequest: Codable, Sendable {
    package let source, digest: String
    let arguments: Data
    let content: Data?

    package init(source: String, digest: String, arguments: Data, content: Data?) throws {
        guard arguments.count <= 65536, (content?.count ?? 0) <= 32768 else { throw FxError.limit }
        self.source = source
        self.digest = digest
        self.arguments = arguments
        self.content = content
    }
}

package struct FxReply: Codable, Sendable {
    package let result: String
    package let data: Data
}
