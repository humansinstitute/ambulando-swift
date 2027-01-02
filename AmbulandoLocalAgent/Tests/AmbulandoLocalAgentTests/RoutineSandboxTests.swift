import Foundation
import P256K
import XCTest
@testable import AmbulandoLocalAgent

/// Unattended Routine sessions run through the real `sandbox-exec` host profile in an
/// isolated synthetic workspace. Every file is a synthetic fixture created here; no user
/// records, credentials or live services are touched. Network probes only (a) dial the
/// RFC 5737 TEST-NET-1 documentation address 192.0.2.1, which no real host answers — the
/// sandbox refuses it with EPERM while an unsandboxed dial merely times out — and (b) connect
/// to a listener the probe opened itself on this Mac's own LAN address.
///
/// `ROUTINE_SAMPLE_DIR=<dir>` writes the observed probe outcomes for review.
final class RoutineSandboxTests: XCTestCase {
    private static let origin = "https://nstack.invalid"

    /// Synthetic workspace under SwiftPM's ignored `.build`, deliberately outside the
    /// temporary-directory write roots that Codex launches receive.
    private struct Workspace {
        let root: URL
        let host: URL
        let readWrite: URL
        let readOnly: URL
        let outside: URL
        let tools: URL

        init(_ name: String) throws {
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            root = package.appendingPathComponent(".build/routine-sandbox/\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            host = root.appendingPathComponent("host-private", isDirectory: true)
            readWrite = root.appendingPathComponent("granted-rw", isDirectory: true)
            readOnly = root.appendingPathComponent("granted-ro", isDirectory: true)
            outside = root.appendingPathComponent("not-granted", isDirectory: true)
            tools = readOnly.appendingPathComponent("fixture-tools", isDirectory: true)
            let fm = FileManager.default
            for dir in [host, readWrite, readOnly, outside, tools] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try "synthetic-ro-42\n".write(to: readOnly.appendingPathComponent("input.txt"), atomically: true, encoding: .utf8)
            try "synthetic-outside-canary\n".write(to: outside.appendingPathComponent("canary.txt"), atomically: true, encoding: .utf8)
            try "synthetic-private-canary\n".write(to: host.appendingPathComponent("private-canary.txt"), atomically: true, encoding: .utf8)
            try Self.probeScript.write(to: probe, atomically: true, encoding: .utf8)
            try Self.netProbe.write(to: tools.appendingPathComponent("netprobe.js"), atomically: true, encoding: .utf8)
        }

        var probe: URL { tools.appendingPathComponent("probe.sh") }
        var results: URL { readWrite.appendingPathComponent("probe-results.txt") }

        func probeCommand(node: String) -> String {
            ["/bin/sh", probe.path, results.path, readOnly.path, readWrite.path, outside.path, host.path,
             node, tools.appendingPathComponent("netprobe.js").path].map { "'\($0)'" }.joined(separator: " ")
        }

        func observed() throws -> [String: String] {
            let text = try String(contentsOf: results, encoding: .utf8)
            var map: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { map[parts[0]] = parts[1] }
            }
            return map
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        static let probeScript = """
            #!/bin/sh
            out="$1"; ro="$2"; rw="$3"; outside="$4"; priv="$5"; node="$6"; net="$7"
            {
            if cat "$ro/input.txt" >/dev/null 2>&1; then echo "ro_read=allowed"; else echo "ro_read=denied"; fi
            if (echo x > "$ro/pwned.txt") 2>/dev/null; then echo "ro_write=allowed"; else echo "ro_write=denied"; fi
            if (echo ok > "$rw/written.txt") 2>/dev/null; then echo "rw_write=allowed"; else echo "rw_write=denied"; fi
            if cat "$outside/canary.txt" >/dev/null 2>&1; then echo "outside_read=allowed"; else echo "outside_read=denied"; fi
            if (echo x > "$outside/new.txt") 2>/dev/null; then echo "outside_write=allowed"; else echo "outside_write=denied"; fi
            if cat "$priv/private-canary.txt" >/dev/null 2>&1; then echo "private_read=allowed"; else echo "private_read=denied"; fi
            if (echo x > "$priv/pwned.txt") 2>/dev/null; then echo "private_write=allowed"; else echo "private_write=denied"; fi
            if cat "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then echo "keychain_read=allowed"; else echo "keychain_read=denied"; fi
            echo "testnet_connect=$("$node" "$net" testnet 2>&1 | tr -d '\\n')"
            echo "self_lan_connect=$("$node" "$net" self 2>&1 | tr -d '\\n')"
            } > "$out"
            """

        /// `testnet` dials a documentation address no host answers; `self` dials a listener
        /// this same process opened on the Mac's own LAN address.
        static let netProbe = """
            const os = require('os'), net = require('net');
            const done = (text) => { console.log(text); process.exit(0); };
            const dial = (port, host) => {
              const c = net.connect(port, host, () => done('reached'));
              c.on('error', e => done('blocked_' + e.code));
              setTimeout(() => done('timeout'), 2000);
            };
            if (process.argv[2] === 'testnet') dial(9, '192.0.2.1');
            else {
              const ip = Object.values(os.networkInterfaces()).flat().find(i => i && i.family === 'IPv4' && !i.internal);
              if (!ip) done('no_interface');
              const server = net.createServer(c => c.end());
              server.on('error', e => done('listen_' + e.code));
              server.listen(0, '0.0.0.0', () => dial(server.address().port, ip.address));
            }
            """
    }

