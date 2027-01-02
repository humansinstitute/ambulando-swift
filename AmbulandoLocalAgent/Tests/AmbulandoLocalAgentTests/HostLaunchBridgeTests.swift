import Darwin
import Synchronization
import Foundation
import Testing
@testable import AmbulandoLocalAgent

/// `ambulando.host-bridge.v1` over a real unix socket: peer checks, session scoping,
/// operation validation and device-key reuse. Synthetic keys only.
@Suite(.serialized)
struct HostLaunchBridgeTests {
    static let origin = "https://nstack.example.test"
    static let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    static let channel = "0617d526-88dc-4dc2-9876-08349ab60eca"
    static let thread = "76a96978-0c52-496c-b962-5e2b0cccf02c"
    static let app = NostrKeys.npub(publicKeyHex: String(repeating: "ab", count: 32))!

    final class Fixture {
        let dir: URL
        let bridge: HostLaunchBridge
        let store = InMemorySecretStore()
        let identity: LocalAgentIdentity
        init(bridge: HostLaunchBridge = HostLaunchBridge()) throws {
            self.bridge = bridge
            // Short path: sun_path is limited to 104 bytes.
            dir = URL(fileURLWithPath: "/private/tmp/hb-\(UUID().uuidString.prefix(8))", isDirectory: true)
            identity = try LocalAgentIdentity.loadOrCreate(secretStore: store, account: "agent-test")
            try bridge.listen(directory: dir, store: store)
        }
        deinit {
            bridge.stop()
            try? FileManager.default.removeItem(at: dir)
        }

