import Foundation

/// One fresh ACP session per job. No client filesystem, terminal or MCP capabilities.
struct AntigravityTurn {
    typealias Object = [String: Any]
    let process: ManagedProcess
    let directory: String
    let prompt: String
    let approveAll: Bool
    private(set) var session: String?
    private var messageID: String?
    private(set) var answer = ""
    private(set) var finished = false
    private(set) var failed = false

    init(process: ManagedProcess, directory: String, prompt: String, approveAll: Bool) {
        self.approveAll = approveAll
        self.process = process
        self.directory = directory
        self.prompt = prompt
        send(["id": 1, "method": "initialize", "params": [
            "protocolVersion": 1, "clientCapabilities": Object()
        ] as Object])
    }

    @discardableResult
    private mutating func send(_ frame: Object) -> Bool {
        var rpc = frame
        rpc["jsonrpc"] = "2.0"
        guard let data = try? JSONSerialization.data(withJSONObject: rpc),
              process.send(String(decoding: data, as: UTF8.self), bounded: true) else {
            failed = true
            return false
        }
        return true
    }

    mutating func cancel() {
        if let session, !finished {
            send(["method": "session/cancel", "params": ["sessionId": session]])
        }
    }

    private var expected = 1
    mutating func receive(_ frame: Object) -> LocalAgentProgress? {
        if let method = frame["method"] as? String {
            if let id = frame["id"] {
                if method == "session/request_permission" || method == "requestPermission" {
                    // Some ACP versions still delegate individual decisions to the client.
                    var outcome = ["outcome": "cancelled"]
                    if approveAll, expected == 3, !finished, !failed, let session,
                       let params = frame["params"] as? Object,
                       params["sessionId"] as? String == session,
                       let options = params["options"] as? [Object],
                       let once = options.first(where: { $0["kind"] as? String == "allow_once" }),
                       let option = once["optionId"] as? String, !option.isEmpty {
                        outcome = ["outcome": "selected", "optionId": option]
                    }
                    send(["id": id, "result": ["outcome": outcome]])
                } else {
                    send(["id": id, "error": ["code": -32601, "message": "Unsupported"] as Object])
                }
                return nil
            }
            guard method == "session/update" || method == "session/notification",
                  let session, let params = frame["params"] as? Object,
                  params["sessionId"] as? String == session,
                  let update = params["update"] as? Object else { return nil }
            switch update["sessionUpdate"] as? String {
            case "agent_message_chunk":
                guard let content = update["content"] as? Object, content["type"] as? String == "text",
                      let text = content["text"] as? String else { return nil }
                let id = update["messageId"] as? String
                if id != messageID { answer = ""; messageID = id }
                answer += text
                return .thinking
            case "agent_thought_chunk": return .thinking
            case "tool_call":
                answer = ""
                return .tool("")
            case "tool_call_update":
                let status = update["status"] as? String
                return .tool("", succeeded: status == "completed" ? true : status == "failed" ? false : nil)
            default: return nil
            }
        }
        guard frame["id"] as? Int == expected else { return nil }
        guard frame["error"] == nil, let result = frame["result"] as? Object else {
            failed = true
            return nil
        }
        switch expected {
        case 1:
            guard result["protocolVersion"] as? Int == 1 else { failed = true; return nil }
            send(["id": 2, "method": "session/new", "params": ["cwd": directory, "mcpServers": []] as Object])
        case 2:
            guard let id = result["sessionId"] as? String, !id.isEmpty else { failed = true; return nil }
            session = id
            send(["id": 3, "method": "session/prompt", "params": [
                "sessionId": id, "prompt": [["type": "text", "text": prompt]]
            ] as Object])
        default:
            finished = true
            failed = result["stopReason"] as? String != "end_turn"
        }
        expected += 1
        return nil
    }
}