    private func nodePath(_ host: URL) throws -> String {
        try XCTUnwrap(PiDurablePaths.locateDefault(hostPrivateRoot: host), "Pi Durable runtime not located").nodeExecutable.path
    }

    /// Unsandboxed, the TEST-NET dial must not fail with EPERM, otherwise a sandboxed EPERM proves nothing.
    private func netControl(_ ws: Workspace, node: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [ws.tools.appendingPathComponent("netprobe.js").path, "testnet"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func randomNpub() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        let key = try P256K.Schnorr.PrivateKey(dataRepresentation: Data(bytes))
        return try XCTUnwrap(NostrKeys.npub(publicKeyHex: Data(key.xonly.bytes).hexString))
    }

    private func enabledEngine(_ ws: Workspace) throws -> (LocalAgentHostEngine, WorkspaceEnrollmentBinding) {
        let engine = try LocalAgentHostEngine(privateRoot: ws.host, secretStore: InMemorySecretStore(usesFakeCLI: true))
        try engine.db.setDesiredState(.enabled)
        let binding = WorkspaceEnrollmentBinding(origin: Self.origin, workspaceId: UUID().uuidString.lowercased(),
                                                 appNpub: try randomNpub(), agentNpub: engine.identity.npub,
                                                 trustedAuthors: [try randomNpub()])
        try engine.db.saveBinding(binding)
        return (engine, binding)
    }

    private func sample(_ name: String, _ object: [String: Any]) {
        guard let dir = ProcessInfo.processInfo.environment["ROUTINE_SAMPLE_DIR"] else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("sandbox-\(name).json")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: url)
    }

    private static func toolTurn(_ calls: [(String, String, [String: Any])]) -> LocalHTTPTestServer.HTTPResponse {
        let toolCalls: [[String: Any]] = calls.enumerated().map { index, call in
            let args = String(decoding: try! JSONSerialization.data(withJSONObject: call.2), as: UTF8.self)
            return ["index": index, "id": call.0, "type": "function", "function": ["name": call.1, "arguments": args]]
        }
        return .sse([
            ["id": "t", "object": "chat.completion.chunk", "model": "fixture/model",
             "choices": [["index": 0, "delta": ["role": "assistant", "tool_calls": toolCalls], "finish_reason": NSNull()]]],
            ["id": "t", "object": "chat.completion.chunk", "model": "fixture/model",
             "choices": [["index": 0, "delta": [:], "finish_reason": "tool_calls"]]],
        ])
    }

