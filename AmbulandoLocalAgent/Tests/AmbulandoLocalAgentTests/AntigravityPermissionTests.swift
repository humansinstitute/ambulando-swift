import Foundation
import Testing
@testable import AmbulandoLocalAgent

struct AntigravityPermissionTests {
    @Test func routing() async throws {
        let process = try ManagedProcess.launch(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        defer { process.closeInput() }
        var turn = AntigravityTurn(process: process, directory: "/tmp", prompt: "test", approveAll: false)
        _ = turn.receive(["id": 1, "result": ["protocolVersion": 1]])
        _ = turn.receive(["id": 2, "result": ["sessionId": "current"]])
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
        _ = auto.receive(["id": 2, "result": ["sessionId": "current"]])
        _ = auto.receive(request(12))
        #expect(auto.permission == nil)
        _ = auto.receive(["id": 13, "method": "session/request_permission",
                          "params": ["sessionId": "current", "options": [options[1]]] as [String: Any]])
        #expect(auto.permission != nil)
        auto.resolve(.always)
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
        #expect(responses == ["8 cancelled", "9 one", "10 no", "11 cancelled", "12 one", "13 all"])
    }
}
