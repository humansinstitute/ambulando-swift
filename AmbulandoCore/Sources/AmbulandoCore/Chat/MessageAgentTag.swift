import Foundation

/// An append-only edit, rebased on the server record before signing. Existing routing entries
/// are retained, including entries the current client does not understand.
public enum MessageAgentTag {
    public static func edit(_ message: MessageRecord, agent: Mention) -> (body: String, mentions: [[String: Any]])? {
        let raw = (try? JSONSerialization.jsonObject(with: message.raw)) as? [String: Any] ?? [:]
        let metadata = raw["metadata"] as? [String: Any] ?? [:]
        var mentions = (raw["mentions"] as? [[String: Any]]) ?? []
        for entry in (metadata["mentions"] as? [[String: Any]]) ?? [] where !mentions.contains(where: {
            ($0["type"] as? String) == (entry["type"] as? String) && ($0["npub"] as? String) == (entry["npub"] as? String)
        }) { mentions.append(entry) }
        let visible = MessageRevisionDraft(body: message.body).mentions
        let hasVisible = visible.contains { $0.type == .agent && $0.npub == agent.npub }
        let hasRouting = mentions.contains { $0["type"] as? String == "agent" && $0["npub"] as? String == agent.npub }
        guard !hasVisible || !hasRouting else { return nil }
        for mention in visible + [agent] where !mentions.contains(where: { $0["type"] as? String == mention.type.rawValue && $0["npub"] as? String == mention.npub }) {
            mentions.append(mention.requestObject)
        }
        let body = hasVisible ? message.body : message.body + (message.body.isEmpty ? "" : "\n\n") + agent.token
        return (body, mentions)
    }
}