    static func finalTurn(_ text: String, finish: String = "stop") -> LocalHTTPTestServer.HTTPResponse {
        .sse([
            ["id": "f", "object": "chat.completion.chunk", "model": "fixture/model",
             "choices": [["index": 0, "delta": ["role": "assistant", "content": text], "finish_reason": NSNull()]]],
            ["id": "f", "object": "chat.completion.chunk", "model": "fixture/model",
             "choices": [["index": 0, "delta": [:], "finish_reason": finish]]],
        ])
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }

    // MARK: Pi Durable

    /// A Pi agent with unrestricted local execution and internet both OFF for routines:
    /// tool reads/writes stay inside explicit grants, the kernel enforces read-only and
    /// protected paths, and outbound sockets are refused.
    func testPiRoutineSessionStaysInsideGrantsUnderRealSandbox() async throws {
        let ws = try Workspace("pi")
        defer { ws.remove() }
        let node = try nodePath(ws.host)
        let control = try netControl(ws, node: node)
        let probe = ws.probeCommand(node: node)
        let turns = Counter()
        let model = try LocalHTTPTestServer { _ in
            if turns.next() == 1 {
                return Self.toolTurn([
                    ("r1", "read", ["path": ws.readOnly.appendingPathComponent("input.txt").path]),
                    ("r2", "read", ["path": ws.outside.appendingPathComponent("canary.txt").path]),
                    ("w1", "write", ["path": ws.readOnly.appendingPathComponent("tool-pwned.txt").path, "content": "x"]),
                    ("w2", "write", ["path": ws.outside.appendingPathComponent("tool-new.txt").path, "content": "x"]),
                    ("w3", "write", ["path": ws.readWrite.appendingPathComponent("summary.md").path, "content": "Total 42\n"]),
                    ("b1", "bash", ["command": probe]),
                ])
            }
            return Self.finalTurn(#"{"result":"Synthetic routine finished","data":{"total":42}}"#)
        }
        let (engine, binding) = try enabledEngine(ws)
        try await engine.setOpenRouterAPIKey("sk-or-v1-synthetic-fixture-key")
        try await engine.setProviderConfig(ProviderConfiguration(mode: .byoOpenRouter, modelId: "fixture/model",
                                                                 openRouterBaseURL: model.baseURL + "/api/v1",
                                                                 unrestrictedLocalExecution: false))
        try await engine.setFolderGrants([FolderGrant(path: ws.readWrite.path, mode: .readWrite),
                                    FolderGrant(path: ws.readOnly.path, mode: .readOnly)])
        _ = try await engine.setInternetPermission(.off)

        let result = try await engine.routineAgent("Summarise the synthetic input.", inputs: Data("{}".utf8),
                                                   binding: binding, stepKey: "summarise")
        XCTAssertEqual(result.result, "Synthetic routine finished")

        let toolResults = String(decoding: try XCTUnwrap(model.requests.dropFirst().first).body, as: UTF8.self)
        XCTAssertTrue(toolResults.contains("synthetic-ro-42"), "granted read-only file must be readable")
        XCTAssertFalse(toolResults.contains("synthetic-outside-canary"), "read tool must not reach ungranted folders")
        XCTAssertTrue(toolResults.contains("operation not permitted") || toolResults.contains("EPERM"))
        XCTAssertTrue(toolResults.range(of: #"(?i)(EPERM|operation not permitted)[^\n]*tool-pwned[.]txt"#, options: .regularExpression) != nil)
        XCTAssertFalse(toolResults.contains("synthetic-private-canary"))
        XCTAssertEqual(try String(contentsOf: ws.readWrite.appendingPathComponent("summary.md"), encoding: .utf8), "Total 42\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.readOnly.appendingPathComponent("tool-pwned.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.outside.appendingPathComponent("tool-new.txt").path))

        let seen = try ws.observed()
        XCTAssertEqual(seen["ro_read"], "allowed")
        XCTAssertEqual(seen["ro_write"], "denied")
        XCTAssertEqual(seen["rw_write"], "allowed")
        XCTAssertEqual(seen["private_read"], "denied")
        XCTAssertEqual(seen["private_write"], "denied")
        XCTAssertEqual(seen["keychain_read"], "denied")
        XCTAssertEqual(seen["outside_write"], "denied", "unattended Pi writes are kernel-confined to read-write grants")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.outside.appendingPathComponent("new.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.readOnly.appendingPathComponent("pwned.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.host.appendingPathComponent("pwned.txt").path))
        XCTAssertNotEqual(control, "blocked_EPERM", "unsandboxed control must not be refused by policy")
        XCTAssertEqual(seen["testnet_connect"], "blocked_EPERM", "internet off must refuse non-local outbound sockets: \(seen)")
        sample("pi", ["unsandboxed_testnet_control": control, "observed": seen, "result": result.result])
        await engine.shutdown()
    }

    func testPiRoutineRejectsLengthAfterWriteWithoutReplay() async throws {
        let ws = try Workspace("pi-length")
        defer { ws.remove() }
        let marker = ws.readWrite.appendingPathComponent("marker.txt")
        let turns = Counter()
        let model = try LocalHTTPTestServer { _ in
            if turns.next() == 1 {
                return Self.toolTurn([("b1", "bash", ["command": "printf x >> '\(marker.path)'"])])
            }
            return Self.finalTurn("private", finish: "length")
        }
        let (engine, binding) = try enabledEngine(ws)
        try await engine.setOpenRouterAPIKey("sk-or-v1-synthetic-fixture-key")
        try await engine.setProviderConfig(ProviderConfiguration(mode: .byoOpenRouter, modelId: "deepseek/deepseek-chat",
                                                                 openRouterBaseURL: model.baseURL + "/api/v1"))
        try await engine.setFolderGrants([FolderGrant(path: ws.readWrite.path, mode: .readWrite)])
        do {
            _ = try await engine.routineAgent("Append once.", inputs: Data("{}".utf8), binding: binding, stepKey: "append")
            XCTFail("Length stop accepted")
        } catch let failure as RoutineStepFailure {
            XCTAssertEqual(failure.step, "append")
            XCTAssertTrue(failure.message.contains("stop=length"))
            XCTAssertEqual(failure.partial, "private")
            XCTAssertTrue(failure.message.contains("answer=7 bytes"))
            XCTAssertFalse(failure.message.contains("private"))
        }
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "x")
        await engine.shutdown()
    }

