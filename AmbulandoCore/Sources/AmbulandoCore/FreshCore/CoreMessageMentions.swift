import Foundation

enum CoreMessageMentions {
    static func validate(body: String, encoded: CoreJSON) throws -> [CoreJSON] {
        guard let rows = encoded.values, rows.count <= 32 else { throw FreshCoreError("invalid_message_mentions") }
        let pattern = try NSRegularExpression(pattern: "@\\[([^\\]\\r\\n]+)]\\(mention:(person|agent):([^()\\s]+)\\)")
        let text = body as NSString
        let tokens = Set(pattern.matches(in: body, range: NSRange(location: 0, length: text.length)).map {
            [text.substring(with: $0.range(at: 2)), text.substring(with: $0.range(at: 3)), text.substring(with: $0.range(at: 1))]
        })
        var seen = Set<[String]>()
        for row in rows {
            guard let fields = row.fields, Set(fields.keys) == ["type", "npub", "label"],
                  let type = row["type"]?.text, ["person", "agent"].contains(type), let npub = row["npub"]?.text,
                  NostrKeys.isValidNpub(npub), let label = row["label"]?.text, !label.isEmpty, label.utf16.count <= 256,
                  seen.insert([type, npub]).inserted, tokens.contains([type, npub, label]) else { throw FreshCoreError("message_mention_binding_mismatch") }
        }
        guard tokens == Set(rows.map { [$0["type"]!.text!, $0["npub"]!.text!, $0["label"]!.text!] }) else { throw FreshCoreError("message_mention_binding_mismatch") }
        return rows
    }
}
