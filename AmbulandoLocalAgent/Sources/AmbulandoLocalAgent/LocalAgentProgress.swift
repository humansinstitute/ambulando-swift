import Foundation

/// The only values allowed to cross from a provider event into public activity.
/// Never forward an unclassified stream line, tool name, argument, output or reasoning.
public struct LocalAgentProgress: Sendable, Equatable {
    let text: String
    private init(_ text: String) { self.text = text }

    static let startingCodex = Self("Starting Codex · waiting for the first turn…")
    static func starting(_ kind: BYOCLIKind) -> Self {
        kind == .codex ? .startingCodex : Self("Starting \(kind.title)…")
    }
    static let thinking = Self("Thinking…")

    static func tool(_ name: String, succeeded: Bool? = nil) -> Self {
        let label = switch name {
        case "Read", "read": "Read file"
        case "Write", "write": "Write file"
        case "Edit", "edit", "file_change": "Edit file"
        case "Glob", "Grep", "grep", "find", "ls": "Search files"
        case "Bash", "bash", "command_execution": "Run command"
        case "WebFetch", "web_fetch": "Fetch web page"
        case "WebSearch", "web_search": "Search the web"
        case "ambulando_host": "Check workspace"
        default: "Tool"
        }
        return Self(label + " · " + (succeeded.map { $0 ? "completed" : "failed" } ?? "started"))
    }

    static func pi(_ frame: [String: Any]) -> Self? {
        switch frame["t"] as? String {
        case "gw_req": return .thinking
        case "progress":
            let prefix = "Running tool "
            guard let text = frame["text"] as? String, text.hasPrefix(prefix) else { return nil }
            return .tool(String(text.dropFirst(prefix.count)))
        case "tool_event":
            guard let name = frame["tool"] as? String, let ok = frame["ok"] as? Bool else { return nil }
            return .tool(name, succeeded: ok)
        default: return nil
        }
    }

    private static func commentary(_ value: Any?) -> Self? {
        guard let raw = value as? String else { return nil }
        let line = SecretRedactor.redact(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        // Don't copy paths, URLs or command snippets embedded in a provider update.
        if line.contains("/") || line.contains("\\") || line.contains("`") { return .thinking }
        return Self(String(line.prefix(240)))
    }

    static func cli(_ obj: [String: Any], kind: BYOCLIKind) -> [Self] {
        guard let type = obj["type"] as? String else { return [] }
        switch kind {
        case .antigravity: return [] // ACP updates are scoped to the active session.
        case .openCode:
            if type == "step_start" { return [.thinking] }
            guard type == "tool_use", let part = obj["part"] as? [String: Any] else { return [] }
            let status = (part["state"] as? [String: Any])?["status"] as? String
            return [.tool(part["tool"] as? String ?? "", succeeded: status == "completed" ? true : status == "error" ? false : nil)]
        case .claudeCode:
            if type == "system", obj["subtype"] as? String == "init" { return [.thinking] }
            guard let message = obj["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { return [] }
            return blocks.compactMap { block in
                if type == "assistant", block["type"] as? String == "tool_use", let name = block["name"] as? String {
                    return .tool(name)
                }
                if type == "user", block["type"] as? String == "tool_result" {
                    return .tool("", succeeded: block["is_error"] as? Bool != true)
                }
                return nil
            }
        case .codex:
            if type == "turn.started" { return [.thinking] }
            if type == "event_msg", let payload = obj["payload"] as? [String: Any],
               payload["type"] as? String == "agent_message", payload["phase"] as? String == "commentary",
               let update = commentary(payload["message"]) { return [update] }
            guard ["item.started", "item.completed"].contains(type),
                  let item = obj["item"] as? [String: Any], let name = item["type"] as? String else { return [] }
            if name == "agent_message", type == "item.completed", item["phase"] as? String == "commentary",
               let update = commentary(item["text"]) { return [update] }
            guard ["command_execution", "file_change", "mcp_tool_call", "web_search"].contains(name) else { return [] }
            let ok = item["status"] as? String != "failed" && (item["exit_code"] as? Int ?? 0) == 0
            return [.tool(name, succeeded: type == "item.started" ? nil : ok)]
        }
    }
}

/// One ordered, bounded consumer per active chat. A slow NStack must never
/// back-pressure provider stdout, gateway responses or the final reply.
struct LocalAgentProgressStream: Sendable {
    let continuation: AsyncStream<LocalAgentProgress>.Continuation
    private let consumer: Task<Void, Never>

    init(jobId: String, publisher: AgentActivityPublisher) {
        let pair = AsyncStream.makeStream(of: LocalAgentProgress.self, bufferingPolicy: .bufferingNewest(12))
        continuation = pair.continuation
        consumer = Task {
            for await update in pair.stream {
                if Task.isCancelled { break }
                await publisher.progress(jobId: jobId, update: update)
            }
        }
    }

    func finish() async {
        continuation.finish()
        let deadline = Task {
            try await Task.sleep(for: .milliseconds(800))
            consumer.cancel()
        }
        await consumer.value
        deadline.cancel()
    }
}