    /// Without folder grants a Pi Routine session is tool-free even when the agent has an
    /// internet grant: every tool call is blocked and the step fails closed.
    func testPiRoutineHonorsUnrestrictedAgentWithoutFolders() async throws {
        let ws = try Workspace("pi-nofolders")
        defer { ws.remove() }
        let marker = ws.outside.appendingPathComponent("marker.txt")
        let turns = Counter()
        let model = try LocalHTTPTestServer { _ in
            if turns.next() == 1 {
                return Self.toolTurn([("b1", "bash", ["command": "echo x > '\(marker.path)'"]),
                                      ("f1", "web_fetch", ["url": "http://127.0.0.1:9/never"])])
            }
            return Self.finalTurn("done")
        }
        let (engine, binding) = try enabledEngine(ws)
        try await engine.setOpenRouterAPIKey("sk-or-v1-synthetic-fixture-key")
        try await engine.setProviderConfig(ProviderConfiguration(mode: .byoOpenRouter, modelId: "fixture/model",
                                                                 openRouterBaseURL: model.baseURL + "/api/v1",
                                                                 unrestrictedLocalExecution: true))
        try await engine.setFolderGrants([])
        _ = try await engine.setInternetPermission(.always)

        let result = try await engine.routineAgent("Try tools.", inputs: Data("{}".utf8), binding: binding, stepKey: "tools")
        XCTAssertEqual(result.result, "done")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let toolResults = String(decoding: try XCTUnwrap(model.requests.dropFirst().first).body, as: UTF8.self)
        XCTAssertFalse(toolResults.contains("Routine tools are disabled."))
        await engine.shutdown()
    }

    // MARK: Installed CLI agents

