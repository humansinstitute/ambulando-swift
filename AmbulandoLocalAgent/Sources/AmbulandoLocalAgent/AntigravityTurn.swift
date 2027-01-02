import Foundation

/// One fresh ACP session per job. No client filesystem, terminal or MCP capabilities.
struct AntigravityTurn {
    typealias Object = [String: Any]
    let process: ManagedProcess
    let directory: String
    let prompt: String
    let approveAll: Bool
    let autoApproveOnce: Bool
    private(set) var session: String?
    private var messageID: String?
    private(set) var answer = ""
    private(set) var finished = false
    private(set) var missingModel = false
    private(set) var failed = false

    init(process: ManagedProcess, directory: String, prompt: String, approveAll: Bool, autoApproveOnce: Bool = false) {
        self.autoApproveOnce = autoApproveOnce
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

    private var pending: (id: Any, permission: ACPPermission)?
    var permission: ACPPermission? { pending?.permission }
    private(set) var permissionDeclined = false

    mutating func resolve(_ choice: ACPPermission.Choice?) {
        guard let pending else { return }
        self.pending = nil
        var outcome = ["outcome": "cancelled"]
        if let choice, let option = pending.permission.options[choice] {
            outcome = ["outcome": "selected", "optionId": option]
        }
        permissionDeclined = choice == .deny || outcome["optionId"] == nil
        send(["id": pending.id, "result": ["outcome": outcome]])
    }

    private var expected = 1
    mutating func receive(_ frame: Object) -> LocalAgentProgress? {
        if let method = frame["method"] as? String {
            if let id = frame["id"] {
                if method == "session/request_permission" || method == "requestPermission" {
                    guard expected == 3, !finished, !failed, pending == nil, let session,
                          let params = frame["params"] as? Object,
                          params["sessionId"] as? String == session,
                          let permission = ACPPermission(params, directory: directory) else {
                        send(["id": id, "result": ["outcome": ["outcome": "cancelled"]]])
                        permissionDeclined = true
                        return nil
                    }
                    pending = (id, permission)
                    if approveAll || autoApproveOnce { resolve(.once) }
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
            let models = result["models"] as? [String: Any]
            let options = result["configOptions"] as? [[String: Any]]
            func populated(_ value: Any?) -> Bool {
                (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            guard populated(models?["currentModelId"]) || options?.contains(where: {
                $0["id"] as? String == "model" && populated($0["currentValue"])
            }) == true else {
                missingModel = true
                failed = true
                return nil
            }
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

struct ACPPermission: Sendable {
    enum Choice: String, Sendable {
        case once = "allow_once", always = "allow_always", deny = "reject_once"
    }

    let detail: String
    let options: [Choice: String]

    init?(_ params: [String: Any], directory: String) {
        guard let entries = params["options"] as? [[String: Any]] else { return nil }
        var choices = [Choice: String]()
        var ids = Set<String>()
        for entry in entries {
            guard let id = entry["optionId"] as? String, !id.isEmpty, ids.insert(id).inserted else { return nil }
            guard let token = entry["kind"] as? String else { continue }
            guard let choice = Choice(rawValue: token) else { continue }
            choices[choice] = choices[choice] ?? id
        }
        guard choices[.once] != nil || choices[.always] != nil else { return nil }
        options = choices
        let tool = params["toolCall"] as? [String: Any]
        let title = tool?["title"] as? String ?? "Unspecified tool"
        let input = tool?["rawInput"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
        let description = title + "\n" + (input.map { String(decoding: $0, as: UTF8.self) } ?? "")
        detail = "Working folder: \(directory)\n\nTool request:\n" + description.prefix(900) + (description.count > 900 ? "…" : "")
    }

    // The host can run outside the app process. Use a local system dialog,
    // bounded by both the process lifetime and the host's idle watchdog.
    func ask(process: ManagedProcess) async -> Choice? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: self.dialog(process: process))
            }
        }
    }

    private func dialog(process: ManagedProcess) -> Choice? {
        guard !process.hasExited else { return nil }
        var fields = [
            kCFUserNotificationAlertHeaderKey as String: "Ambulando • Antigravity permission",
            kCFUserNotificationAlertMessageKey as String: detail,
            kCFUserNotificationDefaultButtonTitleKey as String: "Deny",
            kCFUserNotificationAlternateButtonTitleKey as String: options[.once] == nil ? "Always allow" : "Allow once"
        ]
        if options[.once] != nil && options[.always] != nil {
            fields[kCFUserNotificationOtherButtonTitleKey as String] = "Always allow"
        }
        guard let notice = CFUserNotificationCreate(nil, 60, 0, nil, fields as CFDictionary) else { return nil }
        defer { CFUserNotificationCancel(notice) }
        let deadline = ContinuousClock.now + .seconds(60)
        while !process.hasExited && ContinuousClock.now < deadline {
            var flags: CFOptionFlags = 0
            guard CFUserNotificationReceiveResponse(notice, 0.25, &flags) == 0 else { continue }
            switch flags & 3 {
            case 0: return .deny
            case 1: return options[.once] == nil ? .always : .once
            case 2: return .always
            default: return nil
            }
        }
        return nil
    }
}
