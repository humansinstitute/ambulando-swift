import Foundation
import Testing
@testable import AmbulandoLocalAgent

struct AntigravityPermissionTests {
    @Test func trustedDefault() throws {
        var config = ProviderConfiguration(mode: .byoCLISDK)
        config.cliKind = .antigravity
        #expect(!config.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: true))
        config.unrestrictedLocalExecution = true
        #expect(config.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: true))
        #expect(!config.implicitAntigravityApproval(jobKind: "chat", remote: true, trustedTrigger: true))
        #expect(!config.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: false))
        // A queued task may still carry a trusted creator in verified_author.
        #expect(!config.implicitAntigravityApproval(jobKind: "task", remote: false, trustedTrigger: true))
        config.unrestrictedLocalExecution = false
        #expect(!config.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: true))
        config.unrestrictedLocalExecution = true
        config.cliKind = .openCode
        #expect(!config.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: true))
        config.cliKind = .antigravity
        config.defaultApproveAll = false
        let saved = try JSONDecoder().decode(ProviderConfiguration.self, from: JSONEncoder().encode(config))
        #expect(!saved.implicitAntigravityApproval(jobKind: "chat", remote: false, trustedTrigger: true))
    }

    @Test func opaqueOptionIDsDoNotGrantPermission() {
        for option in [["optionId": "allow_once"], ["optionId": "allow_once", "kind": "allow-once"]] {
            #expect(ACPPermission(["options": [option]], directory: "/tmp") == nil)
        }
    }

    @Test func noPromptWithoutSelectedModel() async throws {
        let process = try ManagedProcess.launch(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        defer { process.closeInput() }
        for result: [String: Any] in [
            ["sessionId": "s", "configOptions": [["id": "mode", "currentValue": "plan"]]],
            ["sessionId": "s", "models": ["currentModelId": " "],
             "configOptions": [["id": "model", "currentValue": ""]]]
        ] {
            var turn = AntigravityTurn(process: process, directory: "/tmp", prompt: "test", approveAll: false)
            _ = turn.receive(["id": 1, "result": ["protocolVersion": 1]])
            _ = turn.receive(["id": 2, "result": result])
            #expect(turn.failed && turn.missingModel)
        }
        process.closeInput()
        var methods = [String]()
        for await line in process.lines {
            let frame = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            if let method = frame?["method"] as? String { methods.append(method) }
        }
        #expect(await process.wait() == 0)
        #expect(methods == ["initialize", "session/new", "initialize", "session/new"])
    }

    @Test func routing() async throws {
        let process = try ManagedProcess.launch(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        defer { process.closeInput() }
        let sessionResponse: [String: Any] = ["id": 2, "result": [
            "sessionId": "current", "configOptions": [["id": "model", "currentValue": "test"]]
        ] as [String: Any]]
        var turn = AntigravityTurn(process: process, directory: "/tmp", prompt: "test", approveAll: false)
        _ = turn.receive(["id": 1, "result": ["protocolVersion": 1]])
        _ = turn.receive(sessionResponse)
        let options = [["kind": "allow_once", "optionId": "one"], ["kind": "allow_always", "optionId": "all"],
                       ["kind": "reject_once", "optionId": "no"]]
        func request(_ id: Int, _ session: String = "current") -> [String: Any] {
            ["id": id, "method": "requestPermission", "params": ["sessionId": session, "options": options,
              "toolCall": ["title": "Read file"]] as [String: Any]]
        }
        _ = turn.receive(request(8, "foreign"))
        #expect(turn.permission == nil)
        _ = turn.receive(request(9))
        #expect(turn.permission?.detail.contains("Read file") == true)
        turn.resolve(.once)
        turn.resolve(.always)
        _ = turn.receive(request(10))
        turn.resolve(.deny)
        #expect(turn.permissionDeclined)
        _ = turn.receive(request(11))
        turn.resolve(nil)
        var auto = AntigravityTurn(process: process, directory: "/tmp", prompt: "test", approveAll: true)
        _ = auto.receive(["id": 1, "result": ["protocolVersion": 1]])
        _ = auto.receive(sessionResponse)
        _ = auto.receive(request(12))
        #expect(auto.permission == nil)
        _ = auto.receive(["id": 13, "method": "session/request_permission",
                          "params": ["sessionId": "current", "options": [options[1]]] as [String: Any]])
        #expect(auto.permission == nil)
        _ = auto.receive(["id": 14, "method": "session/request_permission",
                          "params": ["sessionId": "current", "options": [options[0]]] as [String: Any]])
        var implicit = AntigravityTurn(process: process, directory: "/tmp", prompt: "test", approveAll: false, autoApproveOnce: true)
        _ = implicit.receive(["id": 1, "result": ["protocolVersion": 1]])
        _ = implicit.receive(sessionResponse)
        _ = implicit.receive(request(15))
        _ = implicit.receive(request(16))
        _ = implicit.receive(["id": 17, "method": "session/request_permission",
                              "params": ["sessionId": "current", "options": [options[1]]] as [String: Any]])
        #expect(implicit.permissionDeclined)
        process.closeInput()
        var responses = [String]()
        for await line in process.lines {
            let frame = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            if let result = frame?["result"] as? [String: [String: String]], let outcome = result["outcome"],
               let id = frame?["id"] as? Int {
                responses.append("\(id) " + (outcome["optionId"] ?? outcome["outcome"] ?? ""))
            }
        }
        #expect(await process.wait() == 0)
        #expect(responses == ["8 cancelled", "9 one", "10 no", "11 cancelled", "12 one", "13 cancelled", "14 one",
                              "15 one", "16 one", "17 cancelled"])
    }
}