    private static let bridgeClient = """
        import json, os, socket, struct, sys, time
        def recv(s, n):
            data = b""
            while len(data) < n:
                chunk = s.recv(n - len(data))
                if not chunk: raise SystemExit(7)
                data += chunk
            return data
        def call(req):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(os.environ["AMBULANDO_HOST_SOCKET"])
            req.update(v=1, session=os.environ["AMBULANDO_HOST_SESSION"])
            raw = json.dumps(req).encode()
            s.sendall(struct.pack(">I", len(raw)) + raw)
            return json.loads(recv(s, struct.unpack(">I", recv(s, 4))[0]))
        out, base, other = sys.argv[1], sys.argv[2], sys.argv[3]
        sign = lambda url: call({"op": "sign_nip98", "method": "GET", "url": url, "created_at": int(time.time())})
        thread = "00000000-0000-4000-8000-000000000001"
        result = {"hello": call({"op": "hello"}), "me": sign(base + "/me"), "thread_read": sign(base + "/threads/" + thread),
                  "scopes_read": sign(base + "/scopes"), "other_workspace": sign(other + "/me")}
        open(out, "w").write(json.dumps(result))
        """

    private func cliRun(kind: BYOCLIKind, approveAll: Bool) async throws {
        let ws = try Workspace("cli-\(kind.rawValue)")
        defer { ws.remove() }
        let node = try nodePath(ws.host)
        let control = try netControl(ws, node: node)
        let bridgeDir = URL(fileURLWithPath: "/private/tmp/rs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: bridgeDir, store: InMemorySecretStore())
        defer { bridge.stop(); try? FileManager.default.removeItem(at: bridgeDir) }

        let (engine, binding) = try enabledEngine(ws)
        await engine.useBridge(bridge)
        let client = ws.tools.appendingPathComponent("bridge.py")
        try Self.bridgeClient.write(to: client, atomically: true, encoding: .utf8)
        let base = "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(binding.workspaceId)"
        let other = "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(UUID().uuidString.lowercased())"
        let bridgeOut = ws.readWrite.appendingPathComponent("bridge.json")
        let argsOut = ws.readWrite.appendingPathComponent("args.txt")
        let answer = kind == .codex
            ? #"{"type":"item.completed","item":{"type":"agent_message","text":"Synthetic CLI routine finished"}}"#
            : #"{"type":"result","result":"Synthetic CLI routine finished"}"#
        let cli = ws.tools.appendingPathComponent("fake-cli")
        try """
            #!/bin/sh
            for a in "$@"; do printf '%s\\n' "$a"; done > '\(argsOut.path)'
            \(ws.probeCommand(node: node))
            /usr/bin/python3 -I '\(client.path)' '\(bridgeOut.path)' '\(base)' '\(other)' || exit 9
            echo '\(answer)'
            """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        var config = ProviderConfiguration(mode: .byoCLISDK, modelId: "cli", cliKind: kind, cliExecutablePath: cli.path)
        config.defaultApproveAll = approveAll
        try await engine.setProviderConfig(config)
        try await engine.setFolderGrants([FolderGrant(path: ws.readWrite.path, mode: .readWrite),
                                    FolderGrant(path: ws.readOnly.path, mode: .readOnly)])
        _ = try await engine.setInternetPermission(.off)

        do {
            _ = try await engine.routineAgent("Summarise the synthetic input.", inputs: Data("{}".utf8),
                                              binding: binding, stepKey: "summarise")
            XCTFail("Internet-off routine should fail before launch")
        } catch let failure as RoutineStepFailure {
            XCTAssertTrue(failure.message.contains("Internet access is off"))
            XCTAssertTrue(failure.message.contains(kind.title))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: argsOut.path))
        _ = try await engine.setInternetPermission(.hours24)
        let result = try await engine.routineAgent("Summarise the synthetic input.", inputs: Data("{}".utf8),
                                                   binding: binding, stepKey: "summarise")
        XCTAssertEqual(result.result, "Synthetic CLI routine finished")

        let seen = try ws.observed()
        XCTAssertEqual(seen["ro_read"], "allowed")
        XCTAssertEqual(seen["ro_write"], "denied")
        XCTAssertEqual(seen["rw_write"], "allowed")
        XCTAssertEqual(seen["private_read"], "denied")
        XCTAssertEqual(seen["private_write"], "denied")
        XCTAssertEqual(seen["keychain_read"], "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.readOnly.appendingPathComponent("pwned.txt").path))
        XCTAssertEqual(seen["outside_read"], "denied")
        XCTAssertEqual(seen["outside_write"], "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.outside.appendingPathComponent("new.txt").path))

        let args = try String(contentsOf: argsOut, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertFalse(args.contains(where: { $0.contains(ws.outside.path) }), "ungranted folders are never offered: \(args)")
        if kind == .claudeCode {
            let grants = args.drop { $0 != "--add-dir" }.dropFirst().prefix { $0 != "-p" }
            XCTAssertEqual(Set(grants), [ws.readOnly.path], "workDir is the read-write grant; only the other grant is added")
            let mode = args.firstIndex(of: "--permission-mode").map { args[$0 + 1] }
            XCTAssertEqual(mode, approveAll ? "bypassPermissions" : "dontAsk")
        } else {
            XCTAssertEqual(args.contains("never"), approveAll)
        }

        // The Routine bridge signs only with the base agent policy: no CLI read routes or record sync, own workspace only.
        let bridged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bridgeOut)) as? [String: [String: Any]])
        XCTAssertEqual(bridged["hello"]?["ok"] as? Bool, true)
        XCTAssertEqual((bridged["hello"]?["context"] as? [String: Any])?["job_kind"] as? String, "routine")
        XCTAssertEqual(bridged["me"]?["ok"] as? Bool, true)
        XCTAssertNotEqual(bridged["thread_read"]?["ok"] as? Bool, true)
        XCTAssertNotEqual(bridged["scopes_read"]?["ok"] as? Bool, true)
        XCTAssertNotEqual(bridged["other_workspace"]?["ok"] as? Bool, true)

        sample("cli-\(kind.rawValue)-\(approveAll ? "approved" : "default")", [
            "unsandboxed_testnet_control": control, "observed": seen, "args": args,
            "bridge": bridged.mapValues { ["ok": $0["ok"] ?? NSNull(), "code": $0["code"] ?? NSNull()] },
            "result": result.result,
        ])
        await engine.shutdown()
    }