        func lease(bound: Bool = true, origin: String = HostLaunchBridgeTests.origin,
                   authorized: @escaping @Sendable () -> Bool = { true }) throws -> HostLaunchBridge.Lease {
            let context = HostBridgeContext(origin: bound ? origin : nil, workspace_id: bound ? workspace : nil,
                                            app_npub: bound ? app : nil, channel_id: channel, thread_id: thread,
                                            job_id: UUID().uuidString.lowercased(), job_kind: bound ? "chat" : "local")
            let normalized = try AgentSigningPolicy.normalizedOrigin(URL(string: origin)!)
            var policy = AgentSigningPolicy(allowedNStackOrigins: [normalized], allowedWorkspaces: [workspace])
            policy.allowsCLIReadRoutes = true
            policy.allowsCLIRecordSync = true
            let sign = bound ? HostLaunchBridge.Signer(identity: identity, policy: policy) : nil
            return try #require(bridge.open(context: context, agentId: "primary", agentNpub: identity.npub,
                                            sign: sign, authorized: authorized))
        }
    }

    static func call(_ socket: String, _ request: [String: Any]) throws -> [String: Any] {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let name = Array(socket.utf8) + [0]
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: name) }
        addr.sun_len = UInt8(MemoryLayout.size(ofValue: addr))
        let size = socklen_t(addr.sun_len)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        try #require(rc == 0)
        try HostLaunchBridge.writeFrame(fd, JSONSerialization.data(withJSONObject: request))
        return try HostLaunchBridge.readFrame(fd)
    }

    static func request(_ lease: HostLaunchBridge.Lease, _ op: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        var body: [String: Any] = ["v": 1, "session": lease.environment["AMBULANDO_HOST_SESSION"]!, "op": op]
        if op.hasPrefix("sign_") { body["created_at"] = Int64(Date().timeIntervalSince1970) }
        body.merge(extra) { _, new in new }
        return body
    }

    static func messagesURL(workspace: String = workspace, origin: String = origin) -> String {
        "\(origin)/api/v4/flightdeck-pg/workspaces/\(workspace)/channels/\(channel)/messages"
    }

    @Test func closingSocketDuringApprovalCancelsSigningWithLivePID() throws {
        var pair = [Int32](repeating: -1, count: 2)
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let client = pair[0], server = pair[1]
        defer { close(server) }
        let closed = Mutex(false)
        defer { if !closed.withLock({ $0 }) { close(client) } }
        let bridge = HostLaunchBridge(approve: { _, _ in
            closed.withLock { $0 = close(client) == 0 }
            return true
        }, deliver: { _, _, _ in
            Issue.record("Disconnected request reached relay delivery")
            return false
        }, signNote: { identity, content in
            Issue.record("Disconnected request reached signing")
            return try identity.signPublicNote(content: content)
        })
        let fixture = try Fixture(bridge: bridge)
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let request = Self.request(lease, "nostr_publish", ["content": "cancel"])
        let reply = bridge.respond(to: request, peerUID: geteuid(), peerPID: getpid(), socket: server)
        #expect(closed.withLock { $0 })
        #expect(reply["code"] as? String == "operation_denied")
    }

    @Test func publicNoteConsentAndAcknowledgements() throws {
        let active = Mutex(true)
        let note = "  exact\n🛠  "
        let bridge = HostLaunchBridge(approve: { _, content in
            if content == "revoked" { active.withLock { $0 = false } }
            return content != "denied"
        }, deliver: { event, url, valid in
            #expect(valid())
            #expect(event.kind == 1 && event.tags.isEmpty)
            #expect(event.content == note || event.content == "unconfirmed")
            #expect(NostrSerialization.verify(event))
            let accepted = event.content == note && url == LocalAgentProfileRelays.urls.first
            return LocalAgentProfileRelays.accepted(["OK", event.id, accepted, ""], id: event.id)
        })
        let fixture = try Fixture(bridge: bridge)
        let lease = try fixture.lease(authorized: { active.withLock { $0 } })
        lease.attach(pid: getpid())
        let socket = try #require(bridge.socketPath)
        func publish(_ input: [String: Any]) throws -> [String: Any] {
            try Self.call(socket, Self.request(lease, "nostr_publish", input))
        }
        for field in ["kind", "relays", "npub", "tags", "event"] {
            #expect(try publish(["content": note, field: "x"])["ok"] as? Bool == false)
        }
        for text in ["", "denied", "unconfirmed"] {
            #expect(try publish(["content": text])["ok"] as? Bool == false)
        }
        let response = try publish(["content": note])
        let result = try #require(response["result"] as? [String: Any])
        #expect(Set(result.keys) == ["event_id", "relays"])
        #expect((result["event_id"] as? String)?.count == 64)
        #expect(result["relays"] as? [String] == [LocalAgentProfileRelays.urls[0].absoluteString])
        #expect(try publish(["content": "revoked"])["ok"] as? Bool == false)
        #expect(!LocalAgentProfileRelays.accepted(["OK", "other", true, ""], id: "id"))
        #expect(!LocalAgentProfileRelays.accepted(["OK", "id", 1, ""], id: "id"))
    }

    @Test func launchEnvironmentAndHelloCarryOnlyPublicSessionData() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let env = lease.environment
        #expect(env["AMBULANDO_HOST_BRIDGE"] == "v1")
        #expect(env["AMBULANDO_HOST_SOCKET"] == fixture.dir.appendingPathComponent("bridge.sock").path)
        #expect(env["AMBULANDO_HOST_SESSION"]?.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil)
        #expect(env["AMBULANDO_AGENT_NPUB"] == fixture.identity.npub)

        let socket = try #require(env["AMBULANDO_HOST_SOCKET"])
        var info = stat()
        #expect(lstat(fixture.dir.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(lstat(socket, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let hello = try Self.call(socket, Self.request(lease, "hello"))
        #expect(hello["ok"] as? Bool == true)
        #expect((hello["agent"] as? [String: String])?["npub"] == fixture.identity.npub)
        let context = try #require(hello["context"] as? [String: String])
        #expect(context["origin"] == Self.origin && context["workspace_id"] == Self.workspace)
        #expect(context["channel_id"] == Self.channel && context["thread_id"] == Self.thread)
        #expect(hello["operations"] as? [String] == ["hello", "sign_nip98", "sign_message", "nostr_publish", "doc_update", "content_create", "quick_data"])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: hello), as: UTF8.self)
        #expect(!text.contains("nsec") && !text.contains(env["AMBULANDO_HOST_SESSION"]!))
    }

    @Test func quickDataRejectsChannelAndScopeInjection() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = try #require(lease.environment["AMBULANDO_HOST_SOCKET"])
        let body = Data(#"{"seq":1,"op":"get","key":"title","actor":"other"}"#.utf8)
        var input = ["artefact_id":UUID().uuidString.lowercased(),"body_base64":body.base64EncodedString()]
        let response = try Self.call(socket, Self.request(lease, "quick_data", input))
        let result = try #require(response["result"] as? [String:Any])
        #expect(result["error"] as? String == "Quick Data unavailable")
        input["channel_id"] = UUID().uuidString.lowercased()
        let denied = try Self.call(socket, Self.request(lease, "quick_data", input))
        #expect(denied["ok"] as? Bool == false)
    }

    @Test func deviceIsTheExistingRoutineKeyCreatedOnceAndNeverRegenerated() throws {
        let fixture = try Fixture()
        // A routine installation key that already exists must be reused unchanged.
        let existing = try RoutineMachine(store: fixture.store)
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let first = try #require(try Self.call(socket, Self.request(lease, "hello"))["device"] as? [String: String])
        let second = try #require(try Self.call(socket, Self.request(lease, "hello"))["device"] as? [String: String])
        #expect(first["npub"] == NostrKeys.npub(publicKeyHex: existing.publicKey))
        #expect(first["fingerprint"] == existing.fingerprint && first == second)
        #expect(first["npub"] != fixture.identity.npub)

        // First use on a fresh store creates and pins one key.
        let fresh = try Fixture()
        let other = try fresh.lease()
        other.attach(pid: getpid())
        let otherSocket = other.environment["AMBULANDO_HOST_SOCKET"]!
        let created = try #require(try Self.call(otherSocket, Self.request(other, "hello"))["device"] as? [String: String])
        let again = try #require(try Self.call(otherSocket, Self.request(other, "hello"))["device"] as? [String: String])
        #expect(created == again)
        #expect(try fresh.store.read(service: KeychainLocalAgentSecretStore.identityService,
                                     account: "routine-installation-npub-v1") == Data(created["npub"]!.utf8))

        // A pinned key whose scalar went missing fails closed instead of silently regenerating.
        try fresh.store.delete(service: KeychainLocalAgentSecretStore.identityService, account: "routine-installation-v1")
        let missing = try Self.call(otherSocket, Self.request(other, "hello"))
        #expect(missing["ok"] as? Bool == true && missing["device"] == nil)
        #expect(missing["device_error"] as? String == "device_unavailable")
        #expect(try fresh.store.read(service: KeychainLocalAgentSecretStore.identityService,
                                     account: "routine-installation-v1") == nil)
    }

    @Test func signsPolicyCheckedNIP98ForTheBoundWorkspace() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let body = Data(#"{"body":"hello"}"#.utf8)
        let hash = SHA256Hex.of(body)
        let created = Int64(Date().timeIntervalSince1970) - 30
        let response = try Self.call(socket, Self.request(lease, "sign_nip98",
            ["method": "POST", "url": Self.messagesURL(), "body_sha256": hash, "created_at": created]))
        #expect(response["ok"] as? Bool == true)
        #expect(response["app_npub"] as? String == Self.app)
        let header = try #require(response["authorization"] as? String)
        #expect(header.hasPrefix("Nostr "))
        let event = try JSONDecoder().decode(NostrEvent.self, from: try #require(Data(base64Encoded: String(header.dropFirst(6)))))
        #expect(NostrSerialization.verify(event))
        #expect(event.kind == 27235 && event.pubkey == fixture.identity.publicKeyHex)
        // Exactly the requested event so the CLI can compare it field by field.
        #expect(event.tags == [["u", Self.messagesURL()], ["method", "POST"], ["payload", hash]])
        #expect(event.created_at == created && event.content.isEmpty)

        let get = try Self.call(socket, Self.request(lease, "sign_nip98",
            ["method": "GET", "url": "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/me"]))
        #expect(get["ok"] as? Bool == true)
        let getEvent = try JSONDecoder().decode(NostrEvent.self,
            from: Data(base64Encoded: String((get["authorization"] as! String).dropFirst(6)))!)
        #expect(getEvent.tags == [["u", "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/me"], ["method", "GET"]])
    }

    /// The exact read URLs `ambulando-cli` builds for navigation and reading (core/remote.mjs).
    @Test func cliReadRoutesAreGetOnlyAndBridgeScoped() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let base = "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)"
        func code(_ method: String, _ path: String) throws -> String {
            var extra: [String: Any] = ["method": method, "url": base + path]
            if method != "GET" { extra["body_sha256"] = SHA256Hex.of(Data()) }
            let reply = try Self.call(socket, Self.request(lease, "sign_nip98", extra))
            return reply["ok"] as? Bool == true ? "ok" : (reply["code"] as? String ?? "?")
        }
        let reads = [
            "/me", "/members?limit=200", "/scopes?limit=200", "/scopes/\(id)/channels?limit=200",
            "/scopes/\(id)/tasks?state=review&limit=200", "/channels/\(Self.channel)",
            "/channels/\(Self.channel)/threads?limit=200", "/threads/\(Self.thread)",
            "/channels/\(Self.channel)/messages?thread_id=\(Self.thread)&effective_transcript=true&limit=200",
            "/messages/\(id)", "/channels/\(Self.channel)/tasks?limit=200", "/tasks/\(id)", "/tasks/\(id)/comments?limit=200",
            "/channels/\(Self.channel)/docs?limit=200", "/docs/\(id)", "/docs/\(id)/body", "/docs/\(id)/comments?limit=200",
            "/channels/\(Self.channel)/files?limit=200", "/files/\(id)", "/files/\(id)/object",
        ]
        for path in reads { #expect(try code("GET", path) == "ok", "\(path)") }
        let denied = [
            ("POST", "/scopes"), ("PATCH", "/docs/\(id)"), ("DELETE", "/files/\(id)"), ("POST", "/threads/\(id)"),
            ("GET", "/scopes/not-a-uuid/channels"), ("GET", "/docs/\(id.uppercased())"), ("GET", "/docs/\(id)/body/extra"),
            ("GET", "/scopes/\(id)/members"), ("GET", "/approvals"), ("GET", "/search?q=x"), ("GET", "/record-sync?protocol_version=1"),
            ("GET", "/storage/prepare"), ("GET", "/threads"),
        ]
        for (method, path) in denied { #expect(try code(method, path) == "operation_denied", "\(method) \(path)") }

        // The helper's own requests keep the original allowlist.
        let helper = AgentSigningPolicy(allowedNStackOrigins: [Self.origin], allowedWorkspaces: [Self.workspace])
        #expect(throws: (any Error).self) { try helper.verifyNStackRequest(url: URL(string: base + "/scopes")!, method: "GET") }
        #expect(throws: (any Error).self) { try helper.verifyNStackRequest(url: URL(string: base + "/docs/\(id)")!, method: "GET") }
    }

    /// Exactly the CLI's `core/remote-sync.mjs` record-sync v2 calls, as `buildUrl` spells them.
    @Test func cliRecordSyncIsExactlyTheCLIsOwnV2CacheClient() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let client = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let cursor = "12345678-9abc-4def-8123-456789abcdef"
        let sync = "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/record-sync"
        let empty = SHA256Hex.of(Data())
        let ackBody = SHA256Hex.of(Data(#"{"cursor":"\#(cursor)","expected_revision":"3"}"#.utf8))
        func code(_ method: String, _ url: String, _ hash: String? = nil) throws -> String {
            var extra: [String: Any] = ["method": method, "url": url]
            if let hash { extra["body_sha256"] = hash }
            let reply = try Self.call(socket, Self.request(lease, "sign_nip98", extra))
            return reply["ok"] as? Bool == true ? "ok" : (reply["code"] as? String ?? "?")
        }
        let allowed: [(String, String, String?)] = [
            ("POST", "\(sync)/clients/\(client)?protocol_version=2", empty),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&cursor=\(cursor)&limit=200", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&limit=1", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)", nil),
            ("POST", "\(sync)/clients/\(client)/ack?protocol_version=2", ackBody),
            ("GET", "\(sync)/clients/\(client)?protocol_version=2", nil),
            ("DELETE", "\(sync)/clients/\(client)?protocol_version=2", nil),
        ]
        for (method, url, hash) in allowed { #expect(try code(method, url, hash) == "ok", "\(method) \(url)") }

        let nonEmpty = SHA256Hex.of(Data("{}".utf8))
        let denied: [(String, String, String?)] = [
            // Wrong or missing protocol, client or cursor spelling.
            ("GET", "\(sync)?protocol_version=1&client_id=\(client)", nil),
            ("GET", "\(sync)?client_id=\(client)", nil),
            ("GET", "\(sync)?protocol_version=2", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client.uppercased())", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=00000000-0000-0000-0000-000000000000", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&cursor=p0", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&limit=0", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&limit=201", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&limit=050", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&large_records=manifest", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&extension=x", nil),
            ("GET", "\(sync)?protocol_version=2&protocol_version=2&client_id=\(client)", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)&cursor=%31", nil),
            ("GET", "\(sync)?protocol_version=2&client_id=\(client)", empty),
            ("POST", "\(sync)?protocol_version=2&client_id=\(client)", empty),
            // Client operations: exact methods and bodies only.
            ("POST", "\(sync)/clients/\(client)?protocol_version=2", nonEmpty),
            ("POST", "\(sync)/clients/\(client)?protocol_version=2&x=1", empty),
            ("POST", "\(sync)/clients/\(client)", empty),
            ("POST", "\(sync)/clients/not-a-uuid?protocol_version=2", empty),
            ("PUT", "\(sync)/clients/\(client)?protocol_version=2", empty),
            ("PATCH", "\(sync)/clients/\(client)?protocol_version=2", empty),
            ("GET", "\(sync)/clients/\(client)?protocol_version=2", empty),
            ("DELETE", "\(sync)/clients/\(client)?protocol_version=2", empty),
            ("GET", "\(sync)/clients/\(client)/ack?protocol_version=2", nil),
            ("DELETE", "\(sync)/clients/\(client)/ack?protocol_version=2", nil),
            ("POST", "\(sync)/clients/\(client)/ack/?protocol_version=2", ackBody),
            ("POST", "\(sync)/clients/\(client)/adoption?protocol_version=2", ackBody),
            ("GET", "\(sync)/clients/\(client)/pages/\(cursor)/large-records/\(cursor)/chunks/0?protocol_version=2", nil),
            ("GET", "\(sync)/clients?protocol_version=2", nil),
            // Other record-sync surfaces stay out of reach.
            ("GET", "\(sync)/priority?cursor=\(cursor)", nil),
            ("GET", "\(sync)/repair-manifest", nil),
            ("GET", "\(sync)/context?resource_type=channel&resource_id=\(cursor)", nil),
            ("POST", "\(sync)/repair", nonEmpty),
            ("GET", "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/sync?cursor=0", nil),
        ]
        for (method, url, hash) in denied { #expect(try code(method, url, hash) == "operation_denied", "\(method) \(url)") }
        let other = "11111111-2222-4333-8444-555555555555"
        #expect(try code("POST", "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(other)/record-sync/clients/\(client)?protocol_version=2", empty) == "workspace_denied")
        #expect(try code("POST", "https://evil.example.test/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/record-sync/clients/\(client)?protocol_version=2", empty) == "origin_denied")

        // The helper's own policy, and the read-route flag alone, keep record-sync denied.
        let register = URL(string: "\(sync)/clients/\(client)?protocol_version=2")!
        let helper = AgentSigningPolicy(allowedNStackOrigins: [Self.origin], allowedWorkspaces: [Self.workspace])
        #expect(throws: (any Error).self) { try helper.verifyNStackRequest(url: register, method: "POST", payloadHash: empty) }
        var readsOnly = helper
        readsOnly.allowsCLIReadRoutes = true
        #expect(throws: (any Error).self) { try readsOnly.verifyNStackRequest(url: register, method: "POST", payloadHash: empty) }
        var withSync = helper
        withSync.allowsCLIRecordSync = true
        try withSync.verifyNStackRequest(url: register, method: "POST", payloadHash: empty)
        #expect(throws: (any Error).self) { try withSync.verifyNStackRequest(url: register, method: "POST") }
    }

    @Test func signsExactStructuredMessageInstructions() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let otherChannel = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let message = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
        let mentions = SHA256Hex.of("[]")
        let created = Int64(Date().timeIntervalSince1970)
        let body = "  Reply with leading space\n"
        let response = try Self.call(socket, Self.request(lease, "sign_message", [
            "workspace_id": Self.workspace, "channel_id": otherChannel, "thread_id": Self.thread,
            "message_id": message, "revision": 0, "mentions_sha256": mentions, "body": body, "created_at": created,
        ]))
        #expect(response["ok"] as? Bool == true)
        let raw = try JSONSerialization.data(withJSONObject: try #require(response["event"]))
        let event = try JSONDecoder().decode(NostrEvent.self, from: raw)
        #expect(NostrSerialization.verify(event))
        #expect(event.kind == 33358 && event.pubkey == fixture.identity.publicKeyHex && event.created_at == created)
        #expect(event.content == body)
        #expect(event.tags == [["protocol", "flightdeck_pg_message_instruction"], ["body_sha256", SHA256Hex.of(body)],
                               ["workspace_id", Self.workspace], ["channel_id", otherChannel], ["thread_id", Self.thread],
                               ["message_id", message], ["revision", "0"], ["mentions_sha256", mentions]])

        let minimal = try Self.call(socket, Self.request(lease, "sign_message",
            ["workspace_id": Self.workspace, "channel_id": Self.channel, "body": "hi"]))
        let small = try JSONDecoder().decode(NostrEvent.self,
            from: JSONSerialization.data(withJSONObject: try #require(minimal["event"])))
        #expect(small.tags.map(\.[0]) == ["protocol", "body_sha256", "workspace_id", "channel_id"])

        func code(_ extra: [String: Any]) throws -> String? {
            var fields: [String: Any] = ["workspace_id": Self.workspace, "channel_id": Self.channel, "body": "hi"]
            fields.merge(extra) { _, new in new }
            return try Self.call(socket, Self.request(lease, "sign_message", fields))["code"] as? String
        }
        #expect(try code(["workspace_id": "11111111-2222-4333-8444-555555555555"]) == "workspace_denied")
        #expect(try code(["workspace_id": Self.workspace.uppercased()]) == "bad_request")
        #expect(try code(["channel_id": NSNull()]) == "bad_request")
        #expect(try code(["thread_id": "not-a-uuid"]) == "bad_request")
        #expect(try code(["revision": -1]) == "bad_request")
        #expect(try code(["revision": 1.5]) == "bad_request")
        #expect(try code(["revision": true]) == "bad_request")
        #expect(try code(["mentions_sha256": "abc"]) == "bad_request")
        #expect(try code(["body": "   "]) == "bad_request")
        #expect(try code(["created_at": Int64(Date().timeIntervalSince1970) - 120]) == "bad_request")
        #expect(try code(["created_at": "now"]) == "bad_request")
    }

    @Test func rejectsOperationsOutsideTheSessionAndPolicy() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease()
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        func code(_ extra: [String: Any], op: String = "sign_nip98") throws -> String? {
            try Self.call(socket, Self.request(lease, op, extra))["code"] as? String
        }
        let otherWorkspace = "11111111-2222-4333-8444-555555555555"
        let empty = SHA256Hex.of(Data())
        #expect(try code(["method": "POST", "url": Self.messagesURL(origin: "https://evil.example.test"), "body_sha256": empty]) == "origin_denied")
        #expect(try code(["method": "POST", "url": Self.messagesURL(origin: "http://nstack.example.test"), "body_sha256": empty]) == "origin_denied")
        #expect(try code(["method": "POST", "url": Self.messagesURL(workspace: otherWorkspace), "body_sha256": empty]) == "workspace_denied")
        #expect(try code(["method": "POST", "url": "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/authority-changes", "body_sha256": empty]) == "operation_denied")
        #expect(try code(["method": "POST", "url": Self.messagesURL()]) == "bad_request")
        #expect(try code(["method": "PATCH", "url": Self.messagesURL()]) == "bad_request")
        #expect(try code(["method": "GET", "url": Self.messagesURL(), "created_at": Int64(Date().timeIntervalSince1970) + 61]) == "bad_request")
        #expect(try code(["method": "GET", "url": Self.messagesURL(), "created_at": NSNull()]) == "bad_request")
        #expect(try code(["method": "GET", "url": "\(Self.origin)/api/v4/user/devices"]) == "operation_denied")
        #expect(try code(["method": "POST", "url": Self.messagesURL(), "body_sha256": "ABC"]) == "bad_request")
        #expect(try code(["method": "TRACE", "url": Self.messagesURL()]) == "bad_request")
        #expect(try code(["method": "POST", "url": "https://user:pw@nstack.example.test/api/v4/flightdeck-pg/workspaces"]) == "bad_request")
        #expect(try code([:], op: "sign_event") == "unsupported_op")
        #expect(try code([:], op: "nip44_encrypt") == "unsupported_op")
        #expect(try code([:], op: "export_key") == "unsupported_op")

        var forged = Self.request(lease, "hello")
        forged["session"] = String(repeating: "A", count: 43)
        #expect(try Self.call(socket, forged)["code"] as? String == "unauthenticated")
        forged["session"] = nil
        #expect(try Self.call(socket, forged)["code"] as? String == "unauthenticated")
    }

    @Test func localJobsHaveContextButNoSigner() throws {
        let fixture = try Fixture()
        let lease = try fixture.lease(bound: false)
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        let hello = try Self.call(socket, Self.request(lease, "hello"))
        #expect((hello["context"] as? [String: String])?["workspace_id"] == nil)
        let sign = try Self.call(socket, Self.request(lease, "sign_nip98", ["method": "GET", "url": Self.messagesURL()]))
        #expect(sign["code"] as? String == "no_workspace_binding")
    }

    @Test func sessionRequiresAttachedRootLiveAuthorityAndEndsOnClose() throws {
        let fixture = try Fixture()
        final class Flag: @unchecked Sendable { var on = true }
        let flag = Flag()
        let lease = try fixture.lease(authorized: { flag.on })
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        // Not attached yet: no process may use the token.
        #expect(try Self.call(socket, Self.request(lease, "hello"))["code"] as? String == "unauthenticated")

        // Attached to an unrelated process: this test process is not its descendant.
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer { other.terminate() }
        lease.attach(pid: other.processIdentifier)
        #expect(try Self.call(socket, Self.request(lease, "hello"))["code"] as? String == "unauthenticated")

        lease.attach(pid: getpid())
        #expect(try Self.call(socket, Self.request(lease, "hello"))["ok"] as? Bool == true)
        flag.on = false
        #expect(try Self.call(socket, Self.request(lease, "hello"))["code"] as? String == "session_expired")
        flag.on = true
        lease.close()
        #expect(fixture.bridge.activeSessionCount == 0)
        #expect(try Self.call(socket, Self.request(lease, "hello"))["code"] as? String == "unauthenticated")
    }

    @Test func reusedRootPidIsRejected() throws {
        let root = HostLaunchBridge.Root(pid: getpid(), start: 1)
        #expect(!HostLaunchBridge.descends(getpid(), from: root))
        let real = try #require(HostLaunchBridge.processInfo(getpid()))
        #expect(HostLaunchBridge.descends(getpid(), from: .init(pid: getpid(), start: real.start)))
    }

    @Test func refusesASharedOrForeignSocketDirectory() throws {
        let dir = URL(fileURLWithPath: "/private/tmp/hb-open-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: (any Error).self) { try HostLaunchBridge().listen(directory: dir, store: InMemorySecretStore()) }
        #expect(HostLaunchBridge().open(context: .init(job_id: "x", job_kind: "local"), agentId: "a", agentNpub: "n",
                                        sign: nil, authorized: { true }) == nil)
    }

    @Test func contextSnapshotKeepsOnlyUUIDRoutingFields() {
        let job = LocalAgentJob(id: "job-1", bindingId: "b", kind: "chat", prompt: "", status: "running", result: "",
                                transcript: "", errorCode: nil, createdAt: 0, updatedAt: 0)
        let metadata = #"{"source":{"scope_id":"76d518f7-c477-4374-bf74-5d36fda570ed","channel_id":"x"}}"#
        let binding = WorkspaceEnrollmentBinding(origin: Self.origin + "/", workspaceId: Self.workspace, appNpub: Self.app,
                                                 agentNpub: "npub1agent")
        let context = HostBridgeContext.from(job: job, trigger: [
            "channel_id": Self.channel, "thread_id": "../../etc", "message_id": Self.thread.uppercased(),
            "dispatch_metadata": metadata,
        ], binding: binding)
        #expect(context.origin == Self.origin && context.workspace_id == Self.workspace && context.app_npub == Self.app)
        #expect(context.scope_id == "76d518f7-c477-4374-bf74-5d36fda570ed" && context.channel_id == Self.channel)
        #expect(context.thread_id == nil && context.trigger_message_id == nil && context.task_id == nil)
        #expect(context.job_id == "job-1" && context.job_kind == "chat")
    }

    /// End to end: the production CLI launcher passes the session to a sandboxed child,
    /// whose own descendant (the stand-in `ambulando-cli`) can use it.
    @Test func launchedCLIDescendantReachesTheBridgeUnderSeatbelt() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try Fixture()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("home")
        let privateRoot = root.appendingPathComponent("private")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        let client = work.appendingPathComponent("client.py")
        try """
        import json, os, socket, struct, sys, time
        def recv(s, n):
            data = b""
            while len(data) < n:
                chunk = s.recv(n - len(data))
                if not chunk: raise SystemExit(3)
                data += chunk
            return data
        def call(req):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(os.environ["AMBULANDO_HOST_SOCKET"])
            req.update(v=1, session=os.environ["AMBULANDO_HOST_SESSION"])
            raw = json.dumps(req).encode()
            s.sendall(struct.pack(">I", len(raw)) + raw)
            return json.loads(recv(s, struct.unpack(">I", recv(s, 4))[0]))
        out = {"hello": call({"op": "hello"}),
               "sign": call({"op": "sign_nip98", "method": "GET", "url": sys.argv[2], "created_at": int(time.time())})}
        open(sys.argv[1], "w").write(json.dumps(out))
        """.write(to: client, atomically: true, encoding: .utf8)
        let result = work.appendingPathComponent("result.json")
        let cli = root.appendingPathComponent("fake")
        try """
        #!/bin/sh
        /usr/bin/python3 -I "\(client.path)" "\(result.path)" "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/me" || exit 9
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let lease = try fixture.lease()
        let db = try LocalAgentDatabase(path: privateRoot.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: privateRoot, startupTimeout: .seconds(20))
        let output = try await adapter.run(jobId: UUID().uuidString, kind: .codex, executableOverride: cli.path,
                                           prompt: "bridge", workDir: work.path, readOnlyFolders: [],
                                           readWriteFolders: [canonicalFilesystemPath(work.path)], bridge: lease)
        #expect(output.exitCode == 0 && output.text == "done")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [String: [String: Any]])
        #expect(object["hello"]?["ok"] as? Bool == true)
        #expect((object["hello"]?["agent"] as? [String: String])?["npub"] == fixture.identity.npub)
        #expect(object["sign"]?["ok"] as? Bool == true)
        #expect((object["sign"]?["authorization"] as? String)?.hasPrefix("Nostr ") == true)
        lease.close()
    }

    /// Opt-in interop with the standalone CLI adapter:
    /// `AMBULANDO_TEST_CLI_HOST_MODULE=<ambulando-skills>/core/host.mjs AMBULANDO_TEST_NODE="$(command -v node)" swift test --filter cliAdapterInterop`
    @Test func cliAdapterInterop() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let module = env["AMBULANDO_TEST_CLI_HOST_MODULE"], let node = env["AMBULANDO_TEST_NODE"] else { return }
        let fixture = try Fixture(bridge: HostLaunchBridge(approve: { _, content in
            content == "fixture note"
        }, deliver: { event, url, valid in
            valid() && event.content == "fixture note" && url == LocalAgentProfileRelays.urls.first
        }))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("home")
        let privateRoot = root.appendingPathComponent("private")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        let result = work.appendingPathComponent("interop.json")
        let script = work.appendingPathComponent("interop.mjs")
        let moduleURL = URL(fileURLWithPath: module).absoluteString
        try """
        import { createHash } from 'node:crypto';
        import { writeFileSync } from 'node:fs';
        const host = await import(\(String(reflecting: moduleURL)));
        const session = await host.openHostSession(process.env);
        const receipt = await session.publishNote('fixture note');
        if (!receipt.event_id || receipt.relays.length !== 1) throw Error('Missing simulated receipt');
        let rejected = false;
        try { await session.publishNote('reject'); } catch (e) { rejected = e.code === 'operation_denied'; }
        if (!rejected) throw Error('Expected denial');
        const { execFileSync } = await import('node:child_process');
        const { fileURLToPath } = await import('node:url');
        const cli = fileURLToPath(new URL('../bin/ambulando.mjs', \(String(reflecting: moduleURL))));
        for (const args of [['context', '--json'], ['flightdeck', 'context', '--json', '--bot-crypto']]) {
          const described = JSON.parse(execFileSync(process.execPath, [cli, ...args], { encoding: 'utf8' }));
          if (!described.ok || described.context.workspace_id !== session.hello.context.workspace_id ||
              described.context.origin !== session.hello.context.origin) throw Error('Wrong host context');
        }
        const now = Math.floor(Date.now() / 1000);
        const ws = session.hello.context.workspace_id;
        const url = `${session.hello.context.origin}/api/v4/flightdeck-pg/workspaces/${ws}/channels/${session.hello.context.channel_id}/messages`;
        const body = JSON.stringify({ body: 'hi' });
        const sha = s => createHash('sha256').update(s).digest('hex');
        const nip98 = await session.signEvent({ kind: 27235, created_at: now, content: '',
          tags: [['u', url], ['method', 'POST'], ['payload', sha(body)]] });
        const message = await session.signEvent({ kind: 33358, created_at: now, content: 'hi',
          tags: [['protocol', 'flightdeck_pg_message_instruction'], ['body_sha256', sha('hi')], ['workspace_id', ws],
                 ['channel_id', session.hello.context.channel_id], ['thread_id', session.hello.context.thread_id]] });
        let denied = null;
        try {
          await session.signEvent({ kind: 27235, created_at: now, content: '',
            tags: [['u', `${session.hello.context.origin}/api/v4/flightdeck-pg/workspaces/${ws}/authority-changes`], ['method', 'POST'], ['payload', sha('')]] });
        } catch (error) { denied = error.code; }
        writeFileSync(process.argv[2], JSON.stringify({ device: session.hello.device, context: session.hello.context,
          ops: session.hello.operations, nip98: nip98.pubkey, message: message.pubkey, denied }));
        """.write(to: script, atomically: true, encoding: .utf8)
        let cli = root.appendingPathComponent("fake")
        try """
        #!/bin/sh
        "\(node)" "\(script.path)" "\(result.path)" || exit 9
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let lease = try fixture.lease()
        let db = try LocalAgentDatabase(path: privateRoot.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: privateRoot, startupTimeout: .seconds(30))
        let output = try await adapter.run(jobId: UUID().uuidString, kind: .codex, executableOverride: cli.path,
                                           prompt: "interop", workDir: work.path, readOnlyFolders: [],
                                           readWriteFolders: [canonicalFilesystemPath(work.path)], bridge: lease)
        #expect(output.exitCode == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [String: Any])
        #expect(object["nip98"] as? String == fixture.identity.publicKeyHex)
        #expect(object["message"] as? String == fixture.identity.publicKeyHex)
        #expect(object["denied"] as? String == "operation_denied")
        #expect(object["ops"] as? [String] == ["hello", "sign_nip98", "sign_message", "nostr_publish", "doc_update", "content_create", "quick_data"])
        #expect((object["device"] as? [String: String])?["npub"] != nil)
        lease.close()
    }

    /// Opt-in end to end: the real `ambulando` CLI inside two sandboxed jobs runs `sync` through this bridge
    /// against the CLI repo's loopback NStack double (Tower record-sync v2 routes), then the store's read-only
    /// SQL views are checked. Every captured request is Schnorr-verified as the agent.
    /// `AMBULANDO_TEST_CLI_ROOT=<ambulando-skills> AMBULANDO_TEST_NODE="$(command -v node)" swift test --filter cliRecordSyncInterop`
    @Test func cliRecordSyncInterop() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let cliRoot = env["AMBULANDO_TEST_CLI_ROOT"], let node = env["AMBULANDO_TEST_NODE"] else { return }
        let fixture = try Fixture()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("home")
        let privateRoot = root.appendingPathComponent("private")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        let cli = URL(fileURLWithPath: cliRoot)
        func moduleURL(_ path: String) -> String { String(reflecting: cli.appendingPathComponent(path).absoluteString) }

        // Tower record-sync v2 double, outside the job sandbox. Cursors and client ids are UUIDs as in Tower.
        let ready = root.appendingPathComponent("ready.json"), log = root.appendingPathComponent("requests.json")
        let server = root.appendingPathComponent("server.mjs")
        try """
        import { writeFileSync } from 'node:fs';
        import { randomUUID } from 'node:crypto';
        const { startFakeNStack } = await import(\(moduleURL("test/remote-fixture.mjs")));
        const [, , ready, log, ws] = process.argv;
        const P = `/api/v4/flightdeck-pg/workspaces/${ws}/record-sync`;
        const id = () => randomUUID();
        const ids = { scope: id(), channel: id(), thread: id(), m1: id(), m2: id(), m3: id(), task: id() };
        const c = [id(), id(), id(), id()];
        const change = (family, rid, version, row, operation = 'upsert') => ({ family, id: rid, operation, version: String(version),
          workspace_id: ws, scope_id: ids.scope, channel_id: family === 'scope' ? null : ids.channel, row: operation === 'delete' ? null : row });
        const pages = {
          [c[0]]: { mode: 'snapshot', next_cursor: c[1], has_more: true, snapshot_complete: true, changes: [
            change('scope', ids.scope, 1, { id: ids.scope, name: 'Ops' }), change('channel', ids.channel, 1, { id: ids.channel, name: 'general' }),
            change('thread', ids.thread, 1, { id: ids.thread, title: 'Launch' }),
            change('message', ids.m1, 1, { id: ids.m1, thread_id: ids.thread, body: 'hello bridge' }),
            change('message', ids.m2, 1, { id: ids.m2, thread_id: ids.thread, body: 'to delete' }),
            change('task', ids.task, 1, { id: ids.task, title: 'Ship', state: 'todo' })] },
          [c[1]]: { mode: 'delta', next_cursor: c[2], has_more: false, snapshot_complete: true, changes: [
            change('task', ids.task, 2, { id: ids.task, title: 'Ship', state: 'review' }), change('message', ids.m2, 2, null, 'delete')] },
          [c[2]]: { mode: 'delta', next_cursor: c[3], has_more: false, snapshot_complete: true, changes: [
            change('message', ids.m3, 3, { id: ids.m3, thread_id: ids.thread, body: 'second job' })] },
        };
        const clients = new Map();
        const routes = {
          [`POST ${P}/clients/:id`]: ({ params, rawBody }) => {
            if (rawBody !== '') return { status: 400, body: { error: 'invalid_body' } };
            clients.set(params.id, 0n);
            return { body: { protocol_version: 2, client_id: params.id, initial_cursor: c[0], checkpoint_cursor: null, checkpoint_revision: '0' } };
          },
          [`GET ${P}/clients/:id`]: ({ params }) => ({ body: { protocol_version: 2, client_id: params.id, checkpoint_revision: String(clients.get(params.id)) } }),
          [`POST ${P}/clients/:id/ack`]: ({ params, body }) => {
            if (!clients.has(params.id)) return { status: 409, body: { error: 'client_not_registered' } };
            if (body.expected_revision !== String(clients.get(params.id))) return { status: 409, body: { error: 'checkpoint_conflict' } };
            clients.set(params.id, clients.get(params.id) + 1n);
            return { body: { protocol_version: 2, client_id: params.id, checkpoint_cursor: body.cursor, checkpoint_revision: String(clients.get(params.id)) } };
          },
          [`GET ${P}`]: ({ query }) => {
            if (query.protocol_version !== '2' || !clients.has(query.client_id)) return { status: 409, body: { error: 'client_not_registered' } };
            const page = pages[query.cursor];
            if (!page) return { status: 409, body: { error: 'page_token_invalid' } };
            return { body: { protocol_version: 2, client_id: query.client_id, checkpoint_revision: String(clients.get(query.client_id)),
              actors: [], partitions_complete: [], ...page } };
          },
        };
        const fake = await startFakeNStack(routes);
        const dump = () => writeFileSync(log, JSON.stringify(fake.requests.map(r => ({ method: r.method, path: r.path, query: r.query,
          app: r.headers['x-flightdeck-pg-app-npub'] ?? null, auth: r.auth.ok ? r.auth.event : { failed: r.auth.reason } }))));
        process.on('SIGTERM', () => { dump(); process.exit(0); });
        writeFileSync(ready, JSON.stringify({ backend: fake.backend }));
        """.write(to: server, atomically: true, encoding: .utf8)
        let serverProcess = Process()
        serverProcess.executableURL = URL(fileURLWithPath: node)
        serverProcess.arguments = [server.path, ready.path, log.path, Self.workspace]
        try serverProcess.run()
        defer { if serverProcess.isRunning { serverProcess.terminate() } }
        var backend: String?
        for _ in 0..<100 where backend == nil {
            if let data = try? Data(contentsOf: ready) { backend = (try JSONSerialization.jsonObject(with: data) as? [String: String])?["backend"] }
            else { try await Task.sleep(for: .milliseconds(100)) }
        }
        let origin = try #require(backend)

        // Job script: the CLI and a direct adapter probe run as descendants of the sandboxed job root.
        let store = work.appendingPathComponent("amb")
        let probe = work.appendingPathComponent("probe.mjs")
        try """
        import { createHash } from 'node:crypto';
        const host = await import(\(moduleURL("core/host.mjs")));
        const session = await host.openHostSession(process.env);
        const { origin, workspace_id: ws } = session.hello.context;
        const sha = s => createHash('sha256').update(s).digest('hex');
        const now = Math.floor(Date.now() / 1000);
        const base = `${origin}/api/v4/flightdeck-pg/workspaces/${ws}/record-sync`;
        const client = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
        const attempts = {
          repair: ['POST', `${base}/repair`, sha('{"records":[]}')],
          priority: ['GET', `${base}/priority`],
          register_with_body: ['POST', `${base}/clients/${client}?protocol_version=2`, sha('{}')],
          v1_page: ['GET', `${base}?protocol_version=1`],
        };
        const out = {};
        for (const [name, [method, u, payload]] of Object.entries(attempts)) {
          const tags = [['u', u], ['method', method], ...(payload ? [['payload', payload]] : [])];
          try { await session.signEvent({ kind: 27235, created_at: now, content: '', tags }); out[name] = 'signed'; }
          catch (error) { out[name] = error.code; }
        }
        console.log(JSON.stringify(out));
        """.write(to: probe, atomically: true, encoding: .utf8)
        let bin = cli.appendingPathComponent("bin/ambulando.mjs").path
        func job(_ tag: String, probe runProbe: Bool) throws -> URL {
            let script = root.appendingPathComponent("job-\(tag)")
            let probeLine = runProbe ? "\"\(node)\" \"\(probe.path)\" > probe.json 2> probe.err || exit 13" : ""
            try """
            #!/bin/sh
            export AMBULANDO_HOME="\(store.path)"
            cd "\(work.path)" || exit 9
            "\(node)" "\(bin)" host status --json > "host-\(tag).json" 2> "host-\(tag).err" || exit 10
            "\(node)" "\(bin)" sync --json > "sync-\(tag).json" 2> "sync-\(tag).err" || exit 11
            "\(node)" "\(bin)" sync status --json > "status-\(tag).json" 2> "status-\(tag).err" || exit 12
            \(probeLine)
            echo '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
            """.write(to: script, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return script
        }
        let db = try LocalAgentDatabase(path: privateRoot.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: privateRoot, startupTimeout: .seconds(60))
        func json(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: work.appendingPathComponent(name))
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "\(name)")
        }
        func errors(_ tag: String) -> String {
            ["host", "sync", "status"].map { (try? String(contentsOf: work.appendingPathComponent("\($0)-\(tag).err"), encoding: .utf8)) ?? "" }.joined()
        }
        var devices: [[String: String]] = []
        for (index, tag) in ["first", "second"].enumerated() {
            let lease = try fixture.lease(origin: origin)
            let output = try await adapter.run(jobId: UUID().uuidString, kind: .codex, executableOverride: try job(tag, probe: index == 0).path,
                                               prompt: "sync", workDir: work.path, readOnlyFolders: [],
                                               readWriteFolders: [canonicalFilesystemPath(work.path)], bridge: lease)
            #expect(output.exitCode == 0, "\(tag): \(errors(tag))")
            lease.close()
            devices.append(try #require(try json("host-\(tag).json")["device"] as? [String: String]))
            let sync = try json("sync-\(tag).json")
            #expect(sync["status"] as? String == "current", "\(sync)")
            #expect(sync["pages"] as? Int == (index == 0 ? 2 : 1))
            #expect(sync["changes"] as? Int == (index == 0 ? 8 : 1))
            #expect(sync["cursor_committed"] as? Bool == true)
            #expect(try json("status-\(tag).json")["status"] as? String == "current")
        }
        // The device is the pinned Routine installation key, identical across job sessions.
        let machine = try RoutineMachine(store: fixture.store)
        #expect(devices[0] == devices[1])
        #expect(devices[0]["npub"] == NostrKeys.npub(publicKeyHex: machine.publicKey))
        #expect(devices[0]["fingerprint"] == machine.fingerprint)
        #expect(devices[0]["fingerprint"] == SHA256Hex.of(try #require(Data(hexString: machine.publicKey))))
        // Routes outside the CLI's cache client are refused end to end.
        #expect(try json("probe.json") as? [String: String] == ["repair": "operation_denied", "priority": "operation_denied",
                                                                "register_with_body": "operation_denied", "v1_page": "operation_denied"])

        serverProcess.terminate()
        serverProcess.waitUntilExit()
        // Verify captured requests and the local SQL views outside the sandbox.
        let verify = root.appendingPathComponent("verify.mjs"), report = root.appendingPathComponent("report.json")
        try """
        import { readFileSync, writeFileSync } from 'node:fs';
        const { verifyEvent } = await import(\(moduleURL("core/identity.mjs")));
        const { queryDatabase, storePaths } = await import(\(moduleURL("core/store.mjs")));
        const [, , log, out, home, npub, pubkey] = process.argv;
        const requests = JSON.parse(readFileSync(log, 'utf8'));
        const { dbPath } = storePaths({ root: home, npub });
        const q = sql => queryDatabase({ dbPath, sql }).rows.map(row => ({ ...row }));
        writeFileSync(out, JSON.stringify({
          routes: requests.map(r => `${r.method} ${r.path.replace(/^.*\\/record-sync/, '')}`),
          verified: requests.every(r => r.auth && !r.auth.failed && r.auth.pubkey === pubkey && verifyEvent(r.auth)),
          apps: [...new Set(requests.map(r => r.app))],
          tasks: q('SELECT title, state FROM tasks'),
          messages: q('SELECT body FROM messages ORDER BY body').map(r => r.body),
          names: [...q('SELECT name FROM scopes'), ...q('SELECT name FROM channels')].map(r => r.name),
          threads: q('SELECT title FROM threads').map(r => r.title),
          sync: q("SELECT cursor, complete FROM sync_state WHERE stream = 'records'"),
          denied_write: (() => { try { q("DELETE FROM tasks"); return 'allowed'; } catch (e) { return e.code; } })(),
        }));
        """.write(to: verify, atomically: true, encoding: .utf8)
        let verifier = Process()
        verifier.executableURL = URL(fileURLWithPath: node)
        verifier.arguments = [verify.path, log.path, report.path, store.path, fixture.identity.npub, fixture.identity.publicKeyHex]
        try verifier.run()
        verifier.waitUntilExit()
        #expect(verifier.terminationStatus == 0)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        let client = "/clients/:id"
        let routes = (result["routes"] as? [String] ?? []).map { $0.replacing(/\/clients\/[0-9a-f-]{36}/, with: client) }
        #expect(routes == ["POST \(client)", "GET ", "POST \(client)/ack", "GET ", "POST \(client)/ack", "GET ", "POST \(client)/ack"])
        #expect(result["verified"] as? Bool == true)
        #expect(result["apps"] as? [String] == [Self.app])
        #expect(result["tasks"] as? [[String: String]] == [["title": "Ship", "state": "review"]])
        #expect(result["messages"] as? [String] == ["hello bridge", "second job"])
        #expect(Set(result["names"] as? [String] ?? []) == ["Ops", "general"])
        #expect(result["threads"] as? [String] == ["Launch"])
        #expect((result["sync"] as? [[String: Any]])?.count == 1)
        #expect(result["denied_write"] as? String != "allowed")
    }

    @Test func engineBridgeFollowsJobStatusAndBindingAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try Fixture()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore())
        await engine.useBridge(fixture.bridge)
        var binding = WorkspaceEnrollmentBinding(origin: Self.origin, workspaceId: Self.workspace, appNpub: Self.app,
                                                 agentNpub: engine.identity.npub)
        try engine.db.saveBinding(binding)
        let trigger = String(decoding: try JSONEncoder().encode(["target_kind": "chat", "channel_id": Self.channel,
                                                                 "thread_id": Self.thread]), as: UTF8.self)
        let jobId = try #require(try engine.db.admitNotification(bindingId: binding.id, notificationId: UUID().uuidString,
            instructionDigest: String(repeating: "0", count: 64), kind: "chat", triggerJSON: trigger, prompt: "p"))
        let job = try #require(try engine.db.getJob(jobId))
        let lease = try #require(await engine.openBridge(job, binding: binding))
        lease.attach(pid: getpid())
        let socket = lease.environment["AMBULANDO_HOST_SOCKET"]!
        // Queued, not running: the session is not usable yet.
        #expect(try Self.call(socket, Self.request(lease, "hello"))["code"] as? String == "session_expired")
        #expect(try engine.db.claimQueuedJob(jobId))
        let hello = try Self.call(socket, Self.request(lease, "hello"))
        #expect((hello["agent"] as? [String: String])?["npub"] == engine.identity.npub)
        #expect((hello["context"] as? [String: String])?["thread_id"] == Self.thread)
        let signed = try Self.call(socket, Self.request(lease, "sign_nip98", ["method": "POST", "url": Self.messagesURL(),
                                                                             "body_sha256": SHA256Hex.of("x")]))
        let header = try #require(signed["authorization"] as? String)
        let event = try JSONDecoder().decode(NostrEvent.self, from: Data(base64Encoded: String(header.dropFirst(6)))!)
        #expect(event.pubkey == engine.identity.publicKeyHex && NostrSerialization.verify(event))
        let scopes = try Self.call(socket, Self.request(lease, "sign_nip98", ["method": "GET",
            "url": "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/scopes?limit=200"]))
        #expect(scopes["ok"] as? Bool == true)
        let register = try Self.call(socket, Self.request(lease, "sign_nip98", ["method": "POST",
            "url": "\(Self.origin)/api/v4/flightdeck-pg/workspaces/\(Self.workspace)/record-sync/clients/\(Self.channel)?protocol_version=2",
            "body_sha256": SHA256Hex.of(Data())]))
        #expect(register["ok"] as? Bool == true)

        binding.enabled = false
        try engine.db.saveBinding(binding)
        #expect(try Self.call(socket, Self.request(lease, "sign_nip98", ["method": "GET", "url": Self.messagesURL()]))["code"]
                as? String == "session_expired")
        lease.close()
    }
}
