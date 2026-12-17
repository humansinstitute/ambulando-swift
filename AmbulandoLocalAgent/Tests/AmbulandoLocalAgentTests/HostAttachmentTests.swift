import Darwin
import Foundation
import Testing
import Synchronization
@testable import AmbulandoLocalAgent

extension HostLaunchBridgeTests {
    @Test func storageRequiresFreshBoundAttachment() throws {
        let fixture = try Fixture()
        let message = UUID().uuidString.lowercased()
        let object = UUID().uuidString.lowercased()
        let source = "/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/messages/\(message)"
        let content = "/api/v4/storage/\(object)/content"
        let mode = fixture.dir.appendingPathComponent("mode")
        func setMode(_ value: String) throws {
            try Data(value.utf8).write(to: mode, options: .atomic)
        }
        try setMode("ok")
        let server = Process()
        let pipe = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.standardOutput = pipe
        server.arguments = ["-I", "-u", "-c", #"""
        from http.server import HTTPServer, BaseHTTPRequestHandler
        import json, base64, sys
        workspace, message, obj, source, content, app, key, mode = sys.argv[1:]
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                state = open(mode).read()
                event = json.loads(base64.b64decode(self.headers["Authorization"].split()[1]))
                tags = dict(event["tags"])
                assert event["pubkey"] == key and tags["method"] == "GET"
                assert tags["u"] == origin + self.path and self.headers["x-flightdeck-pg-app-npub"] == app
                if self.path == content:
                    assert self.headers["x-flightdeck-pg-workspace-id"] == workspace
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"fixture")
                    return
                assert self.path == source
                row = dict(id=obj if state=="message" else message,
                           workspace_id=obj if state=="workspace" else workspace,
                           attachments=[] if state=="removed" else [dict(storage_object_id=obj,size_bytes=7)])
                self.send_response({"deny":403,"redirect":302}.get(state,200))
                self.send_header("Content-Type","application/json")
                self.send_header("Location",origin+source)
                self.end_headers()
                self.wfile.write(json.dumps(dict(message=row)).encode())
        server = HTTPServer(("127.0.0.1",0),Handler)
        origin = "http://127.0.0.1:%s" % server.server_port
        print(origin)
        server.serve_forever()
        """#, Self.workspace, message, object, source, content, Self.app, fixture.identity.publicKeyHex, mode.path]
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let origin = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(origin.hasPrefix("http://127.0.0.1:"))
        let lease = try fixture.lease(origin: origin)
        lease.attach(pid: getpid())
        let socket = try #require(lease.environment["AMBULANDO_HOST_SOCKET"])
        let url = origin + content
        let fields = ["url": url, "method": "GET", "source_message_id": message]
        func sign(_ changes: [String: String] = [:]) throws -> [String: Any] {
            try Self.call(socket, Self.request(lease, "sign_nip98", fields.merging(changes) { _, new in new }))
        }
        let header = try #require(try sign()["authorization"] as? String)
        let event = try JSONDecoder().decode(NostrEvent.self, from: #require(Data(base64Encoded: String(header.dropFirst(6)))))
        #expect(NostrSerialization.verify(event))
        #expect(event.pubkey == fixture.identity.publicKeyHex && event.kind == 27235)
        #expect(event.tags == [["u", url], ["method", "GET"]])
        for change in [["url": url + "?x"], ["url": url + "/"], ["url": url + "#fragment"],
                       ["url": Self.origin + content], ["url": url.replacingOccurrences(of: object, with: message)],
                       ["method": "DELETE"], ["method": "PUT", "body_sha256": SHA256Hex.of(Data())],
                       ["body_sha256": SHA256Hex.of(Data())], ["source_message_id": "../messages/\(message)"]] {
            #expect(try sign(change)["ok"] as? Bool == false)
        }
        let bare = Self.request(lease, "sign_nip98", ["url": url, "method": "GET"])
        #expect(try Self.call(socket, bare)["ok"] as? Bool == false)
        let unbound = try fixture.lease(bound: false)
        unbound.attach(pid: getpid())
        #expect(try Self.call(socket, Self.request(unbound, "sign_nip98", fields))["code"] as? String == "no_workspace_binding")
        for state in ["removed", "workspace", "message", "deny", "redirect"] {
            try setMode(state)
            #expect(try sign()["ok"] as? Bool == false)
        }
        try setMode("ok")
        #expect(try sign()["ok"] as? Bool == true)

        let active = Mutex(true)
        let expiring = try fixture.lease(origin: origin) {
            active.withLock { allowed in
                defer { allowed = false }
                return allowed
            }
        }
        expiring.attach(pid: getpid())
        let expired = try Self.call(socket, Self.request(expiring, "sign_nip98", fields))
        #expect(expired["code"] as? String == "session_expired")
        #expect(expired["authorization"] == nil)

        // Optional real CLI against the same socket and synthetic NStack.
        let env = ProcessInfo.processInfo.environment
        if let root = env["AMBULANDO_TEST_CLI_ROOT"], let node = env["AMBULANDO_TEST_NODE"] {
            let cli = Process()
            let out = fixture.dir.appendingPathComponent("attachment")
            cli.executableURL = URL(fileURLWithPath: node)
            cli.environment = lease.environment.merging(["HOME": fixture.dir.path, "PATH": "/usr/bin:/bin"]) { old, _ in old }
            cli.arguments = [root + "/bin/ambulando.mjs", "flightdeck", "attachment", "download", object,
                             "--message", message, "--workspace", Self.workspace, "--out", out.path, "--json"]
            try cli.run()
            cli.waitUntilExit()
            #expect(cli.terminationStatus == 0)
            #expect(try Data(contentsOf: out) == Data("fixture".utf8))
        }
    }
}