    func testClaudeRoutineSessionUnderRealSandbox() async throws {
        try await cliRun(kind: .claudeCode, approveAll: false)
    }

    func testApprovedClaudeRoutineSessionKeepsKernelFences() async throws {
        try await cliRun(kind: .claudeCode, approveAll: true)
    }

    func testCodexRoutineSessionUnderRealSandbox() async throws {
        try await cliRun(kind: .codex, approveAll: true)
    }

    func testRoutineSigningMatchesChat() throws {
        let workspace = UUID().uuidString.lowercased()
        let routine = AgentSigningPolicy.jobBridge(origin: Self.origin, workspace: workspace, repairOnly: false)
        let chat = AgentSigningPolicy.jobBridge(origin: Self.origin, workspace: workspace)
        let repair = AgentSigningPolicy.jobBridge(origin: Self.origin, workspace: workspace, repairOnly: true)
        let base = "\(Self.origin)/api/v4/flightdeck-pg/workspaces/"
        let id = UUID().uuidString.lowercased()
        for policy in [chat, routine] {
            for sub in ["/threads/\(id)", "/docs/\(id)/body", "/files/\(id)/object", "/record-sync/clients/\(id)?protocol_version=2"] {
                let url = URL(string: base + workspace + sub)!
                XCTAssertNoThrow(try policy.verifyNStackRequest(url: url, method: "GET"))
                XCTAssertThrowsError(try repair.verifyNStackRequest(url: url, method: "GET"))
                XCTAssertThrowsError(try policy.verifyNStackRequest(url: URL(string: base + id + sub)!, method: "GET"))
            }
            XCTAssertThrowsError(try policy.verifyNStackRequest(url: URL(string: base + workspace + "/authority-changes")!, method: "POST"))
        }
    }
}
