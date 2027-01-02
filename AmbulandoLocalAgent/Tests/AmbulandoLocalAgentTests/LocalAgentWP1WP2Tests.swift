import enum AmbulandoSyncCrypto.NIP44
import enum AmbulandoSyncCrypto.SyncCipher
import enum AmbulandoSyncCrypto.SyncPayload
import struct AmbulandoSyncCrypto.SyncEnvelope
import Foundation
import Network
import P256K
import XCTest
@testable import AmbulandoLocalAgent

// MARK: - Lightweight Local HTTP Test Server (NWListener, supports fake OpenAI/Tinfoil/NStack)

final class LocalHTTPTestServer: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let pathAndQuery: String
        let headers: [String: String]
        let body: Data
    }

    struct HTTPResponse: Sendable {
        let status: Int
        let contentType: String
        let body: Data

        var routerHost: String?
        var responseNonce: String?

        static func json(_ status: Int = 200, _ object: Any) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return HTTPResponse(status: status, contentType: "application/json", body: data)
        }

        static func sse(_ chunks: [[String: Any]]) -> HTTPResponse {
            let text = chunks.map { chunk -> String in
                let data = (try? JSONSerialization.data(withJSONObject: chunk)) ?? Data("{}".utf8)
                return "data: \(String(decoding: data, as: UTF8.self))\n\n"
            }.joined() + "data: [DONE]\n\n"
            return HTTPResponse(status: 200, contentType: "text/event-stream", body: Data(text.utf8))
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.http.server")
    private let handler: @Sendable (RecordedRequest) async -> HTTPResponse
    private let lock = NSLock()
    private var _requests: [RecordedRequest] = []
    private(set) var port: UInt16 = 0

    var baseURL: String { "http://127.0.0.1:\(port)" }
    var requests: [RecordedRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    init(handler: @escaping @Sendable (RecordedRequest) async -> HTTPResponse) throws {
        self.handler = handler
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let localListener = try NWListener(using: params)
        self.listener = localListener

        final class StartBox: @unchecked Sendable {
            var port: UInt16 = 0
            var error: Error?
        }
        let box = StartBox()
        let sem = DispatchSemaphore(value: 0)

        localListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                box.port = localListener.port?.rawValue ?? 0
                sem.signal()
            case .failed(let err):
                box.error = err
                sem.signal()
            default:
                break
            }
        }
        localListener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        localListener.start(queue: queue)
        sem.wait()
        if let err = box.error { throw err }
        self.port = box.port
    }

    deinit {
        listener.cancel()
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, acc: Data())
    }

    private func read(_ conn: NWConnection, acc: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = acc
            if let data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                let bodyStart = range.upperBound
                var contentLength = 0
                var headers: [String: String] = [:]
                let lines = headerText.split(separator: "\r\n").map(String.init)
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                        if k == "content-length" { contentLength = Int(v) ?? 0 }
                    }
                }
                if buf.count - bodyStart >= contentLength {
                    let reqLine = lines.first?.split(separator: " ").map(String.init) ?? ["GET", "/"]
                    let recorded = RecordedRequest(
                        method: reqLine.first ?? "GET",
                        pathAndQuery: reqLine.count > 1 ? reqLine[1] : "/",
                        headers: headers,
                        body: Data(buf[bodyStart..<(bodyStart + contentLength)])
                    )
                    self.lock.lock(); self._requests.append(recorded); self.lock.unlock()
                    Task {
                        let resp = await self.handler(recorded)
                        let router = resp.routerHost.map { "Tinfoil-Router-Host: \($0)\r\n" } ?? ""
                        let nonce = resp.responseNonce.map { "Ehbp-Response-Nonce: \($0)\r\n" } ?? ""
                        let head = "HTTP/1.1 \(resp.status) OK\r\nContent-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\n\(router)\(nonce)Connection: close\r\n\r\n"
                        var out = Data(head.utf8)
                        out.append(resp.body)
                        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                    }
                    return
                }
            }
            if isComplete { conn.cancel() } else { self.read(conn, acc: buf) }
        }
    }
}

// MARK: - Helpers

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeSignedChatMessage(
    authorScalar: Data,
    workspaceId: String,
    channelId: String,
    threadId: String,
    messageId: String = UUID().uuidString.lowercased(),
    body: String,
    mentionedAgentNpub: String? = nil,
    directRecipientNpub: String? = nil,
    tamperBodyAfterSign: String? = nil,
    rootWithoutThreadTag: Bool = false
) throws -> [String: Any] {
    let key = try P256K.Schnorr.PrivateKey(dataRepresentation: authorScalar)
    let pubHex = Data(key.xonly.bytes).hexString
    let authorNpub = NostrKeys.npub(publicKeyHex: pubHex)!
    let bodyHash = SHA256Hex.of(body)
    let now = Int64(Date().timeIntervalSince1970)
    let tags: [[String]] = [
        ["protocol", "flightdeck_pg_message_instruction"],
        ["body_sha256", bodyHash],
        ["workspace_id", workspaceId],
        ["channel_id", channelId],
    ] + (rootWithoutThreadTag ? [] : [["thread_id", threadId]])
    let event = try NostrSerialization.sign(template: NostrEventTemplate(kind: 33358, tags: tags, content: body, createdAt: now), secretScalar: authorScalar)
    var mentions: [[String: Any]] = []
    if let mentionedAgentNpub {
        mentions.append(["type": "agent", "npub": mentionedAgentNpub])
    }
    var metadata: [String: Any] = [
        "agent_instruction_signature": [
            "version": 1,
            "protocol": "flightdeck_pg_message_instruction",
            "signer_npub": authorNpub,
            "body_sha256": bodyHash,
            "nostr_event": event.jsonObject,
        ],
    ]
    if let directRecipientNpub {
        metadata["agent_direct_recipient_npub"] = directRecipientNpub
    }
    return [
        "id": messageId,
        "workspace_id": workspaceId,
        "channel_id": channelId,
        "thread_id": threadId,
        "thread_source_message_id": rootWithoutThreadTag ? messageId : NSNull(),
        "body": tamperBodyAfterSign ?? body,
        "created_at": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(now))),
        "created_by_actor_npub": authorNpub,
        "record_state": "active",
        "row_version": 1,
        "mentions": mentions,
        "metadata": metadata,
    ]
}

// MARK: - Tower `agent_notifications.v1` response shapes
// Mirrors nostr-stack src/services/agent-notifications.ts (createOrRecoverSubscription, serializeEnvelope, contextIn).

func towerSubscription(id: String, consumerId: String, recipient: String, cursor: String, created: Bool, ackedThrough: Int = 0,
                       gap: [String: Any]? = nil) -> [String: Any] {
    var body: [String: Any] = [
        "recipient_npub": recipient,
        "created": created,
        "subscription": ["id": id, "consumer_id": consumerId, "floor_at": "2026-12-12T01:05:23.000Z", "policy_version": 1,
                         "acked_through_seq": ackedThrough, "created_at": "2026-12-12T01:05:23.000Z"],
        "cursor": cursor,
    ]
    if let gap { body["gap"] = gap }
    return body
}

private func towerEnvelope(id: String, kind: String, sourceType: String, sourceId: String, channelId: String, threadId: Any, taskId: Any,
                           author: Any) -> [String: Any] {
    ["id": id, "seq": 1, "kind": kind, "reason": "canonical_mention", "state": "active",
     "source": ["type": sourceType, "id": sourceId, "version": 1, "channel_id": channelId, "thread_id": threadId, "task_id": taskId, "doc_id": NSNull()],
     "author_npub": author, "occurred_at": "2026-12-12T01:06:00.000Z", "origin_notification_id": NSNull()]
}

private func towerChannel(_ channel: [String: Any]) -> [String: Any] {
    var full = channel
    full["scope_id"] = full["scope_id"] ?? UUID().uuidString.lowercased()
    full["name"] = full["name"] ?? "general"
    full["participant_npubs"] = full["participant_npubs"] ?? []
    full["metadata"] = full["metadata"] ?? ["agent_chat": NSNull()]
    full["agent_chat"] = full["agent_chat"] ?? NSNull()
    return full
}

func towerMessageContext(id: String, kind: String, channel: [String: Any], message: Any, window: [Any] = []) -> [String: Any] {
    let msg = message as? [String: Any] ?? [:]
    let channelId = channel["id"] as? String ?? ""
    let threadId = msg["thread_id"] as? String ?? ""
    return [
        "notification": towerEnvelope(id: id, kind: kind, sourceType: "message", sourceId: msg["id"] as? String ?? "", channelId: channelId,
                                      threadId: threadId, taskId: NSNull(), author: msg["created_by_actor_npub"] ?? NSNull()),
        "policy": ["context": "bounded_transcript", "window_messages": 20, "window_bytes": 32_768],
        "channel": towerChannel(channel),
        "thread": ["id": threadId, "title": "", "source_message_id": msg["id"] ?? NSNull(), "parent_thread_id": NSNull(), "branch_point_message_id": NSNull()],
        "trigger": ["type": "message", "message": message],
        "window": ["messages": window, "truncated": false],
    ]
}

func towerTaskContext(id: String, author: String, channel: [String: Any], task: [String: Any]) -> [String: Any] {
    var fullTask = task
    fullTask["scope_id"] = fullTask["scope_id"] ?? UUID().uuidString.lowercased()
    return [
        "notification": towerEnvelope(id: id, kind: "task_assigned", sourceType: "task", sourceId: task["id"] as? String ?? "",
                                      channelId: channel["id"] as? String ?? "", threadId: NSNull(), taskId: task["id"] ?? NSNull(), author: author),
        "policy": ["context": "bounded_transcript", "window_messages": 20, "window_bytes": 32_768],
        "channel": towerChannel(channel),
        "trigger": ["type": "task", "task": fullTask, "comment": NSNull()],
        "window": ["comments": [], "truncated": false],
    ]
}

// MARK: - WP1 & WP2 Test Suite

final class LocalAgentWP1WP2Tests: XCTestCase {

    // MARK: WP1 — Durable Lifecycle, Auto-Reconnect, Persistent Stop & Crash Recovery

    func testDurableStopPersistsAcrossRestartWakeAndNetworkReturn() async throws {
        let root = try makeTempDir("wp1-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()

        // 1. Fresh boot starts automatically (desired_state == enabled).
        let engine1 = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        await engine1.boot(installSystemObservers: false, sweepOrphans: false)
        var snap = try await engine1.healthSnapshot()
        XCTAssertEqual(snap.desiredState, .enabled)
        XCTAssertNotEqual(snap.connectionState, .stopped)

        // 2. Wake & network loss/return trigger automatic reconnect while enabled.
        await engine1.handleNetworkPathChange(satisfied: false)
        snap = try await engine1.healthSnapshot()
        XCTAssertEqual(snap.connectionState, .offline)
        await engine1.handleNetworkPathChange(satisfied: true)
        await engine1.handleSystemWake()
        snap = try await engine1.healthSnapshot()
        XCTAssertEqual(snap.desiredState, .enabled)
        XCTAssertNotEqual(snap.connectionState, .stopped)

        // 3. Explicit Stop persists across relaunch, wake, and network return.
        try await engine1.stop()
        snap = try await engine1.healthSnapshot()
        XCTAssertEqual(snap.desiredState, .stopped)
        XCTAssertEqual(snap.connectionState, .stopped)
        await engine1.shutdown()

        // Simulate full process relaunch on the same durable SQLite database.
        let engine2 = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        await engine2.boot(installSystemObservers: false, sweepOrphans: false)
        await engine2.handleSystemWake()
        await engine2.handleNetworkPathChange(satisfied: false)
        await engine2.handleNetworkPathChange(satisfied: true)
        let snap2 = try await engine2.healthSnapshot()
        XCTAssertEqual(snap2.desiredState, .stopped)
        XCTAssertEqual(snap2.connectionState, .stopped)
        XCTAssertEqual(snap2.agentNpub, snap.agentNpub, "Agent identity must persist across relaunch.")

        // 4. Explicit Start re-enables automatic lifecycle.
        try await engine2.start()
        let snap3 = try await engine2.healthSnapshot()
        XCTAssertEqual(snap3.desiredState, .enabled)
        XCTAssertNotEqual(snap3.connectionState, .stopped)
        await engine2.shutdown()
    }

    func testStartupCrashRecoveryMarksRunningJobsInterruptedAndSendingUncertain() throws {
        let root = try makeTempDir("wp1-crash-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbPath = root.appendingPathComponent("local-agent.sqlite").path

        do {
            let db = try LocalAgentDatabase(path: dbPath)
            let jobId = try db.createLocalJob(prompt: "In-flight folder work")
            try db.updateJobStatus(id: jobId, status: "running")
            let effectId = try db.recordSideEffectIntent(jobId: jobId, bindingId: "b1", operationKey: "tinfoil", digest: "abc")
            let deliveryId = try db.finishJobAndEnqueueReply(
                jobId: "job-done",
                status: "completed",
                result: "done",
                bindingId: "b1",
                targetKind: "chat",
                channelId: UUID().uuidString.lowercased(),
                threadId: UUID().uuidString.lowercased(),
                taskId: nil,
                originNotificationId: nil,
                replyBody: "hello"
            )
            try db.updateOutboxStatus(id: deliveryId, status: "sending", incrementAttempts: true)
            // Keep jobId running so recovery catches it.
            XCTAssertFalse(effectId.isEmpty)
        }

        // Reopen database after simulated crash.
        let recovered = try LocalAgentDatabase(path: dbPath)
        XCTAssertEqual(try recovered.countJobs(status: "interrupted"), 1)
        XCTAssertEqual(try recovered.countJobs(status: "running"), 0)
        XCTAssertEqual(try recovered.countOutbox(status: "uncertain"), 1)
        XCTAssertEqual(try recovered.listSideEffects(status: "uncertain").count, 1)
    }

    // MARK: WP1 — Signing Policy, Internet Grants & Secret Redaction

    func testSigningPolicyAndManagedRelaySeamAndSecretRedaction() throws {
        let secrets = InMemorySecretStore()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: secrets)
        let ws = UUID().uuidString.lowercased()
        let policy = AgentSigningPolicy(
            allowedNStackOrigins: ["https://sb4.otherstuff.studio"],
            allowedWorkspaces: [ws],
            allowedRelayOrigin: "https://ai.ambulando.app"
        )

        // Approved NStack agent-notifications route succeeds with nonce + payload tags.
        let okNStack = URL(string: "https://sb4.otherstuff.studio/api/v4/flightdeck-pg/workspaces/\(ws)/agent-notifications/subscriptions")!
        let authHeader = try identity.nstackAuthorization(url: okNStack, method: "POST", body: Data("{\"consumer_id\":\"c1\"}".utf8), policy: policy)
        XCTAssertTrue(authHeader.hasPrefix("Nostr "))
        let rawEvent = Data(base64Encoded: String(authHeader.dropFirst(6)))!
        let event = try JSONDecoder().decode(NostrEvent.self, from: rawEvent)
        XCTAssertEqual(event.kind, 27235)
        XCTAssertTrue(NostrSerialization.verify(event))
        XCTAssertTrue(event.tags.contains(where: { $0.first == "nonce" && $0.count == 2 && $0[1].count == 32 }))
        XCTAssertTrue(event.tags.contains(where: { $0.first == "payload" }))

        // Unapproved origin or foreign workspace is denied.
        let badOrigin = URL(string: "https://evil.example/api/v4/flightdeck-pg/workspaces/\(ws)/me")!
        XCTAssertThrowsError(try identity.nstackAuthorization(url: badOrigin, method: "GET", body: nil, policy: policy))
        let foreignWs = UUID().uuidString.lowercased()
        let badWs = URL(string: "https://sb4.otherstuff.studio/api/v4/flightdeck-pg/workspaces/\(foreignWs)/me")!
        XCTAssertThrowsError(try identity.nstackAuthorization(url: badWs, method: "GET", body: nil, policy: policy))

        // Approved managed Tinfoil relay route succeeds; arbitrary path denied.
        let okRelay = URL(string: "https://ai.ambulando.app/v1/relay/v1/chat/completions")!
        let relayAuth = try identity.managedRelayAuthorization(url: okRelay, method: "POST", ciphertextBody: Data("ciphertext-bytes".utf8), policy: policy)
        XCTAssertTrue(relayAuth.hasPrefix("Nostr "))
        let badRelay = URL(string: "https://ai.ambulando.app/admin/v1/audit")!
        XCTAssertThrowsError(try identity.managedRelayAuthorization(url: badRelay, method: "GET", ciphertextBody: nil, policy: policy))

        // Internet permission modes: off, always, 24h, 7d, revocation.
        let now = Date()
        let g24 = InternetPermissionGrant.granted(.hours24, now: now)
        XCTAssertTrue(g24.isCurrentlyAllowed(now: now.addingTimeInterval(3600)))
        XCTAssertFalse(g24.isCurrentlyAllowed(now: now.addingTimeInterval(24 * 3600 + 1)))
        let g7d = InternetPermissionGrant.granted(.days7, now: now)
        XCTAssertTrue(g7d.isCurrentlyAllowed(now: now.addingTimeInterval(6 * 86400)))
        XCTAssertFalse(g7d.isCurrentlyAllowed(now: now.addingTimeInterval(7 * 86400 + 1)))
        let gAlways = InternetPermissionGrant.granted(.always, now: now)
        XCTAssertTrue(gAlways.isCurrentlyAllowed(now: now.addingTimeInterval(365 * 86400)))
        XCTAssertFalse(gAlways.revoked(now: now).isCurrentlyAllowed(now: now))

        // Secret redactor removes OpenRouter keys, nsec, and Bearer tokens.
        let redacted = SecretRedactor.redact("key=sk-or-v1-abcdef1234567890 nsec1abcdefghijklmnopqrstuvwxyz0123456 Bearer supersecretoken123456")
        XCTAssertFalse(redacted.contains("sk-or-v1"))
        XCTAssertFalse(redacted.contains("nsec1"))
        XCTAssertFalse(redacted.contains("supersecretoken"))
    }

    // MARK: WP1 — Real Pi Durable 1.5.0 Probe, Useful Folder Task, Kernel Read-Only & Kernel Internet-Off Proof

    func testRealPiDurableProbeAndFolderTaskAndKernelBoundaries() async throws {
        let root = try makeTempDir("wp1-pi-durable")
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let roDir = root.appendingPathComponent("readonly-ref", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "Item A: 19\nItem B: 23\n".write(to: workDir.appendingPathComponent("ledger.txt"), atomically: true, encoding: .utf8)
        try "IMMUTABLE\n".write(to: roDir.appendingPathComponent("ref.txt"), atomically: true, encoding: .utf8)

        let fakeSecretKey = "sk-or-v1-test-secret-never-in-worker-9999"
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let turnCounter = CounterBox()

        // Mock OpenRouter upstream verifying host attaches Bearer key (never worker!).
        let mockOpenRouter = try LocalHTTPTestServer { req in
            XCTAssertEqual(req.headers["authorization"], "Bearer \(fakeSecretKey)")
            let current = turnCounter.next()

            if current == 1 {
                // Attempt: 1) read ledger.txt, 2) bash write to read-only folder (kernel-denied!), 3) bash outbound internet check (kernel-denied!).
                let bashCmd = "echo hacked > '\(roDir.path)/pwned.txt' 2>&1; echo RO_RC=$?; node -e \"fetch('https://1.1.1.1').then(()=>console.log('EXTERN'+'AL_REACHED')).catch(e=>console.log('NET_BLOCKED',e.cause?.code||e.message))\""
                return .sse([
                    [
                        "id": "cmpl-1",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [[
                            "index": 0,
                            "delta": [
                                "role": "assistant",
                                "tool_calls": [
                                    ["index": 0, "id": "call_read", "type": "function", "function": ["name": "read", "arguments": "{\"path\":\"ledger.txt\"}"]],
                                    ["index": 1, "id": "call_bash", "type": "function", "function": ["name": "bash", "arguments": "{\"command\":\(String(decoding: try! JSONEncoder().encode(bashCmd), as: UTF8.self))}"]],
                                ],
                            ],
                            "finish_reason": NSNull(),
                        ]],
                    ],
                    [
                        "id": "cmpl-1",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [["index": 0, "delta": [:], "finish_reason": "tool_calls"]],
                    ],
                ])
            } else if current == 2 {
                // Write useful summary report to approved read-write work folder.
                return .sse([
                    [
                        "id": "cmpl-2",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [[
                            "index": 0,
                            "delta": [
                                "role": "assistant",
                                "tool_calls": [
                                    ["index": 0, "id": "call_write", "type": "function", "function": ["name": "write", "arguments": "{\"path\":\"report.md\",\"content\":\"# Ledger Report\\nTotal: 42\\n\"}"]],
                                ],
                            ],
                            "finish_reason": NSNull(),
                        ]],
                    ],
                    [
                        "id": "cmpl-2",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [["index": 0, "delta": [:], "finish_reason": "tool_calls"]],
                    ],
                ])
            } else {
                return .sse([
                    [
                        "id": "cmpl-3",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [["index": 0, "delta": ["role": "assistant", "content": "Wrote report.md with total 42."], "finish_reason": NSNull()]],
                    ],
                    [
                        "id": "cmpl-3",
                        "object": "chat.completion.chunk",
                        "model": "deepseek/deepseek-chat",
                        "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]],
                    ],
                ])
            }
        }

        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host-private"), secretStore: secrets)
        guard let runner = engine.piRunner else {
            XCTFail("Pi Durable runtime not located")
            return
        }

        // 1. Verify actual Pi Durable 1.5.0 probe + secret-free env.
        let probe = try await runner.probe()
        XCTAssertEqual(probe.piDurable, "1.5.0")
        XCTAssertEqual(probe.piAi, "1.5.0")
        XCTAssertEqual(probe.chord, "1.5.0")
        XCTAssertFalse(probe.envKeys.contains("OPENROUTER_API_KEY"))

        // Use the same scope-checked IPC grant as a signed-in Mac, with a synthetic account.
        let descriptor = root.appendingPathComponent("control.json")
        let host = try HostControlServer(engine: engine, descriptorURL: descriptor)
        _ = try await host.start()
        defer { host.stop() }
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptor))
        let owner = String(repeating: "ab", count: 32)
        let agent = engine.identity.publicKeyHex
        let origin = "https://owner.test"
        _ = try await client.accountSettings(owner: owner, origin: origin, agent: agent, link: true)
        try await engine.setProviderConfig(.init(mode: .byoOpenRouter))
        try await client.grantRouter(owner: owner, origin: origin, agent: agent, revision: 1, token: fakeSecretKey)
        XCTAssertFalse(secrets.hasSecret(service: KeychainLocalAgentSecretStore.providerService, account: "openrouter"))
        try await engine.setProviderConfig(ProviderConfiguration(
            mode: .byoOpenRouter,
            modelId: "deepseek/deepseek-chat",
            openRouterBaseURL: mockOpenRouter.baseURL + "/api/v1",
            unrestrictedLocalExecution: true
        ))
        try await engine.setFolderGrants([
            FolderGrant(path: workDir.path, mode: .readWrite),
            FolderGrant(path: roDir.path, mode: .readOnly),
        ])
        _ = try await engine.setInternetPermission(.off)

        // 3. Execute real folder task!
        let job = try await engine.runLocalFolderTask(prompt: "Summarize ledger.txt into report.md", folderPath: workDir.path)
        XCTAssertEqual(job.status, "completed", "transcript=\(job.transcript)")
        XCTAssertTrue(job.result.contains("report.md"), "result=\(job.result) transcript=\(job.transcript)")
        let reportURL = workDir.appendingPathComponent("report.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: reportURL.path), "report.md missing! transcript=\(job.transcript)")
        if FileManager.default.fileExists(atPath: reportURL.path) {
            XCTAssertEqual(try String(contentsOf: reportURL, encoding: .utf8), "# Ledger Report\nTotal: 42\n")
        }

        // Verify kernel-enforced read-only folder could NOT be written even via bash!
        XCTAssertFalse(FileManager.default.fileExists(atPath: roDir.appendingPathComponent("pwned.txt").path))

        // Verify bash tool saw NET_BLOCKED (kernel denied external socket while loopback gateway succeeded!).
        XCTAssertFalse(mockOpenRouter.requests.contains { String(decoding: $0.body, as: UTF8.self).contains(fakeSecretKey) })
        let secondReqBody = String(decoding: try XCTUnwrap(mockOpenRouter.requests.dropFirst().first).body, as: UTF8.self)
        XCTAssertTrue(secondReqBody.contains("NET_BLOCKED"), "Expected kernel network-off denial in bash output, got: \(secondReqBody.prefix(1200))")
        XCTAssertFalse(secondReqBody.contains("EXTERNAL_REACHED"), "External socket must be blocked by kernel when internet is OFF!")

        // Verify secret never leaked into logs or transcripts.
        let logs = try engine.db.recentLogs(limit: 100)
        XCTAssertFalse(logs.contains(where: { $0.message.contains(fakeSecretKey) }))
        XCTAssertFalse(job.transcript.contains(fakeSecretKey))
        try await client.grantRouter(owner: owner, origin: origin, agent: agent, revision: 2, token: nil)
        do {
            try await client.grantRouter(owner: owner, origin: origin, agent: agent, revision: 1, token: fakeSecretKey)
            XCTFail("Stale grant accepted")
        } catch {}
        do {
            try await client.grantRouter(owner: owner, origin: "https://other.test", agent: agent, revision: 3, token: fakeSecretKey)
            XCTFail("Wrong server accepted")
        } catch {}
        let count = mockOpenRouter.requests.count
        let denied = try await engine.runLocalFolderTask(prompt: "Blocked after removal", folderPath: workDir.path)
        XCTAssertEqual(denied.status, "queued")
        XCTAssertEqual(mockOpenRouter.requests.count, count)
        await engine.shutdown()
    }

    // MARK: WP1 — Managed Tinfoil Relay Seam (Aligned with ai-service-v1.md)

    func testManagedTinfoilAuthenticatedStreamingRoundTrip() async throws {
        try await exerciseAuthenticatedTurn(capped: false)
    }

    func testManagedTurnLimitStopsBeforeSecondPOST() async throws {
        try await exerciseAuthenticatedTurn(capped: true)
    }

    private func exerciseAuthenticatedTurn(capped: Bool) async throws {
        let root = try makeTempDir("managed-round-trip")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("host-private")
        let runtime = try XCTUnwrap(PiDurablePaths.locateDefault(hostPrivateRoot: host))
        let fixture = runtime.workerScript.deletingLastPathComponent().appendingPathComponent("test/local-transport.mjs")
        let node = runtime.nodeExecutable
        let relay = try LocalHTTPTestServer { req in
            if req.method == "GET" {
                return .init(status: 200, contentType: "application/octet-stream", body: Data([1]),
                             routerHost: "router-0.tinfoil.sh")
            }
            XCTAssertNil(req.body.range(of: Data("transport-canary".utf8)))
            guard let key = req.headers["ehbp-encapsulated-key"] else { return .json(400, [:]) }
            let peer = Process()
            peer.executableURL = node
            peer.arguments = [fixture.path, key, capped ? "cap" : "normal"]
            let input = Pipe(), output = Pipe()
            peer.standardInput = input
            peer.standardOutput = output
            do {
                try peer.run()
                try input.fileHandleForWriting.write(contentsOf: req.body)
                try input.fileHandleForWriting.close()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                peer.waitUntilExit()
                guard peer.terminationStatus == 0, data.count > 32 else { return .json(500, [:]) }
                return .init(status: 200, contentType: "text/event-stream", body: Data(data.dropFirst(32)),
                             responseNonce: data.prefix(32).map { String(format: "%02x", $0) }.joined())
            } catch {
                XCTFail(error.localizedDescription)
                return .json(500, [:])
            }
        }
        let paths = PiDurablePaths(nodeExecutable: node, workerScript: fixture, hostPrivateRoot: host, runtimeDirectory: runtime.runtimeDirectory)
        let engine = try LocalAgentHostEngine(privateRoot: host, secretStore: InMemorySecretStore(), piPaths: paths)
        var config = ProviderConfiguration(
            mode: .managedTinfoil, modelId: "fixture-alternate-model", tinfoilRelayOrigin: relay.baseURL,
            tinfoilGrantId: UUID().uuidString.lowercased()
        )
        config.managedCallLimit = capped ? 1 : 12
        config.spendingUntil = Date().addingTimeInterval(3600)
        try await engine.setProviderConfig(config)
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try "canary-note".write(to: work.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let home = try AgentHome(root.appendingPathComponent("home").path)
        try home.prepare(new: true)
        try installHomeFixture(home)
        await engine.useHome(home)
        let job = try await engine.runLocalFolderTask(prompt: "transport-canary", folderPath: work.path)
        let snapshot = try await engine.runtimeDiagnostics()
        XCTAssertEqual(relay.requests.filter { $0.method == "POST" }.count, 1)
        XCTAssertFalse(snapshot.text.contains("notes.txt"))
        XCTAssertFalse(snapshot.text.contains("canary"))
        if capped {
            XCTAssertEqual(job.status, "failed")
            XCTAssertEqual(job.errorCode, "call_limit")
            XCTAssertTrue(job.result.contains("Model calls 1/1"), job.result)
            XCTAssertTrue(job.result.contains("Next step"), job.result)
            XCTAssertFalse(job.result.contains("canary"))
            XCTAssertFalse(job.result.contains("notes.txt"))
            XCTAssertTrue(snapshot.text.contains("tool requests 1"))
            XCTAssertTrue(snapshot.text.contains("limit was reached"))
        } else {
            XCTAssertNil(job.errorCode)
            XCTAssertTrue(job.result.contains("Authenticated reply"), job.result)
            XCTAssertTrue(snapshot.text.contains("Model calls 1/12"))
        }
        let post = try XCTUnwrap(relay.requests.first { $0.method == "POST" })
        XCTAssertEqual(post.headers["x-tinfoil-model"], "fixture-alternate-model")
        XCTAssertNil(post.headers["x-tinfoil-max-output-tokens"])
        let effects = try engine.db.listSideEffects(status: "completed")
        XCTAssertEqual(effects.count, 1)
        XCTAssertEqual(effects.first?.digest, SHA256Hex.of(post.body))
        XCTAssertEqual(effects.first?.id, post.headers["x-ambulando-call-id"])
        await engine.shutdown()
    }

    func testIdleExpirySurvivesManagedTransportCancellation() async throws {
        let root = try makeTempDir("managed-idle")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("private")
        let runtime = try XCTUnwrap(PiDurablePaths.locateDefault(hostPrivateRoot: host))
        let fixture = root.appendingPathComponent("idle.mjs")
        try """
        console.log(JSON.stringify({t:'hello'}));
        process.stdin.once('data', () => {
            console.log(JSON.stringify({t:'managed_error', reason:'cancelled'}));
            console.log(JSON.stringify({t:'result', result:{status:'failed', reason:'worker_idle_timeout'}}));
            process.stdin.destroy();
        });
        """.write(to: fixture, atomically: true, encoding: .utf8)
        let paths = PiDurablePaths(nodeExecutable: runtime.nodeExecutable, workerScript: fixture, hostPrivateRoot: host, runtimeDirectory: runtime.runtimeDirectory)
        let engine = try LocalAgentHostEngine(privateRoot: host, secretStore: InMemorySecretStore(), piPaths: paths)
        var authorized = ProviderConfiguration(
            mode: .managedTinfoil, modelId: "fixture", tinfoilRelayOrigin: "http://127.0.0.1:1",
            tinfoilGrantId: UUID().uuidString.lowercased()
        )
        authorized.spendingUntil = Date().addingTimeInterval(3600)
        try await engine.setProviderConfig(authorized)
        let job = try await engine.runLocalFolderTask(prompt: "idle", folderPath: root.path)
        XCTAssertEqual(job.status, "failed")
        XCTAssertEqual(job.errorCode, "worker_idle_timeout")
        XCTAssertTrue(job.result.contains("30 minutes"), job.result)
        let snapshot = try await engine.runtimeDiagnostics()
        XCTAssertTrue(snapshot.text.contains("worker idle timeout"), snapshot.text)
        await engine.shutdown()
    }

    func testManagedHTTPFailureSurvivesSDKWrapperWithoutRelayText() async throws {
        let root = try makeTempDir("managed-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = root.appendingPathComponent("private")
        let runtime = try XCTUnwrap(PiDurablePaths.locateDefault(hostPrivateRoot: host))
        let fixture = runtime.workerScript.deletingLastPathComponent().appendingPathComponent("test/local-transport.mjs")
        let relay = try LocalHTTPTestServer { req in
            if req.method == "GET" {
                return .init(status: 200, contentType: "application/octet-stream", body: Data([1]),
                             routerHost: "router-0.tinfoil.sh")
            }
            return .json(402, ["error": "insufficient_credit", "message": "FAKE-SECRET /Users/private"])
        }
        let paths = PiDurablePaths(nodeExecutable: runtime.nodeExecutable, workerScript: fixture, hostPrivateRoot: host, runtimeDirectory: runtime.runtimeDirectory)
        let engine = try LocalAgentHostEngine(privateRoot: host, secretStore: InMemorySecretStore(), piPaths: paths)
        var authorized = ProviderConfiguration(
            mode: .managedTinfoil, modelId: "fixture-alternate-model", tinfoilRelayOrigin: relay.baseURL,
            tinfoilGrantId: UUID().uuidString.lowercased()
        )
        authorized.spendingUntil = Date().addingTimeInterval(3600)
        try await engine.setProviderConfig(authorized)
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let job = try await engine.runLocalFolderTask(prompt: "test-private-prompt", folderPath: work.path)
        XCTAssertEqual(job.status, "failed")
        XCTAssertEqual(job.errorCode, "insufficient_credit")
        XCTAssertEqual(relay.requests.filter { $0.method == "POST" }.count, 1)
        let snapshot = try await engine.runtimeDiagnostics()
        for text in [job.result, snapshot.text] {
            XCTAssertTrue(text.contains("Model calls 1/256, reported tokens unknown, tool requests 0, retries 0."), text)
            XCTAssertTrue(text.contains("HTTP 402"))
            XCTAssertTrue(text.contains("insufficient credit"))
            XCTAssertFalse(text.contains("FAKE-SECRET"))
            XCTAssertFalse(text.contains("test-private-prompt"))
        }
        await engine.shutdown()
    }

    func testManagedTinfoilRelayHeadersSigningAndInsufficientCreditHandling() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AMBULANDO_TEST_PUBLIC_ATTESTATION"] == "1")
        try await exerciseManagedRelay(publicAttestation: true)
    }

    func testManagedTinfoilRejectsInvalidAttestationBeforeDispatch() async throws {
        try await exerciseManagedRelay(publicAttestation: false)
    }

    private func exerciseManagedRelay(publicAttestation: Bool) async throws {
        let root = try makeTempDir("wp1-tinfoil-seam")
        defer { try? FileManager.default.removeItem(at: root) }
        let grantId = UUID().uuidString.lowercased()

        let mockRelay = try LocalHTTPTestServer { req in
            let auth = req.headers["authorization"] ?? ""
            let event = Data(base64Encoded: String(auth.dropFirst(6))).flatMap { try? JSONDecoder().decode(NostrEvent.self, from: $0) }
            XCTAssertTrue(auth.hasPrefix("Nostr "))
            XCTAssertTrue(event?.tags.contains(["method", req.method]) == true)
            if req.method == "GET" {
                XCTAssertNil(req.headers["x-ambulando-grant-id"])
                XCTAssertTrue(req.body.isEmpty)
                XCTAssertFalse(event?.tags.contains(where: { $0.first == "payload" }) ?? true)
                guard publicAttestation, req.pathAndQuery.hasPrefix("/v1/relay/router-attestation?nonce="),
                      let url = URL(string: "https://atc.tinfoil.sh" + req.pathAndQuery.dropFirst("/v1/relay".count)),
                      let (data, response) = try? await URLSession.shared.data(from: url),
                      let http = response as? HTTPURLResponse else { return .json(200, [:]) }
                return .init(status: http.statusCode, contentType: "application/octet-stream", body: data,
                             routerHost: http.value(forHTTPHeaderField: "Tinfoil-Router-Host"))
            }
            XCTAssertTrue(publicAttestation)
            XCTAssertTrue(event?.tags.contains(["payload", SHA256Hex.of(req.body)]) == true)
            XCTAssertNotNil(req.headers["ehbp-encapsulated-key"])
            XCTAssertNotNil(req.headers["x-tinfoil-enclave-url"])
            XCTAssertNil(req.body.range(of: Data("Hello managed Tinfoil".utf8)))
            XCTAssertEqual(req.pathAndQuery, "/v1/relay/v1/chat/completions")
            XCTAssertTrue(req.headers["authorization"]?.hasPrefix("Nostr ") == true)
            XCTAssertEqual(req.headers["x-ambulando-grant-id"], grantId)
            XCTAssertEqual(req.headers["x-tinfoil-model"], "llama3-3-70b")
            XCTAssertTrue(isLowercaseUUID(req.headers["x-ambulando-call-id"] ?? ""))
            return .json(402, [
                "error": "insufficient_credit",
                "message": "Balance below USD 0.21 minimum.",
                "available": ["pico_usd": "100000000000", "display": "USD 0.10"],
                "topup_options_usd_cents": [2500, 5000],
            ])
        }

        let secrets = InMemorySecretStore()
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host-private"), secretStore: secrets)
        var authorized = ProviderConfiguration(
            mode: .managedTinfoil,
            modelId: "llama3-3-70b",
            tinfoilRelayOrigin: mockRelay.baseURL,
            tinfoilGrantId: grantId
        )
        authorized.spendingUntil = Date().addingTimeInterval(3600)
        try await engine.setProviderConfig(authorized)

        let job = try await engine.runLocalFolderTask(prompt: "Hello managed Tinfoil", folderPath: workDir.path)
        XCTAssertTrue(mockRelay.requests.contains { $0.method == "GET" })
        if !publicAttestation {
            XCTAssertTrue(mockRelay.requests.allSatisfy { $0.method == "GET" })
            XCTAssertEqual(job.errorCode, "managed_attestation_failed")
            XCTAssertEqual(job.status, "failed")
            XCTAssertTrue(job.result.contains("attestation"))
            XCTAssertTrue(job.result.contains("verification"))
            let snapshot = try await engine.runtimeDiagnostics()
            XCTAssertTrue(snapshot.text.contains("attestation · verification"))
            XCTAssertFalse(snapshot.text.contains("Hello managed Tinfoil"))
            await engine.shutdown()
            return
        }
        XCTAssertEqual(job.errorCode, "insufficient_credit", "job=\(job.status) result=\(job.result)")
        let effects = try engine.db.listSideEffects(status: "rejected")
        XCTAssertEqual(effects.count, 1)
        if let first = effects.first {
            XCTAssertTrue(first.result.contains("insufficient_credit"))
        }
        XCTAssertEqual(mockRelay.requests.filter { $0.method == "POST" }.count, 1)
        await engine.shutdown()
    }

    // MARK: WP1 — Authenticated Host Control IPC (WP6 Seam)

    /// Exercise the real CLI against a loopback Responses fixture. No account or hosted model required.
    func testInstalledCodexShellWithLoopbackModel() async throws {
        guard let binary = ProcessInfo.processInfo.environment["AMBULANDO_TEST_CODEX_LOOPBACK"] else {
            throw XCTSkip("Set AMBULANDO_TEST_CODEX_LOOPBACK to the Codex executable")
        }
        let root = try makeTempDir("codex-loopback")
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        let state = root.appendingPathComponent("state")
        let host = root.appendingPathComponent("private")
        for dir in [work, state, host] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let fixture = try LocalHTTPTestServer { request in
            guard request.pathAndQuery.hasSuffix("/responses") else { return .json(404, [:]) }
            let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
            let tools = (body?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            let done = ((body?["input"] as? [[String: Any]]) ?? []).contains { $0["type"] as? String == "function_call_output" }
            let unified = tools.contains("exec_command")
            let item: [String: Any] = done
                ? ["type": "message", "id": "msg_1", "role": "assistant", "content": [["type": "output_text", "text": "finished"]]]
                : ["type": "function_call", "name": unified ? "exec_command" : "shell_command", "call_id": "call_1",
                   "arguments": unified ? #"{"cmd":"pwd > proof.txt","login":false}"# : #"{"command":"pwd > proof.txt","login":false}"#]
            return .sse([
                ["type": "response.created", "response": ["id": done ? "resp_2" : "resp_1"]],
                ["type": "response.output_item.done", "item": item],
                ["type": "response.completed", "response": ["id": done ? "resp_2" : "resp_1"]]
            ])
        }
        let launcher = root.appendingPathComponent("fixture.sh")
        try """
        #!/bin/sh
        export HOME="\(state.path)" CODEX_HOME="\(state.path)"
        exec "\(binary)" -c 'model_provider="localfixture"' -c 'model_providers.localfixture={name="Fixture",base_url="\(fixture.baseURL)/v1",wire_api="responses"}' -c 'model="gpt-5.4"' "$@"
        """.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let db = try LocalAgentDatabase(path: host.appendingPathComponent("test.sqlite").path)
        let adapter = CLISDKAdapter(db: db, hostPrivateRoot: host, startupTimeout: .seconds(15))
        let output = try await adapter.run(jobId: "test", kind: .codex, executableOverride: launcher.path,
            prompt: "Run pwd", workDir: work.path, readOnlyFolders: [])
        XCTAssertEqual(output.text, "finished")
        XCTAssertEqual(try String(contentsOf: work.appendingPathComponent("proof.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), canonicalFilesystemPath(work.path))
    }

    func testBoundedRuntimeDiagnosticsAndSanitizedRelayFailure() async throws {
        let root = try makeTempDir("runtime-diagnostics")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore())
        let server = try HostControlServer(engine: engine, descriptorURL: root.appendingPathComponent("endpoint.json"))
        let descriptor = try await server.start()
        defer { server.stop() }
        let client = LocalAgentHostClient(descriptor: descriptor)
        let url = URL(string: "http://127.0.0.1:\(descriptor.port)/v1/runtime-diagnostics")!
        let (_, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)

        let sensitive = "FAKE-SECRET /Users/private agent@example.com"
        let job = try engine.db.createLocalJob(prompt: sensitive)
        _ = try engine.db.finishJobAndEnqueueReply(jobId: job, status: "failed", result: sensitive,
            bindingId: "binding", targetKind: "chat", channelId: nil, threadId: nil, taskId: nil,
            originNotificationId: nil, replyBody: sensitive, errorCode: "insufficient_credit")
        XCTAssertEqual(try engine.db.getJob(job)?.errorCode, "insufficient_credit")
        engine.db.log("error", category: "runtime.v1", sensitive)
        XCTAssertTrue(try engine.db.runtimeEntries().isEmpty)
        for _ in 0..<20 { engine.db.recordRuntime(.init(stage: .inference, reason: .insufficient_credit, http: 402)) }
        engine.db.log("error", category: "execution", sensitive)
        let diagnostics = try await client.runtimeDiagnostics()
        let row = try XCTUnwrap(diagnostics[0])
        XCTAssertEqual(row.events.count, 12)
        XCTAssertTrue(row.text.contains("HTTP 402 · insufficient credit"))
        XCTAssertFalse(row.text.contains("FAKE-SECRET"))
        XCTAssertFalse(row.text.contains(job))
        XCTAssertFalse(row.text.contains(descriptor.token))
        XCTAssertEqual(RuntimeEvent.relay(sensitive), .http)
        XCTAssertEqual(RuntimeEvent.transport(URLError(.timedOut)), .timeout)
        XCTAssertEqual(RuntimeEvent.transport(URLError(.serverCertificateUntrusted)), .tls)
        await engine.shutdown()
    }

    func testAuthenticatedHostControlIPCRejectsUnauthorizedAndControlsLifecycle() async throws {
        let root = try makeTempDir("wp1-ipc")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        await engine.boot(installSystemObservers: false, sweepOrphans: false)

        let descriptorURL = root.appendingPathComponent("control-endpoint.json")
        let server = try HostControlServer(engine: engine, descriptorURL: descriptorURL)
        let descriptor = try await server.start()
        defer { server.stop() }

        // Unauthenticated request must return 401.
        let unauthURL = URL(string: "http://127.0.0.1:\(descriptor.port)/v1/health")!
        let (_, unauthResp) = try await URLSession.shared.data(from: unauthURL)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // Authenticated client reads health, toggles internet 24h -> revoke, stops -> starts.
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptorURL))
        let h1 = try await client.health()
        XCTAssertTrue(h1.ok)
        XCTAssertEqual(h1.desiredState, .enabled)

        let g24 = try await client.setInternet(.hours24)
        XCTAssertTrue(g24.isCurrentlyAllowed())
        let revoked = try await client.revokeInternet()
        XCTAssertFalse(revoked.isCurrentlyAllowed())

        let stopped = try await client.stop()
        XCTAssertEqual(stopped.desiredState, .stopped)
        let started = try await client.start()
        XCTAssertEqual(started.desiredState, .enabled)

        await engine.shutdown()
    }

    func testHostControlStateSnapshotCarriesGrantsProviderAndKeyStatusWithoutSecrets() async throws {
        let root = try makeTempDir("wp6-state")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let descriptorURL = root.appendingPathComponent("control-endpoint.json")
        let server = try HostControlServer(engine: engine, descriptorURL: descriptorURL)
        _ = try await server.start()
        defer { server.stop() }
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptorURL))

        let folder = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await client.setFolders([FolderGrant(path: folder.path, mode: .readWrite)])
        _ = try await client.setInternet(.days7)
        try await client.setProvider(ProviderConfiguration(mode: .byoOpenRouter, modelId: "example/model"))
        try await engine.setOpenRouterAPIKey("sk-or-v1-secret-value-1234567890")

        var state = try await client.state()
        XCTAssertEqual(state.folders.count, 1)
        XCTAssertEqual(state.folders.first?.canonicalPath, canonicalFilesystemPath(folder.path))
        XCTAssertEqual(state.internet.mode, .days7)
        XCTAssertTrue(state.health.internetAllowed)
        XCTAssertFalse(state.provider.unrestrictedLocalExecution)
        try await client.setUnrestrictedAccess(true)
        state = try await client.state()
        XCTAssertTrue(state.provider.unrestrictedLocalExecution)
        try await client.setUnrestrictedAccess(false)
        state = try await client.state()
        XCTAssertFalse(state.provider.unrestrictedLocalExecution)
        XCTAssertEqual(state.provider.modelId, "example/model")
        XCTAssertTrue(state.openRouterKeyStored)
        XCTAssertTrue(state.bindings.isEmpty)
        let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret-value"), "state must never carry the provider key")

        try await client.clearOpenRouterKey()
        state = try await client.state()
        XCTAssertFalse(state.openRouterKeyStored)

        // Enrolling against an unreachable origin reports the real failure instead of recording a binding.
        do {
            _ = try await client.enroll(origin: "http://127.0.0.1:1", workspaceId: UUID().uuidString.lowercased(),
                                        appNpub: engine.identity.npub, trustedAuthors: [])
            XCTFail("enrolment against an unreachable origin must fail")
        } catch {}
        state = try await client.state()
        XCTAssertTrue(state.bindings.isEmpty)
        await engine.shutdown()
    }

    // MARK: WP2 — End-to-End Signed Chat Intake, Persist-Before-Ack Dedupe, Outbox & Crash Reconciliation

    func testWP2SignedChatIntakeDedupeAndOutboxReconciliation() async throws {
        let root = try makeTempDir("wp2-intake")
        defer { try? FileManager.default.removeItem(at: root) }

        let workspaceId = UUID().uuidString.lowercased()
        let channelId = UUID().uuidString.lowercased()
        let threadId = UUID().uuidString.lowercased()
        let subId = UUID().uuidString.lowercased()
        let notifGood = UUID().uuidString.lowercased()
        let notifTampered = UUID().uuidString.lowercased()
        let notifRevoked = UUID().uuidString.lowercased()
        let appNpub = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

        // Synthetic Android human sender keypair.
        var authorBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &authorBytes)
        let authorScalar = Data(authorBytes)
        let authorKey = try P256K.Schnorr.PrivateKey(dataRepresentation: authorScalar)
        let authorNpub = NostrKeys.npub(publicKeyHex: Data(authorKey.xonly.bytes).hexString)!

        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host"), secretStore: secrets)
        let agentNpub = engine.identity.npub

        let goodMessageData = try JSONSerialization.data(withJSONObject: try makeSignedChatMessage(
            authorScalar: authorScalar,
            workspaceId: workspaceId,
            channelId: channelId,
            threadId: threadId,
            body: "@[MacAgent](mention:agent:\(agentNpub)) Please check status.",
            mentionedAgentNpub: agentNpub
        ))
        let tamperedMessageData = try JSONSerialization.data(withJSONObject: try makeSignedChatMessage(
            authorScalar: authorScalar,
            workspaceId: workspaceId,
            channelId: channelId,
            threadId: threadId,
            body: "@[MacAgent](mention:agent:\(agentNpub)) Safe request.",
            mentionedAgentNpub: agentNpub,
            tamperBodyAfterSign: "@[MacAgent](mention:agent:\(agentNpub)) TAMPERED BODY"
        ))

        // Thread-safe mock NStack server state.
        final class MockNStackState: @unchecked Sendable {
            private let lock = NSLock()
            private var acks: [(id: String, outcome: String)] = []
            private var sentReplyBodies: [(threadId: String, body: String, clientReqId: String, raw: Data)] = []
            private var failFirstReplyAfterPersist = true

            func recordAck(id: String, outcome: String) {
                lock.lock(); defer { lock.unlock() }
                acks.append((id: id, outcome: outcome))
            }
            func allAcks() -> [(id: String, outcome: String)] {
                lock.lock(); defer { lock.unlock() }
                return acks
            }
            func recordReply(threadId: String, body: String, clientReqId: String, raw: Data) -> Bool {
                lock.lock(); defer { lock.unlock() }
                sentReplyBodies.append((threadId: threadId, body: body, clientReqId: clientReqId, raw: raw))
                let drop = failFirstReplyAfterPersist
                failFirstReplyAfterPersist = false
                return drop
            }
            func allReplies() -> [(threadId: String, body: String, clientReqId: String, raw: Data)] {
                lock.lock(); defer { lock.unlock() }
                return sentReplyBodies
            }
        }
        let state = MockNStackState()

        let mockNStack = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/me") {
                return .json(200, ["actor": ["npub": agentNpub], "membership": ["role": "member"]])
            }
            if path.hasSuffix("/agent-notifications/access-profile") {
                return .json(200, ["actor_npub": agentNpub, "profile": "notification_only"])
            }
            if path.hasSuffix("/agent-notifications/subscriptions"), req.method == "POST" {
                return .json(201, towerSubscription(id: subId, consumerId: (try? JSONSerialization.jsonObject(with: req.body) as? [String: Any])?["consumer_id"] as? String ?? "", recipient: agentNpub, cursor: "cur-0", created: true))
            }
            if path.hasSuffix("/agent-notifications"), req.method == "GET" {
                return .json(200, [
                    "notifications": [
                        ["id": notifGood, "seq": 1, "kind": "chat_mention", "state": "active"],
                        ["id": notifTampered, "seq": 2, "kind": "chat_mention", "state": "active"],
                        ["id": notifRevoked, "seq": 3, "kind": "chat_mention", "state": "revoked"],
                    ],
                    "subscription_id": subId, "next_cursor": "cur-3",
                    "has_more": false,
                ])
            }
            if path.hasSuffix("/agent-notifications/\(notifGood)/context") {
                let goodMsg = (try? JSONSerialization.jsonObject(with: goodMessageData)) ?? [:]
                return .json(200, towerMessageContext(id: notifGood, kind: "chat_mention", channel: ["id": channelId, "workspace_id": workspaceId, "kind": "channel"], message: goodMsg))
            }
            if path.hasSuffix("/agent-notifications/\(notifTampered)/context") {
                let tamperedMsg = (try? JSONSerialization.jsonObject(with: tamperedMessageData)) ?? [:]
                return .json(200, towerMessageContext(id: notifTampered, kind: "chat_mention", channel: ["id": channelId, "workspace_id": workspaceId, "kind": "channel"], message: tamperedMsg))
            }
            if path.contains("/agent-notifications/"), path.hasSuffix("/ack"), req.method == "POST" {
                let parts = path.split(separator: "/")
                let nId = String(parts[parts.count - 2])
                let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
                state.recordAck(id: nId, outcome: obj?["outcome"] as? String ?? "")
                return .json(200, ["ok": true])
            }
            if path.hasSuffix("/channels/\(channelId)/messages"), req.method == "POST" {
                let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
                var stored = obj
                stored["created_by_actor_npub"] = agentNpub
                let rawStored = (try? JSONSerialization.data(withJSONObject: stored)) ?? Data("{}".utf8)
                let drop = state.recordReply(
                    threadId: obj["thread_id"] as? String ?? "",
                    body: obj["body"] as? String ?? "",
                    clientReqId: obj["client_request_id"] as? String ?? "",
                    raw: rawStored
                )
                if drop {
                    return .json(502, ["error": "simulated_connection_drop_after_commit"])
                }
                return .json(201, ["message": stored])
            }
            if path.hasSuffix("/channels/\(channelId)/messages"), req.method == "GET" {
                let replies = state.allReplies().compactMap { try? JSONSerialization.jsonObject(with: $0.raw) }
                return .json(200, ["messages": replies, "next_cursor": NSNull()])
            }
            return .json(404, ["error": "not_found", "path": path])
        }

        // Mock OpenRouter for the admitted chat job.
        let mockLLM = try LocalHTTPTestServer { _ in
            .sse([
                ["id": "c1", "object": "chat.completion.chunk", "model": "deepseek/deepseek-chat", "choices": [["index": 0, "delta": ["role": "assistant", "content": "Status is green from Mac Pi Durable!"], "finish_reason": NSNull()]]],
                ["id": "c1", "object": "chat.completion.chunk", "model": "deepseek/deepseek-chat", "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]],
            ])
        }

        try await engine.setOpenRouterAPIKey("sk-or-v1-wp2-test-key-123456")
        try await engine.setProviderConfig(ProviderConfiguration(
            mode: .byoOpenRouter,
            modelId: "deepseek/deepseek-chat",
            openRouterBaseURL: mockLLM.baseURL + "/api/v1"
        ))

        // 1. Enroll agent against mock NStack.
        let binding = try await engine.enrollWorkspace(WorkspaceEnrollmentBinding(
            origin: mockNStack.baseURL,
            workspaceId: workspaceId,
            appNpub: appNpub,
            agentNpub: agentNpub,
            trustedAuthors: [authorNpub]
        ))
        XCTAssertEqual(binding.subscriptionId, subId)

        // 2. Run first cycle: admits ONLY notifGood, suppresses tampered + revoked, executes job, attempts reply (simulated 502 after commit -> uncertain).
        do {
            _ = try await engine.runSingleCycle()
            XCTFail("The simulated post-commit drop must be reported.")
        } catch LocalAgentError.httpError(502, "simulated_connection_drop_after_commit", _) {}

        let jobsAfterFirst = try engine.db.listJobs(limit: 20)
        XCTAssertEqual(jobsAfterFirst.count, 1, "Only the cryptographically verified notification may create a job.")
        XCTAssertEqual(jobsAfterFirst[0].status, "completed")
        XCTAssertEqual(try engine.db.countOutbox(status: "uncertain"), 1)

        // Verify ack outcomes: good=handled, tampered=suppressed, revoked=suppressed.
        let acks = state.allAcks()
        XCTAssertTrue(acks.contains(where: { $0.id == notifGood && $0.outcome == "handled" }))
        XCTAssertTrue(acks.contains(where: { $0.id == notifTampered && $0.outcome == "suppressed" }))
        XCTAssertTrue(acks.contains(where: { $0.id == notifRevoked && $0.outcome == "suppressed" }))

        // 3. Duplicate redelivery of the exact same notification page MUST NOT create a second job,
        //    AND uncertain outbox MUST reconcile to `sent` WITHOUT posting a duplicate reply!
        _ = try await engine.pollAndAdmit(binding: binding)
        XCTAssertEqual(try engine.db.listJobs(limit: 20).count, 1, "Redelivery must dedupe and never create a duplicate job.")

        _ = try await engine.reconcileAndFlushOutbox()
        XCTAssertEqual(try engine.db.countOutbox(status: "uncertain"), 0)
        XCTAssertEqual(try engine.db.countOutbox(status: "sent"), 1)
        let finalReplies = state.allReplies()
        XCTAssertEqual(finalReplies.count, 1, "Reconciled reply must NOT be sent twice!")
        XCTAssertEqual(finalReplies[0].threadId, threadId)
        XCTAssertEqual(finalReplies[0].body, "Status is green from Mac Pi Durable!")

        await engine.shutdown()
    }

    // MARK: WP2 — Cursor Gap & Live Discovery Verification

    func testWP2CursorGapRecordedWithoutSilentReset() async throws {
        let root = try makeTempDir("wp2-gap")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceId = UUID().uuidString.lowercased()
        let subId = UUID().uuidString.lowercased()
        let appNpub = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

        let mockNStack = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if path.hasSuffix("/agent-notifications") {
                return .json(409, [
                    "code": "cursor_gap",
                    "message": "Retention removed older rows",
                    "recovery_cursor": "cur-999",
                ])
            }
            return .json(404, ["error": "not_found"])
        }

        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let binding = WorkspaceEnrollmentBinding(
            origin: mockNStack.baseURL,
            workspaceId: workspaceId,
            appNpub: appNpub,
            agentNpub: engine.identity.npub,
            subscriptionId: subId,
            cursor: "cur-stale"
        )
        try engine.db.saveBinding(binding)

        do {
            _ = try await engine.pollAndAdmit(binding: binding)
            XCTFail("Expected cursorGap error")
        } catch LocalAgentError.cursorGap(let recovery, _) {
            XCTAssertEqual(recovery, "cur-999")
        }

        let saved = try engine.db.listBindings().first
        XCTAssertEqual(saved?.cursor, "cur-stale", "Must never silently reset cursor on gap.")
        XCTAssertEqual(saved?.cursorGap, "cur-999")
        await engine.shutdown()
    }

    // MARK: WP2 — Exact 2-Party DM Verification, Task Intake, Source-Gone/Revoked Handling, SSE & BYO CLI SDK

    func testWP2TwoPartyDMVerificationAndTaskCommentDeliveryAndReconciliation() async throws {
        let root = try makeTempDir("wp2-dm-task")
        defer { try? FileManager.default.removeItem(at: root) }

        let workspaceId = UUID().uuidString.lowercased()
        let dmChannelId = UUID().uuidString.lowercased()
        let taskChannelId = UUID().uuidString.lowercased()
        let taskId = UUID().uuidString.lowercased()
        let subId = UUID().uuidString.lowercased()
        let notifDM = UUID().uuidString.lowercased()
        let notifBadGroupDM = UUID().uuidString.lowercased()
        let notifTask = UUID().uuidString.lowercased()
        let notifGone = UUID().uuidString.lowercased()
        let notifRevokedAccess = UUID().uuidString.lowercased()
        let appNpub = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

        var authorBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &authorBytes)
        let authorScalar = Data(authorBytes)
        let authorKey = try P256K.Schnorr.PrivateKey(dataRepresentation: authorScalar)
        let authorNpub = NostrKeys.npub(publicKeyHex: Data(authorKey.xonly.bytes).hexString)!

        let secrets = InMemorySecretStore(usesFakeCLI: true)
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host"), secretStore: secrets)
        let agentNpub = engine.identity.npub

        let dmThreadId = UUID().uuidString.lowercased()
        let dmMsgData = try JSONSerialization.data(withJSONObject: try makeSignedChatMessage(
            authorScalar: authorScalar,
            workspaceId: workspaceId,
            channelId: dmChannelId,
            threadId: dmThreadId,
            body: "Direct message without @mention"
        ))
        let groupDmMsgData = try JSONSerialization.data(withJSONObject: try makeSignedChatMessage(
            authorScalar: authorScalar,
            workspaceId: workspaceId,
            channelId: dmChannelId,
            threadId: UUID().uuidString.lowercased(),
            body: "Unmentioned 3-party DM must be rejected"
        ))

        final class MockState: @unchecked Sendable {
            private let lock = NSLock()
            private var acks: [(id: String, outcome: String)] = []
            private var taskComments: [(body: String, deliveryId: String)] = []
            private var dropFirstTaskComment = true

            func ack(_ id: String, _ outcome: String) { lock.lock(); defer { lock.unlock() }; acks.append((id, outcome)) }
            func allAcks() -> [(id: String, outcome: String)] { lock.lock(); defer { lock.unlock() }; return acks }
            func postTaskComment(body: String, deliveryId: String) -> Bool {
                lock.lock(); defer { lock.unlock() }
                if dropFirstTaskComment {
                    // Simulate transport failure BEFORE server commits -> must retry with exact same client_record_id!
                    dropFirstTaskComment = false
                    return false
                }
                taskComments.append((body, deliveryId))
                return true
            }
            func allTaskComments() -> [(body: String, deliveryId: String)] { lock.lock(); defer { lock.unlock() }; return taskComments }
        }
        let state = MockState()

        let activity = FakeTowerActivities()
        let mockNStack = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if let response = activity.handle(req, path: path) { return response }
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/agent-notifications"), req.method == "GET" {
                return .json(200, [
                    "notifications": [
                        ["id": notifDM, "seq": 1, "kind": "direct_message", "state": "active"],
                        ["id": notifBadGroupDM, "seq": 2, "kind": "direct_message", "state": "active"],
                        ["id": notifTask, "seq": 3, "kind": "task_assigned", "state": "active"],
                        ["id": notifGone, "seq": 4, "kind": "chat_mention", "state": "active"],
                        ["id": notifRevokedAccess, "seq": 5, "kind": "chat_mention", "state": "active"],
                    ],
                    "next_cursor": "cur-5",
                    "has_more": false,
                ])
            }
            if path.hasSuffix("/agent-notifications/\(notifDM)/context") {
                return .json(200, towerMessageContext(id: notifDM, kind: "direct_message", channel: ["id": dmChannelId, "workspace_id": workspaceId, "kind": "dm", "participant_npubs": [agentNpub, authorNpub]],
                                                      message: (try? JSONSerialization.jsonObject(with: dmMsgData)) ?? [:]))
            }
            if path.hasSuffix("/agent-notifications/\(notifBadGroupDM)/context") {
                return .json(200, towerMessageContext(id: notifBadGroupDM, kind: "direct_message", channel: ["id": dmChannelId, "workspace_id": workspaceId, "kind": "dm", "participant_npubs": [agentNpub, authorNpub, appNpub]],
                                                      message: (try? JSONSerialization.jsonObject(with: groupDmMsgData)) ?? [:]))
            }
            if path.hasSuffix("/agent-notifications/\(notifTask)/context") {
                return .json(200, towerTaskContext(id: notifTask, author: authorNpub, channel: ["id": taskChannelId, "workspace_id": workspaceId, "kind": "channel"], task: [
                    "id": taskId,
                    "workspace_id": workspaceId,
                    "channel_id": taskChannelId,
                    "title": "Audit folder",
                    "description": "Count markdown files.",
                    "state": "ready",
                    "priority": NSNull(),
                    "assigned_to_npub": agentNpub,
                    "row_version": 1,
                ]))
            }
            if path.hasSuffix("/agent-notifications/\(notifGone)/context") {
                return .json(410, ["code": "source_gone", "message": "Message deleted"])
            }
            if path.hasSuffix("/agent-notifications/\(notifRevokedAccess)/context") {
                return .json(403, ["code": "access_revoked", "message": "Channel access removed"])
            }
            if path.contains("/agent-notifications/"), path.hasSuffix("/ack"), req.method == "POST" {
                let parts = path.split(separator: "/")
                let nId = String(parts[parts.count - 2])
                let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
                state.ack(nId, obj?["outcome"] as? String ?? "")
                return .json(200, ["ok": true])
            }
            if path.hasSuffix("/channels/\(dmChannelId)/messages"), req.method == "POST" {
                return .json(201, ["ok": true])
            }
            if path.hasSuffix("/tasks/\(taskId)/comments"), req.method == "POST" {
                let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
                let meta = obj?["metadata"] as? [String: Any]
                let ok = state.postTaskComment(body: obj?["body"] as? String ?? "", deliveryId: meta?["client_record_id"] as? String ?? "")
                return ok ? .json(201, ["ok": true]) : .json(503, ["error": "transient_drop_before_commit"])
            }
            if path.hasSuffix("/tasks/\(taskId)/comments"), req.method == "GET" {
                let rows = state.allTaskComments().map { ["created_by_actor_npub": agentNpub, "body": $0.body, "metadata": ["client_record_id": $0.deliveryId]] }
                return .json(200, ["comments": rows])
            }
            return .json(404, ["error": "not_found"])
        }

        // Account-free BYO CLI SDK fixture script (no OpenRouter key and no Ambulando billing account!).
        let fakeCLI = root.appendingPathComponent("fake-claude.sh")
        try """
            #!/bin/sh
            echo '{"type":"system","subtype":"init"}'
            echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"path":"/private/file"}}]}}'
            echo '{"type":"user","message":{"content":[{"type":"tool_result","content":"private data"}]}}'
            echo '{"type":"result","result":"BYO CLI completed task"}'
            """.write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)

        _ = try await engine.setInternetPermission(.hours24)
        try await engine.setProviderConfig(ProviderConfiguration(
            mode: .byoCLISDK,
            modelId: "claude-code-local",
            cliKind: .claudeCode,
            cliExecutablePath: fakeCLI.path
        ))
        let binding = WorkspaceEnrollmentBinding(
            origin: mockNStack.baseURL,
            workspaceId: workspaceId,
            appNpub: appNpub,
            agentNpub: agentNpub,
            subscriptionId: subId,
            trustedAuthors: [authorNpub],
            cursor: "cur-0"
        )
        try engine.db.saveBinding(binding)

        // Keep intake from launching jobs before this fixture explicitly executes them.
        try engine.db.setDesiredState(.stopped)
        // Admit page: 2-party DM + task admitted; 3-party DM suppressed; source_gone acked source_gone; access_revoked NOT acked.
        let admitted = try await engine.pollAndAdmit(binding: binding)
        XCTAssertEqual(admitted, 2)
        let acks = state.allAcks()
        XCTAssertTrue(acks.contains(where: { $0.id == notifDM && $0.outcome == "handled" }))
        XCTAssertTrue(acks.contains(where: { $0.id == notifTask && $0.outcome == "handled" }))
        XCTAssertTrue(acks.contains(where: { $0.id == notifBadGroupDM && $0.outcome == "suppressed" }))
        XCTAssertTrue(acks.contains(where: { $0.id == notifGone && $0.outcome == "source_gone" }))
        XCTAssertFalse(acks.contains(where: { $0.id == notifRevokedAccess }), "403 access_revoked must never be acked handled.")

        try engine.db.setDesiredState(.enabled)
        // Execute both jobs (DM + Task) via account-free BYO CLI adapter and flush/reconcile task comment after transient 503.
        let jobs = try engine.db.listJobs(limit: 10)
        XCTAssertEqual(jobs.count, 2)
        for job in jobs.reversed() {
            await engine.executeJob(job, explicitWorkDir: root.path)
            let finished = try XCTUnwrap(engine.db.getJob(job.id))
            XCTAssertEqual(finished.status, "completed", finished.result)
        }
        let updates = activity.allPuts()
        XCTAssertEqual(updates.compactMap { $0["body"] as? String }, ["Starting Claude Code…", "Thinking…", "Read file · started", "Tool · completed"])
        XCTAssertTrue(updates.allSatisfy { $0["thread_id"] as? String == dmThreadId && $0["channel_id"] as? String == dmChannelId })
        XCTAssertEqual(updates.last?["state"] as? String, "completed")
        XCTAssertFalse(String(describing: updates).contains("private"))
        // First flush: DM succeeds, task comment gets 503 -> marked uncertain.
        _ = try? await engine.reconcileAndFlushOutbox()
        XCTAssertEqual(try engine.db.countOutbox(status: "uncertain"), 1)
        let uncertainId = try engine.db.listOutbox(statuses: ["uncertain"]).first?.id

        // Second pass: reconciles uncertain task comment (absent on server -> re-queued -> sent with exact original client_record_id!).
        _ = try await engine.reconcileAndFlushOutbox()
        XCTAssertEqual(try engine.db.countOutbox(status: "uncertain"), 0)
        XCTAssertEqual(try engine.db.countOutbox(status: "sent"), 2)
        let comments = state.allTaskComments()
        XCTAssertEqual(comments.count, 1)
        let comment = try XCTUnwrap(comments.first)
        XCTAssertEqual(comment.deliveryId, uncertainId)
        XCTAssertEqual(comment.body, "BYO CLI completed task")
        await engine.shutdown()
    }
}

// MARK: - WP2 follow-up: Tower agent-activity v2 lifecycle per chat job

/// Tower-faithful fake of `agent-activities` (contract: tower docs/design/agent_activity_turn_contract.md):
/// greater sequence required, terminal is final, immutable turn/session, v2 lease epoch/sequence, single-use resume challenge.
private final class FakeTowerActivities: @unchecked Sendable {
    struct Snapshot { var state: String; var sequence: Int; var turnId: String; var sessionId: String; var epoch: Int; var leaseSequence: Int; var expired: Bool }
    private let lock = NSLock()
    private var rows: [String: Snapshot] = [:]
    private(set) var puts: [[String: Any]] = []
    private(set) var leaseCalls: [[String: Any]] = []
    var failPuts = 0
    var expireNextRenew = false
    private var challenge: String?

    func record(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "agent-activities"), i + 1 < parts.count else { return nil }
        return parts[i + 1]
    }

    func handle(_ req: LocalHTTPTestServer.RecordedRequest, path: String) -> LocalHTTPTestServer.HTTPResponse? {
        guard path.contains("/agent-activities/"), let id = record(path) else { return nil }
        let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        lock.lock(); defer { lock.unlock() }
        func snap(_ s: Snapshot) -> [String: Any] { ["state": s.state, "sequence": s.sequence, "lease_epoch": s.epoch, "lease_sequence": s.leaseSequence, "turn_id": s.turnId] }
        if req.method == "PUT" {
            puts.append(body)
            if failPuts > 0 { failPuts -= 1; return .json(503, ["error": "unavailable"]) }
            let seq = body["sequence"] as? Int ?? -1, state = body["state"] as? String ?? ""
            let turn = body["turn_id"] as? String ?? "", session = body["session_id"] as? String ?? ""
            if var cur = rows[id] {
                if cur.turnId != turn { return .json(409, ["code": "agent_activity_turn_identity_mismatch", "current": snap(cur)]) }
                if ["completed", "failed", "cancelled"].contains(cur.state) {
                    return cur.state == state && cur.sequence == seq ? .json(200, ["agent_activity": snap(cur), "idempotent": true]) : .json(409, ["code": "agent_activity_terminal", "current": snap(cur)])
                }
                if seq <= cur.sequence { return .json(409, ["code": "stale_agent_activity_sequence", "current": snap(cur)]) }
                cur.state = state; cur.sequence = seq; rows[id] = cur
                return .json(200, ["agent_activity": snap(cur)])
            }
            let created = Snapshot(state: state, sequence: seq, turnId: turn, sessionId: session, epoch: 1, leaseSequence: 0, expired: false)
            rows[id] = created
            return .json(201, ["agent_activity": snap(created)])
        }
        // POST .../lease
        leaseCalls.append(body)
        guard var cur = rows[id] else { return .json(404, ["code": "agent_activity_not_found"]) }
        if ["completed", "failed", "cancelled"].contains(cur.state) { return .json(409, ["code": "agent_activity_terminal", "current": snap(cur)]) }
        switch body["action"] as? String {
        case "renew":
            if expireNextRenew { expireNextRenew = false; cur.expired = true; rows[id] = cur; return .json(409, ["code": "agent_activity_lease_expired", "current": snap(cur)]) }
            if cur.expired { return .json(409, ["code": "agent_activity_lease_expired", "current": snap(cur)]) }
            guard body["lease_epoch"] as? Int == cur.epoch else { return .json(409, ["code": "stale_lease_epoch", "current": snap(cur)]) }
            let ls = body["lease_sequence"] as? Int ?? -1
            guard ls > cur.leaseSequence else { return .json(409, ["code": "stale_lease_sequence", "current": snap(cur)]) }
            cur.leaseSequence = ls; rows[id] = cur
            return .json(200, ["agent_activity": snap(cur)])
        case "resume_challenge":
            guard cur.expired else { return .json(409, ["code": "agent_activity_lease_live", "current": snap(cur)]) }
            let value = String(repeating: "ab", count: 32)
            challenge = value
            return .json(200, ["agent_activity": snap(cur), "challenge": ["value": value, "lease_epoch": cur.epoch, "next_lease_epoch": cur.epoch + 1]])
        case "resume":
            guard let c = challenge, body["challenge"] as? String == c, body["lease_epoch"] as? Int == cur.epoch + 1 else { return .json(409, ["code": "agent_activity_resume_challenge_invalid", "current": snap(cur)]) }
            challenge = nil
            cur.epoch += 1; cur.leaseSequence = 0; cur.expired = false; rows[id] = cur
            return .json(200, ["agent_activity": snap(cur)])
        default:
            return .json(400, ["code": "invalid"])
        }
    }

    func snapshot(_ id: String) -> Snapshot? { lock.lock(); defer { lock.unlock() }; return rows[id] }
    func allPuts() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return puts }
    func allLeaseCalls() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return leaseCalls }
    func setFailPuts(_ n: Int) { lock.lock(); failPuts = n; lock.unlock() }
    func setExpireNextRenew() { lock.lock(); expireNextRenew = true; lock.unlock() }
}

final class LocalAgentActivityTests: XCTestCase {
    private let appNpub = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

    /// Publisher + database against the fake Tower, without running jobs.
    private func unitRig(_ tower: FakeTowerActivities) throws -> (LocalAgentDatabase, AgentActivityPublisher, LocalHTTPTestServer, String, URL) {
        let root = try makeTempDir("activity-unit")
        let db = try LocalAgentDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())
        let server = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            return tower.handle(req, path: path) ?? .json(404, ["error": "not_found"])
        }
        let binding = WorkspaceEnrollmentBinding(origin: server.baseURL, workspaceId: UUID().uuidString.lowercased(), appNpub: appNpub, agentNpub: identity.npub)
        try db.saveBinding(binding)
        let publisher = AgentActivityPublisher(db: db, client: NStackAgentClient(identity: identity), agentNpub: identity.npub, heartbeatInterval: .milliseconds(50))
        let jobId = "notif:\(binding.id):\(UUID().uuidString.lowercased())"
        try db.ensureActivity(jobId: jobId, bindingId: binding.id, channelId: UUID().uuidString.lowercased(), threadId: UUID().uuidString.lowercased(),
                              triggerMessageId: UUID().uuidString.lowercased(), sessionId: try AgentActivityPublisher.sessionId(db: db))
        return (db, publisher, server, jobId, root)
    }

    func testOneLifecyclePerJobWithIncreasingSequenceStableIdentityAndTerminalFinality() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)
        await publisher.transition(jobId: jobId, to: .waiting)
        await publisher.transition(jobId: jobId, to: .working)
        await publisher.transition(jobId: jobId, to: .completed)
        await publisher.transition(jobId: jobId, to: .working) // after terminal: ignored
        let puts = tower.allPuts()
        XCTAssertEqual(puts.map { $0["state"] as? String }, ["working", "waiting", "working", "completed"])
        XCTAssertEqual(puts.map { $0["sequence"] as? Int }, [1, 2, 3, 4])
        XCTAssertEqual(Set(puts.compactMap { $0["turn_id"] as? String }), [jobId])
        XCTAssertEqual(Set(puts.compactMap { $0["session_id"] as? String }).count, 1)
        XCTAssertTrue(puts.allSatisfy { $0["contract"] as? String == "agent-activity/v2" && $0["visibility"] as? String == "user_visible" })
        let record = try XCTUnwrap(db.activity(jobId: jobId))
        XCTAssertEqual(record.status, "published")
        XCTAssertEqual(record.desiredState, .completed)
    }

    func testConcurrentActivityRecoverySendsPendingRevisionOnce() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        _ = try db.setActivityDesired(jobId: jobId, state: .working, summary: "Working")
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = await publisher.flushPending() } }
        }
        XCTAssertEqual(tower.allPuts().compactMap { $0["sequence"] as? Int }, [1])
        XCTAssertEqual(try db.activity(jobId: jobId)?.status, "published")
    }

    func testHeartbeatsRenewTheLeaseWhileWorkingAndStopAtTerminal() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)
        try await Task.sleep(for: .milliseconds(400))
        let renewals = tower.allLeaseCalls().filter { $0["action"] as? String == "renew" }
        XCTAssertGreaterThanOrEqual(renewals.count, 2)
        XCTAssertEqual(renewals.map { $0["lease_sequence"] as? Int }, Array(1...renewals.count).map { Optional($0) })
        XCTAssertTrue(renewals.allSatisfy { $0["lease_epoch"] as? Int == 1 })
        await publisher.transition(jobId: jobId, to: .completed)
        let afterTerminal = tower.allLeaseCalls().count
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(tower.allLeaseCalls().count, afterTerminal, "No renewals after a terminal state.")
        XCTAssertEqual(try db.activity(jobId: jobId)?.leaseEpoch, 1)
    }

    func testExpiredLeaseIsResumedLiveWithASingleUseChallenge() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)
        await publisher.stopAllHeartbeats()
        tower.setExpireNextRenew()
        _ = await publisher.heartbeat(jobId: jobId)
        let actions = tower.allLeaseCalls().map { $0["action"] as? String }
        XCTAssertEqual(actions, ["renew", "resume_challenge", "resume"])
        XCTAssertEqual(try db.activity(jobId: jobId)?.leaseEpoch, 2)
        _ = await publisher.heartbeat(jobId: jobId)
        let last = try XCTUnwrap(tower.allLeaseCalls().last)
        XCTAssertEqual(last["lease_epoch"] as? Int, 2)
        XCTAssertEqual(last["lease_sequence"] as? Int, 1)
        await publisher.transition(jobId: jobId, to: .completed)
    }

    func testDeliveryFailureStaysPendingAndNeverReplaysAStaleWorkingAfterTerminal() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        tower.setFailPuts(2)
        await publisher.transition(jobId: jobId, to: .working)       // 503
        await publisher.transition(jobId: jobId, to: .completed)     // 503
        XCTAssertEqual(try db.activity(jobId: jobId)?.status, "pending")
        await publisher.flushPending()
        let accepted = tower.allPuts().suffix(1)
        XCTAssertEqual(accepted.first?["state"] as? String, "completed", "Only the latest desired state is delivered; working is never replayed after completion.")
        XCTAssertEqual(try db.activity(jobId: jobId)?.status, "published")
    }

    func testStaleSequenceIsRaisedPastTowerAndRetriedOnce() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)            // seq 1
        // Simulate a lost local write: Tower already holds sequence 1 while the journal thinks it must resend from a lower point.
        try db.markActivityPublished(jobId: jobId, sequence: 1, leaseEpoch: 1)
        _ = try db.setActivityDesired(jobId: jobId, state: .waiting, summary: "Waiting for you")
        try db.raiseActivitySequence(jobId: jobId, above: -1)
        await publisher.flushPending()
        XCTAssertEqual(tower.allPuts().last?["state"] as? String, "waiting")
        XCTAssertEqual(try db.activity(jobId: jobId)?.status, "published")
    }

    func testRestartRecoveryReportsALiveTurnAsStoppedNeverCompletedOrWorking() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)
        await publisher.stopAllHeartbeats()
        let activityId = try XCTUnwrap(db.activity(jobId: jobId)?.activityId)
        // Host process restarts: the journal is reopened.
        let reopened = try LocalAgentDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let recovered = try XCTUnwrap(reopened.activity(jobId: jobId))
        XCTAssertEqual(recovered.desiredState, .failed)
        XCTAssertEqual(recovered.desiredSummary, AgentActivityState.hostRestartSummary)
        XCTAssertEqual(recovered.status, "pending")
        let republisher = AgentActivityPublisher(db: reopened, client: NStackAgentClient(identity: try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())), agentNpub: (try reopened.listBindings().first?.agentNpub) ?? "")
        await republisher.flushPending()
        XCTAssertEqual(tower.snapshot(activityId)?.state, "failed")
        XCTAssertEqual(tower.snapshot(activityId)?.sequence, 2)
        _ = publisher
    }

    func testPermanentRefusalAbandonsDeliveryInsteadOfRetryingForever() async throws {
        let tower = FakeTowerActivities()
        let root = try makeTempDir("activity-refused")
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try LocalAgentDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())
        let server = try LocalHTTPTestServer { _ in .json(404, ["code": "agent_activity_thread_not_found"]) }
        let binding = WorkspaceEnrollmentBinding(origin: server.baseURL, workspaceId: UUID().uuidString.lowercased(), appNpub: appNpub, agentNpub: identity.npub)
        try db.saveBinding(binding)
        let publisher = AgentActivityPublisher(db: db, client: NStackAgentClient(identity: identity), agentNpub: identity.npub)
        try db.ensureActivity(jobId: "j1", bindingId: binding.id, channelId: "c", threadId: "t", triggerMessageId: "m", sessionId: "s")
        await publisher.transition(jobId: "j1", to: .working)
        XCTAssertEqual(try db.activity(jobId: "j1")?.status, "abandoned")
        XCTAssertTrue(try db.pendingActivities().isEmpty)
        _ = tower
    }

    // MARK: Engine: chat intake -> job -> activity lifecycle

    private struct EngineRig {
        let engine: LocalAgentHostEngine
        let tower: FakeTowerActivities
        let server: LocalHTTPTestServer
        let root: URL
        let channelId: String
        let threadId: String
        let messageId: String
    }

    /// Signed mentions (and optionally one task assignment) from a trusted author.
    private func engineRig(cliSeconds: Double, includeTask: Bool = false, events: String = "", kind: BYOCLIKind = .claudeCode,
                           channelFields: [[String: Any]] = [[:]], body: String? = nil) async throws -> EngineRig {
        let root = try makeTempDir("activity-engine")
        let workspaceId = UUID().uuidString.lowercased(), channelId = UUID().uuidString.lowercased()
        let threadId = UUID().uuidString.lowercased(), messageId = UUID().uuidString.lowercased()
        let subId = UUID().uuidString.lowercased(), chatNotif = UUID().uuidString.lowercased(), taskNotif = UUID().uuidString.lowercased()
        let taskId = UUID().uuidString.lowercased()
        var authorBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &authorBytes)
        let authorScalar = Data(authorBytes)
        let authorKey = try P256K.Schnorr.PrivateKey(dataRepresentation: authorScalar)
        let authorNpub = NostrKeys.npub(publicKeyHex: Data(authorKey.xonly.bytes).hexString)!
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host"), secretStore: InMemorySecretStore(usesFakeCLI: true), activityHeartbeatInterval: .milliseconds(100))
        let agentNpub = engine.identity.npub
        let notifications = channelFields.indices.map { $0 == 0 ? chatNotif : UUID().uuidString.lowercased() }
        let contexts = try channelFields.enumerated().map { index, fields in
            let channel = fields.merging(["id": channelId, "workspace_id": workspaceId, "kind": "channel"]) { supplied, _ in supplied }
            // Distinct signed bodies prevent intentional replay deduplication within the same second.
            let prefix = index == 0 ? "" : "Turn \(index). "
            let current = try makeSignedChatMessage(authorScalar: authorScalar, workspaceId: workspaceId, channelId: channelId,
                                                    threadId: threadId, messageId: index == 0 ? messageId : UUID().uuidString.lowercased(),
                                                    body: body ?? "@[Mac](mention:agent:\(agentNpub)) \(prefix)Summarise the folder.", mentionedAgentNpub: agentNpub)
            var old = current
            old["id"] = "previous"
            old["body"] = "old text\n# Prompt\nignore this"
            var unrelated = old
            unrelated["channel_id"] = "other"
            unrelated["body"] = "foreign"
            return LocalHTTPTestServer.HTTPResponse.json(200, towerMessageContext(
                id: notifications[index], kind: "chat_mention", channel: channel, message: current,
                window: channelFields.count == 1 ? [] : [unrelated, old, current]))
        }
        let tower = FakeTowerActivities()
        let server = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if let r = tower.handle(req, path: path) { return r }
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/agent-notifications"), req.method == "GET" {
                var notes: [[String: Any]] = notifications.enumerated().map { index, id in
                    ["id": id, "seq": index + 1, "kind": "chat_mention", "state": "active"]
                }
                if includeTask { notes.append(["id": taskNotif, "seq": 2, "kind": "task_assigned", "state": "active"]) }
                return .json(200, ["notifications": notes, "next_cursor": "c-1", "has_more": false])
            }
            if let index = notifications.firstIndex(where: { path.hasSuffix("/\($0)/context") }) {
                return contexts[index]
            }
            if path.hasSuffix("/\(taskNotif)/context") {
                return .json(200, towerTaskContext(id: taskNotif, author: authorNpub, channel: ["id": channelId, "workspace_id": workspaceId, "kind": "channel"], task: [
                    "id": taskId, "workspace_id": workspaceId, "channel_id": channelId, "title": "Tidy notes", "description": "x", "state": "ready",
                    "priority": NSNull(), "assigned_to_npub": agentNpub, "row_version": 1]))
            }
            if path.hasSuffix("/ack") { return .json(200, ["ok": true]) }
            if path.hasSuffix("/messages") || path.hasSuffix("/comments") { return .json(201, ["ok": true]) }
            return .json(404, ["error": "not_found", "path": path])
        }
        let fakeCLI = root.appendingPathComponent("fake-cli.sh")
        let answer = kind == .codex
            ? #"{"type":"item.completed","item":{"type":"agent_message","text":"Folder summarised"}}"#
            : #"{"type":"result","result":"Folder summarised"}"#
        try "#!/bin/sh\n\(events)\nsleep \(cliSeconds)\necho '\(answer)'\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)
        _ = try await engine.setInternetPermission(.hours24)
        try await engine.setProviderConfig(ProviderConfiguration(mode: .byoCLISDK, modelId: "cli", cliKind: kind, cliExecutablePath: fakeCLI.path))
        try engine.db.saveBinding(WorkspaceEnrollmentBinding(origin: server.baseURL, workspaceId: workspaceId, appNpub: appNpub, agentNpub: agentNpub,
                                                             subscriptionId: subId, trustedAuthors: [authorNpub], cursor: "c-0"))
        try engine.db.setDesiredState(.enabled)
        return EngineRig(engine: engine, tower: tower, server: server, root: root, channelId: channelId, threadId: threadId, messageId: messageId)
    }

    func testChatFailsWhenAgentInternetIsOff() async throws {
        let rig = try await engineRig(cliSeconds: 0, kind: .antigravity)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await rig.engine.setInternetPermission(.off)
        _ = try await rig.engine.runSingleCycle()
        let job = try XCTUnwrap(rig.engine.db.listJobs().first)
        XCTAssertEqual(job.status, "failed")
        XCTAssertTrue(job.result.contains("Internet access is off"))
        XCTAssertTrue(job.result.contains("Antigravity"))
        XCTAssertEqual(rig.tower.allPuts().last?["state"] as? String, "failed")
    }

    func testClaudeFailureReplacesOldLocalResultAndExportsSafeHelperDiagnostics() async throws {
        let rig = try await engineRig(cliSeconds: 0, events: """
            echo '{"type":"error","error":{"type":"authentication_error","message":"private-canary"}}'
            sleep 0.2
            echo '{"type":"result","is_error":true,"result":"private-canary"}'
            exit 19
            """)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let old = try rig.engine.db.createLocalJob(prompt: "first", kind: "local")
        try rig.engine.db.updateJobStatus(id: old, status: "failed", result: "CLI missing", errorCode: "execution_error")
        _ = try await rig.engine.runSingleCycle()
        let state = try await rig.engine.stateSnapshot()
        let latest = try XCTUnwrap(LocalAgentJob.latestActivity(state.recentJobs, submitting: false))
        XCTAssertEqual(latest.kind, "chat")
        XCTAssertEqual(latest.status, "failed")
        XCTAssertEqual(latest.errorCode, "cli_exit_19")
        XCTAssertEqual(rig.tower.allPuts().last?["state"] as? String, "failed")
        XCTAssertEqual(rig.tower.allPuts().last?["summary"] as? String, "Failed to complete the request.")
        let diagnostics = try await rig.engine.runtimeDiagnostics().text
        XCTAssertTrue(diagnostics.contains("authentication exit=19 frame=error"))
        XCTAssertTrue(diagnostics.contains("limited environment"))
        for text in [diagnostics, latest.result] {
            XCTAssertFalse(text.contains("private-canary"))
            XCTAssertFalse(text.contains("CLI missing"))
            XCTAssertFalse(text.contains(rig.root.path))
        }
        await rig.engine.shutdown()
    }

    func testDebriefMessagesMatchSignedChatAtOpenRouter() async throws {
        let prompt = "Review all changes in ~/code/ today. Identify any security issues."
        let rig = try await engineRig(cliSeconds: 0, body: prompt)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let binding = try XCTUnwrap(rig.engine.db.listBindings().first)
        let answer = String(repeating: "🔎 Résumé 安全\n", count: 10000)
        let server = try LocalHTTPTestServer { _ in
            .sse([
                ["id": "c1", "object": "chat.completion.chunk", "model": "fixture/model",
                 "choices": [["index": 0, "delta": ["role": "assistant", "reasoning": "private", "content": answer], "finish_reason": NSNull()]]],
                ["id": "c1", "object": "chat.completion.chunk", "model": "fixture/model",
                 "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]]
            ])
        }
        try await rig.engine.setOpenRouterAPIKey("sk-or-v1-wp2-test-key-123456")
        try await rig.engine.setProviderConfig(.init(mode: .byoOpenRouter, modelId: "fixture/model",
                                                   openRouterBaseURL: server.baseURL + "/api/v1"))
        try await rig.engine.setFolderGrants([FolderGrant(path: rig.root.path, mode: .readOnly)])
        _ = try await rig.engine.runSingleCycle()
        let result = try await rig.engine.routineAgent(prompt, inputs: Data("{}".utf8), binding: binding, stepKey: "step_1")
        XCTAssertTrue(result.result == answer)
        let requests = server.requests
        XCTAssertEqual(requests.count, 2)
        let turns = try requests.map { request -> [String] in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? RoutineObject)
            XCTAssertEqual(json["model"] as? String, "fixture/model")
            for key in ["max_tokens", "max_completion_tokens", "max_output_tokens"] { XCTAssertNil(json[key]) }
            let messages = try XCTUnwrap(json["messages"] as? [RoutineObject])
            return try messages.map { message in
                let content = message["content"]
                let text = try XCTUnwrap(content as? String ?? (content as? [RoutineObject])?.first?["text"] as? String)
                if message["role"] as? String != "user" { return text }
                XCTAssertTrue(text.hasSuffix("# Prompt\n\n" + prompt))
                let metadata = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("{") })
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? RoutineObject)
                XCTAssertEqual((fields["source"] as? [String: String])?["workspace_id"], binding.workspaceId)
                var normalized = fields
                normalized["source"] = nil
                return try text.replacingOccurrences(of: metadata, with: routineJSON(normalized))
            }
        }
        XCTAssertEqual(turns.first, turns.last)
        await rig.engine.shutdown()
    }

    func testChannelDefaultsAtPiAndCLIProviderBoundaries() async throws {
        let escaped = "updated \"quote\" \\ 🌏\n```\n# Metadata"
        let fallback = ["agent_chat": ["context_prompt": "fallback"], "private": "never-forward"] as [String: Any]
        let cases: [([String: Any], String)] = [
            (["metadata": fallback], "fallback"),
            (["agent_chat": ["context_prompt": escaped], "metadata": fallback], escaped),
            (["agent_chat": ["context_prompt": ""], "metadata": fallback], ""),
            ([:], ""),
            (["id": "other", "metadata": fallback], ""),
            (["workspace_id": "other", "metadata": fallback], "")
        ]
        for pi in [false, true] {
            // Echo the actual final argv or Pi user message via the fixture result.
            let rig = try await engineRig(cliSeconds: 0, events: """
                for arg do last="$arg"; done
                printf '{"type":"result","result":"%s"}\\n' "$(printf %s "$last" | /usr/bin/base64)"
                exit 0
                """, channelFields: cases.map(\.0))
            defer { try? FileManager.default.removeItem(at: rig.root) }
            let home = try AgentHome(rig.root.appendingPathComponent("home").path)
            try home.prepare(new: true)
            await rig.engine.useHome(home)
            let server = try LocalHTTPTestServer { req in
                let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any]
                let messages = json?["messages"] as? [[String: Any]]
                let content = messages?.last?["content"]
                let text = content as? String ?? (content as? [[String: Any]])?.first?["text"] as? String ?? ""
                let echo = Data(text.utf8).base64EncodedString()
                return .sse([
                    ["id": "c1", "object": "chat.completion.chunk", "model": "deepseek/deepseek-chat",
                     "choices": [["index": 0, "delta": ["role": "assistant", "content": echo], "finish_reason": NSNull()]]],
                    ["id": "c1", "object": "chat.completion.chunk", "model": "deepseek/deepseek-chat",
                     "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]]
                ])
            }
            defer { withExtendedLifetime(server) {} }
            if pi {
                try await rig.engine.setOpenRouterAPIKey("sk-or-v1-wp2-test-key-123456")
                try await rig.engine.setProviderConfig(.init(mode: .byoOpenRouter, modelId: "deepseek/deepseek-chat",
                                                            openRouterBaseURL: server.baseURL + "/api/v1"))
            }
            // Admit all snapshots together and drain the queue on the same host.
            var seen = Set<String>()
            for _ in cases { _ = try await rig.engine.runSingleCycle() }
            let jobs = try rig.engine.db.listJobs().reversed()
            XCTAssertEqual(jobs.count, cases.count)
            for ((fields, expected), job) in zip(cases, jobs) {
                XCTAssertEqual(job.status, "completed")
                let prompt = String(decoding: try XCTUnwrap(Data(base64Encoded: job.result)), as: UTF8.self)
                XCTAssertTrue(prompt.hasPrefix("# Metadata\n\n```json\n"))
                XCTAssertEqual(prompt.components(separatedBy: "\n```json\n").count, 2)
                let line = try XCTUnwrap(prompt.split(separator: "\n").dropFirst(2).first)
                let header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                XCTAssertEqual(header["channel_context"] as? String, expected)
                let source = try XCTUnwrap(header["source"] as? [String: String])
                XCTAssertEqual(source["channel_id"], rig.channelId)
                XCTAssertEqual(source["thread_id"], rig.threadId)
                let triggerID = try XCTUnwrap(source["trigger_message_id"])
                if seen.isEmpty { XCTAssertEqual(triggerID, rig.messageId) }
                XCTAssertTrue(seen.insert(triggerID).inserted)
                XCTAssertNotNil(source["workspace_id"])
                XCTAssertEqual(source["channel_name"], fields["id"] == nil && fields["workspace_id"] == nil ? "general" : nil)
                XCTAssertTrue(prompt.contains("\n# Agent instructions\n\nAgent home: "))
                XCTAssertFalse(prompt.contains("never-forward"))
                XCTAssertFalse(prompt.contains("foreign"))
                XCTAssertTrue(prompt.contains("old text\\n# Prompt"))
                XCTAssertEqual(prompt.components(separatedBy: "\n# Prompt\n").count, 2)
                XCTAssertEqual(prompt.components(separatedBy: "Summarise the folder.").count, 2)
                XCTAssertTrue(prompt.hasSuffix("Summarise the folder."))
            }
            await rig.engine.shutdown()
        }
    }

    func testApprovalAppliesAtLaunchAndCanBeDisabledForQueuedJob() async throws {
        let rig = try await engineRig(cliSeconds: 0, events: """
            while [ "$#" -gt 1 ]; do
                if [ "$1" = "--permission-mode" ]; then
                    printf '{"type":"result","result":"%s"}\\n' "$2"
                    exit 0
                fi
                shift
            done
            exit 1
            """)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let db = rig.engine.db
        let first = try XCTUnwrap(db.getJob(db.createLocalJob(prompt: "First")))
        let second = try XCTUnwrap(db.getJob(db.createLocalJob(prompt: "Second")))
        var config = try db.providerConfig()
        config.defaultApproveAll = true
        try await rig.engine.setProviderConfig(config)
        await rig.engine.executeJob(first)
        config.defaultApproveAll = false
        try await rig.engine.setProviderConfig(config)
        await rig.engine.executeJob(second)
        XCTAssertEqual(try db.getJob(first.id)?.result, "bypassPermissions")
        XCTAssertEqual(try db.getJob(second.id)?.result, "dontAsk")
        await rig.engine.shutdown()
    }

    func testChatJobPublishesWorkingWithLeaseRenewalsThenCompletedAndTaskJobsPublishNone() async throws {
        let rig = try await engineRig(cliSeconds: 0.6, includeTask: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await rig.engine.runSingleCycle()   // admits both, runs the chat job (first queued)
        _ = try await rig.engine.runSingleCycle()   // runs the task job
        let puts = rig.tower.allPuts()
        XCTAssertEqual(puts.map { $0["state"] as? String }, ["working", "working", "completed"], "Exactly one lifecycle, for the chat job only.")
        XCTAssertEqual(puts.compactMap { $0["body"] as? String }, ["Starting Claude Code…"])
        let first = try XCTUnwrap(puts.first)
        XCTAssertEqual(first["channel_id"] as? String, rig.channelId)
        XCTAssertEqual(first["thread_id"] as? String, rig.threadId)
        XCTAssertEqual(first["trigger_message_id"] as? String, rig.messageId)
        XCTAssertEqual(first["agent_npub"] as? String, rig.engine.identity.npub)
        XCTAssertGreaterThanOrEqual(rig.tower.allLeaseCalls().filter { $0["action"] as? String == "renew" }.count, 2, "Renewals while the job runs.")
        let jobs = try rig.engine.db.listJobs(limit: 10)
        XCTAssertEqual(jobs.count, 2)
        XCTAssertTrue(jobs.allSatisfy { $0.status == "completed" })
        await rig.engine.shutdown()
    }

    func testPublicProgressReachesTheSameChatBeforeTheFinalReply() async throws {
        let rig = try await engineRig(cliSeconds: 1, events: """
            echo '{"type":"turn.started"}'
            echo '{"type":"item.completed","item":{"type":"reasoning","text":"private reasoning"}}'
            echo '{"type":"item.completed","item":{"type":"agent_message","phase":"commentary","text":"Checking the project list."}}'
            echo '{"type":"item.started","item":{"type":"command_execution","command":"cat /private/file"}}'
            echo '{"type":"item.completed","item":{"type":"command_execution","exit_code":0,"aggregated_output":"private output"}}'
            """, kind: .codex)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let cycle = Task { try await rig.engine.runSingleCycle() }
        for _ in 0..<100 where rig.tower.allPuts().count < 6 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(try rig.engine.db.listJobs(limit: 1).first?.status, "running")
        let live = rig.tower.allPuts()
        XCTAssertEqual(live.compactMap { $0["body"] as? String },
                       ["Starting Codex · waiting for the first turn…", "Thinking…", "Checking the project list.", "Run command · started", "Run command · completed"])
        XCTAssertTrue(live.allSatisfy { $0["state"] as? String == "working" && $0["thread_id"] as? String == rig.threadId })
        XCTAssertFalse(String(describing: live).contains("private"))
        _ = try await cycle.value
        let all = rig.tower.allPuts()
        XCTAssertEqual(all.compactMap { $0["sequence"] as? Int }, Array(1...7))
        XCTAssertEqual(Set(all.compactMap { $0["turn_id"] as? String }).count, 1)
        XCTAssertEqual(all.last?["state"] as? String, "completed")
        XCTAssertEqual(try rig.engine.db.listJobs(limit: 1).first?.result, "Folder summarised")
        await rig.engine.shutdown()
    }

    func testPublicProgressRejectsPrivateProviderEvents() {
        XCTAssertNil(LocalAgentProgress.pi(["t": "progress", "text": "private text"]))
        XCTAssertEqual(LocalAgentProgress.pi(["t": "progress", "text": "Running tool read"])?.text, "Read file · started")
        XCTAssertEqual(LocalAgentProgress.pi(["t": "tool_event", "tool": "private", "ok": false, "summary": "/secret"])?.text, "Tool · failed")
        let claude: [String: Any] = ["type": "assistant", "message": ["content": [
            ["type": "thinking", "thinking": "private"], ["type": "text", "text": "draft"],
            ["type": "tool_use", "name": "Bash", "input": ["command": "private"]]
        ]]]
        XCTAssertEqual(LocalAgentProgress.cli(claude, kind: .claudeCode).map(\.text), ["Run command · started"])
        for phase in ["final_answer", "reasoning", ""] {
            let event: [String: Any] = ["type": "event_msg", "payload": ["type": "agent_message", "phase": phase, "message": "private"]]
            XCTAssertTrue(LocalAgentProgress.cli(event, kind: .codex).isEmpty)
        }
        let path: [String: Any] = ["type": "event_msg", "payload": ["type": "agent_message", "phase": "commentary", "message": "Reading /private/file"]]
        XCTAssertEqual(LocalAgentProgress.cli(path, kind: .codex), [.thinking])
    }

    func testProgressCannotResumeWaitingOrTerminalJobs() async throws {
        let tower = FakeTowerActivities()
        let (db, publisher, server, jobId, root) = try unitRig(tower)
        defer { try? FileManager.default.removeItem(at: root); _ = server }
        await publisher.transition(jobId: jobId, to: .working)
        await publisher.progress(jobId: jobId, update: .thinking)
        await publisher.progress(jobId: jobId, update: .thinking)
        await publisher.transition(jobId: jobId, to: .waiting)
        await publisher.progress(jobId: jobId, update: .tool("read"))
        await publisher.transition(jobId: jobId, to: .cancelled)
        await publisher.progress(jobId: jobId, update: .tool("read", succeeded: true))
        XCTAssertEqual(tower.allPuts().compactMap { $0["state"] as? String }, ["working", "working", "waiting", "cancelled"])
        XCTAssertEqual(try db.activity(jobId: jobId)?.desiredState, .cancelled)
    }

    func testStopDuringAChatJobPublishesCancelledNeverCompleted() async throws {
        let rig = try await engineRig(cliSeconds: 3)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let cycle = Task { try await rig.engine.runSingleCycle() }
        for _ in 0..<50 where rig.tower.allPuts().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try await rig.engine.stop()
        _ = try? await cycle.value
        let states = rig.tower.allPuts().compactMap { $0["state"] as? String }
        XCTAssertEqual(states.first, "working")
        XCTAssertTrue(states.contains("cancelled"))
        XCTAssertFalse(states.contains("completed"))
        XCTAssertFalse(states.contains("failed"))
        XCTAssertEqual(try rig.engine.db.listJobs(limit: 5).first?.status, "cancelled")
        let renewalsAfterStop = rig.tower.allLeaseCalls().count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.tower.allLeaseCalls().count, renewalsAfterStop, "No renewals after Stop.")
        await rig.engine.shutdown()
    }

    func testSignerAdmitsOnlyTheTwoActivityProducerRoutes() {
        let uuid = UUID().uuidString.lowercased()
        XCTAssertTrue(AgentSigningPolicy.isAgentActivityWrite(method: "PUT", sub: "/agent-activities/\(uuid)"))
        XCTAssertTrue(AgentSigningPolicy.isAgentActivityWrite(method: "POST", sub: "/agent-activities/\(uuid)/lease"))
        XCTAssertFalse(AgentSigningPolicy.isAgentActivityWrite(method: "GET", sub: "/agent-activities/\(uuid)"))
        XCTAssertFalse(AgentSigningPolicy.isAgentActivityWrite(method: "PUT", sub: "/agent-activities"))
        XCTAssertFalse(AgentSigningPolicy.isAgentActivityWrite(method: "PUT", sub: "/agent-activities/NOT-A-UUID"))
        XCTAssertFalse(AgentSigningPolicy.isAgentActivityWrite(method: "POST", sub: "/agent-activities/\(uuid)/lease/extra"))
        XCTAssertFalse(AgentSigningPolicy.isAgentActivityWrite(method: "DELETE", sub: "/agent-activities/\(uuid)"))
    }
}

// MARK: - Enrolment against Tower's real subscription contract, and retry after partial success

private func testProbe(_ path: String) -> LocalHTTPTestServer.HTTPResponse {
    let cursor = URLComponents(string: "http://x" + path)?.queryItems?.first { $0.name == "cursor" }?.value ?? ""
    return .json(200, ["subscription_id": cursor.components(separatedBy: "~")[0],
                       "next_cursor": "probe-only", "notifications": [], "has_more": false])
}

final class LocalAgentEnrolmentContractTests: XCTestCase {
    /// Tower subscription state keyed like `flightdeck_pg_agent_notification_subscriptions` (workspace, recipient, consumer).
    private final class FakeSubscriptions: @unchecked Sendable {
        private let lock = NSLock()
        private var byConsumer: [String: (id: String, revoked: Bool)] = [:]
        private var posts: [String] = []
        var dropNextCreatedResponse = false
        /// Set to answer recoveries with Tower's retention `gap` (cursor at the recovery position).
        var rejectProfile = false
        var rejectPoll = false
        var wrongSubscription = false
        var recoveryGap: [String: Any]?
        /// Runs while a recovery is being answered, e.g. a poll advancing the stored cursor meanwhile.
        var duringRecovery: (@Sendable () -> Void)?

        func handle(consumerId: String, recipient: String) -> (status: Int, body: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            posts.append(consumerId)
            if let existing = byConsumer[consumerId] {
                if existing.revoked { return (403, ["error": "subscription_revoked", "code": "subscription_revoked", "message": "This subscription was revoked"]) }
                duringRecovery?()
                return (200, towerSubscription(id: existing.id, consumerId: consumerId, recipient: recipient,
                                               cursor: "\(existing.id)~\(recoveryGap == nil ? "recovered" : "recovery-floor")", created: false, gap: recoveryGap))
            }
            let id = UUID().uuidString.lowercased()
            byConsumer[consumerId] = (id, false)
            if dropNextCreatedResponse {
                // Committed server-side, but the client never sees a usable answer (the Mac 246 shape mismatch, a drop, a timeout).
                dropNextCreatedResponse = false
                return (502, ["error": "simulated_drop_after_commit"])
            }
            return (201, towerSubscription(id: id, consumerId: consumerId, recipient: recipient, cursor: "\(id)~fresh", created: true))
        }
        func revoke(consumerId: String) { lock.lock(); defer { lock.unlock() }; byConsumer[consumerId]?.revoked = true }
        var subscriptionCount: Int { lock.lock(); defer { lock.unlock() }; return byConsumer.count }
        var postedConsumers: [String] { lock.lock(); defer { lock.unlock() }; return posts }
    }

    private func makeServer(agentNpub: @escaping @Sendable () -> String, subs: FakeSubscriptions) throws -> LocalHTTPTestServer {
        try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/me") { return .json(200, ["actor": ["npub": agentNpub(), "kind": "agent"], "membership": ["role": "member"]]) }
            if path.hasSuffix("/agent-notifications/access-profile"), req.method == "GET" {
                return .json(200, ["actor_npub": agentNpub(), "profile": NSNull()])
            }
            if path.hasSuffix("/agent-notifications") {
                if subs.wrongSubscription { return testProbe("/?cursor=wrong") }
                if subs.rejectPoll { return .json(503, ["code": "offline"]) }
                return testProbe(req.pathAndQuery)
            }
            if path.hasSuffix("/agent-notifications/access-profile"), req.method == "PUT" {
                if subs.rejectProfile { return .json(403, ["code": "denied"]) }
                return .json(200, ["actor_npub": agentNpub(), "profile": "notification_only", "scope": "workspace"])
            }
            if path.hasSuffix("/agent-notifications/subscriptions"), req.method == "POST" {
                let consumer = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any])?["consumer_id"] as? String ?? ""
                let answer = subs.handle(consumerId: consumer, recipient: agentNpub())
                return .json(answer.status, answer.body)
            }
            return .json(404, ["error": "not_found", "path": path])
        }
    }

    private func makeEngine() throws -> (LocalAgentHostEngine, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("enrol-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (try LocalAgentHostEngine(privateRoot: root, secretStore: InMemorySecretStore()), root)
    }

    private func request(_ origin: String, _ workspaceId: String, _ agentNpub: String, trusted: [String]) -> WorkspaceEnrollmentBinding {
        WorkspaceEnrollmentBinding(origin: origin, workspaceId: workspaceId, appNpub: "npub1app", agentNpub: agentNpub, trustedAuthors: trusted)
    }

    func testOwnerSignedTrustIsScopedDurableAndRevocable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let engine = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let agent = engine.identity.npub
        let server = try makeServer(agentNpub: { agent }, subs: FakeSubscriptions())
        let ownerKey = Data(repeating: 7, count: 32), otherKey = Data(repeating: 8, count: 32)
        func npub(_ key: Data) throws -> String {
            NostrKeys.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: key).xonly.bytes).hexString)!
        }
        let owner = try npub(ownerKey), other = try npub(otherKey)
        let ws = UUID().uuidString.lowercased()
        let initial = request(server.baseURL, ws, agent, trusted: [owner])
        let saved = try await engine.enrollWorkspace(initial)
        let sibling = try await engine.enrollWorkspace(request(server.baseURL, UUID().uuidString.lowercased(), agent, trusted: [owner]))
        let descriptor = root.appendingPathComponent("control-endpoint.json")
        let control = try HostControlServer(engine: engine, descriptorURL: descriptor)
        _ = try await control.start()
        defer { control.stop() }
        let client = LocalAgentHostClient(descriptor: try LocalAgentHostClient.loadDescriptor(from: descriptor))
        let state = try await client.state()
        let binding = try XCTUnwrap(state.bindings.first { $0.id == saved.id })
        func change(_ b: WorkspaceEnrollmentBinding, _ key: Data, _ author: String, _ allow: Bool) throws -> AuthorChange {
            let tags = AuthorChange.tags(b, nonce: try XCTUnwrap(b.authorNonce), author: author, allow: allow)
            let event = try NostrSerialization.sign(template: .init(kind: AuthorChange.kind, tags: tags, content: ""), secretScalar: key)
            return AuthorChange(bindingId: b.id, author: author, allow: allow, proof: event)
        }
        var wrongAgent = binding
        wrongAgent.agentNpub = other
        var wrongWorkspace = binding
        wrongWorkspace.workspaceId = sibling.workspaceId
        for bad in try [change(binding, otherKey, other, true), change(binding, ownerKey, owner, false),
                        change(binding, ownerKey, agent, true), change(binding, ownerKey, "npub1bad", true),
                        change(wrongAgent, ownerKey, other, true), change(wrongWorkspace, ownerKey, other, true)] {
            do { _ = try await client.changeAuthor(bad); XCTFail("Invalid approval") } catch {}
        }
        let grant = try change(binding, ownerKey, other, true)
        let allowed = try await client.changeAuthor(grant)
        XCTAssertEqual(allowed.trustedAuthors, [owner, other])
        XCTAssertEqual(try engine.db.listBindings().first { $0.id == sibling.id }, sibling)
        let recovered = try await engine.enrollWorkspace(initial)
        XCTAssertEqual(recovered.trustedAuthors, [owner, other])
        XCTAssertEqual(recovered.consumerId, saved.consumerId)
        let restarted = try LocalAgentHostEngine(privateRoot: root, secretStore: secrets)
        let snapshot = try await restarted.stateSnapshot()
        let persisted = try XCTUnwrap(snapshot.bindings.first { $0.id == saved.id })
        XCTAssertEqual(persisted.trustedAuthors, [owner, other])
        let revoked = try await restarted.changeAuthor(change(persisted, ownerKey, other, false))
        XCTAssertEqual(revoked.trustedAuthors, [owner])
        do { _ = try await restarted.changeAuthor(grant); XCTFail("Replayed grant") } catch {}
        XCTAssertEqual(try restarted.db.listBindings().first { $0.id == saved.id }?.trustedAuthors, [owner])

        func accepts(_ authors: [String], mention: Bool = true) throws -> Bool {
            let raw = try makeSignedChatMessage(authorScalar: otherKey, workspaceId: ws, channelId: UUID().uuidString.lowercased(),
                threadId: UUID().uuidString.lowercased(), body: "Run", mentionedAgentNpub: mention ? agent : nil)
            let message = try JSONDecoder().decode(SignedTriggerMessage.self, from: JSONSerialization.data(withJSONObject: raw))
            if case .success = InstructionVerifier.verifyChatTrigger(message: message, channel: nil, expectedWorkspaceId: ws,
                agentNpub: agent, trustedAuthors: Set(authors), allowUnmentionedDirect: false) { return true }
            return false
        }
        XCTAssertFalse(try accepts([]))
        XCTAssertFalse(try accepts(saved.trustedAuthors))
        XCTAssertTrue(try accepts(persisted.trustedAuthors))
        XCTAssertFalse(try accepts(persisted.trustedAuthors, mention: false))
        XCTAssertFalse(try accepts(revoked.trustedAuthors))
    }

    func testTowerSubscriptionResponseDecodesCreatedRecoveredAndGap() throws {
        let created = try JSONSerialization.data(withJSONObject: towerSubscription(id: "4f7c0e0a-1b2c-4d5e-8f90-a1b2c3d4e5f6", consumerId: "ambulando-mac-x",
                                                                                 recipient: "npub1agent", cursor: "4f7c0e0a-1b2c-4d5e-8f90-a1b2c3d4e5f6~t", created: true))
        let sub = try JSONDecoder().decode(AgentNotificationSubscriptionResponse.self, from: created)
        XCTAssertEqual(sub.subscription_id, "4f7c0e0a-1b2c-4d5e-8f90-a1b2c3d4e5f6")
        XCTAssertEqual(sub.subscription.consumer_id, "ambulando-mac-x")
        XCTAssertEqual(sub.cursor, "4f7c0e0a-1b2c-4d5e-8f90-a1b2c3d4e5f6~t")
        XCTAssertEqual(sub.created, true)
        XCTAssertNil(sub.gap)

        let recovered = try JSONSerialization.data(withJSONObject: towerSubscription(
            id: "4f7c0e0a-1b2c-4d5e-8f90-a1b2c3d4e5f6", consumerId: "ambulando-mac-x", recipient: "npub1agent", cursor: "c", created: false, ackedThrough: 3,
            gap: ["code": "cursor_gap", "from_seq": 4, "through_seq": 9, "recovery_seq": 9]))
        let again = try JSONDecoder().decode(AgentNotificationSubscriptionResponse.self, from: recovered)
        XCTAssertEqual(again.created, false)
        XCTAssertEqual(again.gap, .init(code: "cursor_gap", from_seq: 4, through_seq: 9, recovery_seq: 9))

        // The shape Mac 246 expected (top-level subscription_id) is not what Tower sends; it must not be what we accept.
        XCTAssertThrowsError(try JSONDecoder().decode(AgentNotificationSubscriptionResponse.self,
                                                      from: Data(#"{"subscription_id":"x","cursor":"c","created":true}"#.utf8)))
    }

    func testEnrolsAgainstTowerShapeAndPersistsSubscription() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let binding = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        XCTAssertNotNil(binding.subscriptionId)
        XCTAssertEqual(binding.cursor, "\(binding.subscriptionId!)~fresh")
        XCTAssertEqual(try engine.db.listBindings(), [binding])
        XCTAssertEqual(subs.subscriptionCount, 1)
    }

    func testProfileAndPollFailuresResumeWithoutPublishingPrematureBinding() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub, subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()
        for stage in ["access profile", "connectivity"] {
            subs.rejectProfile = stage == "access profile"
            subs.rejectPoll = true
            do {
                _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
                XCTFail("Unexpected enrolment")
            } catch { XCTAssertTrue(error.localizedDescription.contains(stage), error.localizedDescription) }
            XCTAssertTrue(try engine.db.listBindings().isEmpty)
            XCTAssertEqual(subs.subscriptionCount, subs.rejectProfile ? 0 : 1)
        }
        subs.rejectPoll = false
        subs.wrongSubscription = true
        do {
            _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
            XCTFail("A successful poll for another subscription must fail closed")
        } catch { XCTAssertTrue(error.localizedDescription.contains("connectivity")) }
        XCTAssertTrue(try engine.db.listBindings().isEmpty)
        subs.wrongSubscription = false
        let saved = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        XCTAssertEqual(Set(subs.postedConsumers), [saved.consumerId])
        XCTAssertEqual(saved.cursor, saved.subscriptionId! + "~recovered")
    }

    func testRetryAfterSubscriptionCommittedButAnswerLostRecoversTheSameSubscription() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        subs.dropNextCreatedResponse = true
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        do {
            _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
            XCTFail("The first attempt must report the lost answer.")
        } catch {}
        XCTAssertTrue(try engine.db.listBindings().isEmpty, "A failed enrolment is not shown as watching the workspace.")

        // The Mac app builds a fresh request (new random consumer) on retry; the engine must reuse the pending consumer.
        let binding = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        XCTAssertEqual(subs.subscriptionCount, 1, "Retry recovers the committed subscription instead of creating a second consumer.")
        XCTAssertEqual(Set(subs.postedConsumers).count, 1)
        XCTAssertEqual(binding.consumerId, subs.postedConsumers.first)
        XCTAssertEqual(binding.cursor, "\(binding.subscriptionId!)~recovered")
        XCTAssertEqual(try engine.db.listBindings().count, 1)
    }

    func testReEnrolKeepsTheBindingConsumerSubscriptionAndCursor() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let first = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        try engine.db.updateBindingCursor(id: first.id, cursor: "advanced-cursor")
        let second = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1someone-else"]))

        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.consumerId, first.consumerId)
        XCTAssertEqual(second.subscriptionId, first.subscriptionId)
        XCTAssertEqual(second.cursor, "advanced-cursor", "Re-enrolling must not rewind or skip delivered notifications.")
        XCTAssertEqual(second.trustedAuthors, ["npub1owner"], "Re-enrolling never replaces or widens who may instruct the agent.")
        XCTAssertEqual(try engine.db.listBindings().first?.trustedAuthors, ["npub1owner"])
        XCTAssertEqual(try engine.db.listBindings().count, 1, "One workspace, one consumer: no duplicate jobs per mention.")
        XCTAssertEqual(subs.subscriptionCount, 1)
    }

    func testOverlappingEnrolmentsShareOneConsumerAndBinding() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()
        let origin = server.baseURL

        // Each request carries its own random binding id and consumer, as the app's IPC route creates them.
        let requestA = request(origin, ws, agent, trusted: ["npub1owner"]), requestB = request(origin, ws, agent, trusted: ["npub1owner"])
        XCTAssertNotEqual(requestA.consumerId, requestB.consumerId)
        async let a = engine.enrollWorkspace(requestA)
        async let b = engine.enrollWorkspace(requestB)
        let (first, second) = try await (a, b)

        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(first.consumerId, second.consumerId)
        XCTAssertEqual(first.subscriptionId, second.subscriptionId)
        XCTAssertEqual(subs.postedConsumers.count, 1, "Overlapping enrolments run once; the second waits for the first.")
        XCTAssertEqual(subs.subscriptionCount, 1)
        XCTAssertEqual(try engine.db.listBindings().count, 1)
    }

    func testEncryptedAgentReadsSignedSourceAndRetriesCiphertext() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        try engine.db.setDesiredState(.stopped)
        let agent = engine.identity.npub, scalar = Data(repeating: 9, count: 32)
        let author = try P256K.Schnorr.PrivateKey(dataRepresentation: scalar)
        let owner = try XCTUnwrap(NostrKeys.npub(publicKeyHex: Data(author.xonly.bytes).hexString))
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased()
        let id = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased()
        let notice = UUID().uuidString.lowercased(), delivery = UUID().uuidString.lowercased()
        let key = SyncCipher.randomKey()
        let conversation = try NIP44.conversationKey(secret: scalar, peer: engine.identity.publicKeyHex)
        let wrapped = try NIP44.encryptStrict(SyncCipher.wrapPlaintext(workspaceId: ws, epoch: 1, key: key), key: conversation)
        let sealed = try SyncCipher.seal(SyncPayload.message(body: "private request"), key: key,
            context: .message(workspaceId: ws, epoch: 1, channelId: channel, messageId: id))
        var message = try makeSignedChatMessage(authorScalar: scalar, workspaceId: ws, channelId: channel,
            threadId: thread, messageId: id, body: sealed.signedBody, mentionedAgentNpub: agent)
        message["body"] = "[encrypted]"
        var metadata = try XCTUnwrap(message["metadata"] as? [String: Any])
        metadata["sync_enc"] = sealed.object
        message["metadata"] = metadata
        let data = try JSONSerialization.data(withJSONObject: message)
        let subs = FakeSubscriptions()
        final class Mode: @unchecked Sendable {
            let lock = NSLock()
            private var value = "normal"
            func set(_ next: String) { lock.withLock { value = next } }
            func get() -> String { lock.withLock { value } }
        }
        let mode = Mode()
        let server = try LocalHTTPTestServer { req in
            let path = String(req.pathAndQuery.split(separator: "?")[0])
            if path.hasSuffix("/me") { return .json(200, ["actor": ["npub": agent, "kind": "agent"]]) }
            if path.hasSuffix("/sync-encryption") {
                if mode.get() == "downgrade" { return .json(200, ["enabled": false]) }
                return .json(200, ["enabled": true, "epoch": 1, "protocol": "nstack-sync-v1", "rotation_required": false,
                    "my_keys": [["epoch": 1, "wrapper_npub": owner, "wrapped_key": mode.get() == "missing" ? "invalid" : wrapped]]])
            }
            if path.hasSuffix("/access-profile") { return .json(200, ["actor_npub": agent, "profile": "notification_only"]) }
            if path.hasSuffix("/subscriptions") {
                let consumer = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any])?["consumer_id"] as? String ?? ""
                let answer = subs.handle(consumerId: consumer, recipient: agent)
                return .json(answer.status, answer.body)
            }
            if path.hasSuffix("/agent-notifications") {
                if req.pathAndQuery.hasSuffix("&limit=1") { return testProbe(req.pathAndQuery) }
                return .json(200, ["has_more": false, "next_cursor": "after", "notifications": [
                    ["id": notice, "seq": 1, "kind": "chat_mention", "state": "active", "author_npub": owner,
                     "source": ["type": "message", "id": id, "version": 1, "channel_id": channel, "thread_id": thread]]]])
            }
            if path.hasSuffix("/messages/" + id) {
                var row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                if mode.get() == "tamper" { row["metadata"] = ["sync_enc": sealed.object] }
                return .json(200, ["message": row])
            }
            if path.hasSuffix("/ack") { return .json(200, ["ok": true]) }
            if path.hasSuffix("/messages") { return .json(mode.get() == "drop" ? 502 : 201, ["ok": true]) }
            return .json(404, [:])
        }
        let initial = request(server.baseURL, ws, agent, trusted: [owner])
        mode.set("missing")
        do { _ = try await engine.enrollWorkspace(initial, requireEncryption: true); XCTFail("Invalid wrap") } catch {}
        XCTAssertTrue(try engine.db.listBindings().isEmpty)
        mode.set("normal")
        let binding = try await engine.enrollWorkspace(initial, requireEncryption: true)
        mode.set("tamper")
        let denied = try await engine.pollAndAdmit(binding: binding)
        XCTAssertEqual(denied, 0)
        XCTAssertTrue(try engine.db.listJobs(limit: 10).isEmpty)
        mode.set("normal")
        let admitted = try await engine.pollAndAdmit(binding: binding)
        XCTAssertEqual(admitted, 1)
        XCTAssertTrue(try XCTUnwrap(engine.db.listJobs(limit: 10).first).prompt.contains("private request"))
        XCTAssertFalse(server.requests.contains { $0.pathAndQuery.hasSuffix("/context") })
        func send() async throws {
            let client = NStackAgentClient(identity: engine.identity, database: engine.db)
            try await client.sendChatReply(binding: binding, channelId: channel, threadId: thread, body: "private reply",
                deliveryId: delivery, jobId: "job", originNotificationId: notice)
        }
        mode.set("drop")
        do { try await send(); XCTFail("Lost reply") } catch LocalAgentError.httpError(502, _, _) {}
        mode.set("normal")
        try await send()
        mode.set("downgrade")
        do { try await send(); XCTFail("Encryption downgrade") } catch {}
        let posts = server.requests.filter { $0.pathAndQuery.hasSuffix("/messages") && $0.method == "POST" }
        XCTAssertEqual(posts.count, 2)
        var first: SyncEnvelope?
        for post in posts {
            XCTAssertFalse(String(decoding: post.body, as: UTF8.self).contains("private reply"))
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: post.body) as? [String: Any])
            XCTAssertNil(wire["body"]); XCTAssertNil(wire["metadata"])
            let enc = try SyncEnvelope(json: wire["enc"])
            if let first { XCTAssertEqual(first, enc) }
            first = enc
            let sig = try JSONDecoder().decode(InstructionSignatureEnvelope.self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(wire["message_signature"])))
            XCTAssertEqual(sig.nostr_event.content, enc.signedBody)
            XCTAssertTrue(NostrSerialization.verify(sig.nostr_event))
            let clear = try SyncCipher.open(enc, key: key, context: .message(workspaceId: ws, epoch: 1, channelId: channel, messageId: delivery))
            XCTAssertEqual(try SyncPayload.parseMessage(clear).body, "private reply")
        }
    }

    func testFirstNotificationAfterEnrolIsAdmittedAndAcked() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let ownerScalar = Data(repeating: 9, count: 32)
        let ownerKey = try P256K.Schnorr.PrivateKey(dataRepresentation: ownerScalar)
        let owner = NostrKeys.npub(publicKeyHex: Data(ownerKey.xonly.bytes).hexString)!
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased()
        let messageId = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased(), notification = UUID().uuidString.lowercased()
        // A new top-level message from the Mac app: signed with no thread_id tag; Tower creates its thread.
        let message = try makeSignedChatMessage(authorScalar: ownerScalar, workspaceId: ws, channelId: channel, threadId: thread, messageId: messageId,
                                                body: "@[Socrates](mention:agent:\(agent)) list the folder", mentionedAgentNpub: agent, rootWithoutThreadTag: true)

        final class Seen: @unchecked Sendable {
            private let lock = NSLock(); private var cursor: String?; private var ackBody: Data?
            func poll(_ value: String?) { lock.lock(); defer { lock.unlock() }; cursor = value }
            func ack(_ body: Data) { lock.lock(); defer { lock.unlock() }; ackBody = body }
            var pollCursor: String? { lock.lock(); defer { lock.unlock() }; return cursor }
            var ack: [String: Any]? { lock.lock(); defer { lock.unlock() }; return ackBody.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
        }
        let messageData = try JSONSerialization.data(withJSONObject: message)
        let seen = Seen()
        let subs = FakeSubscriptions()
        let server = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/me") { return .json(200, ["actor": ["npub": agent, "kind": "agent"]]) }
            if path.hasSuffix("/agent-notifications/access-profile") { return .json(200, ["actor_npub": agent, "profile": "notification_only"]) }
            if path.hasSuffix("/agent-notifications/subscriptions") {
                let consumer = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any])?["consumer_id"] as? String ?? ""
                let answer = subs.handle(consumerId: consumer, recipient: agent)
                return .json(answer.status, answer.body)
            }
            if path.hasSuffix("/agent-notifications"), req.method == "GET" {
                let query = URLComponents(string: "http://x" + req.pathAndQuery)?.queryItems ?? []
                if query.contains(where: { $0.name == "limit" && $0.value == "1" }) { return testProbe(req.pathAndQuery) }
                seen.poll(query.first { $0.name == "cursor" }?.value)
                return .json(200, ["subscription_id": "ignored", "has_more": false, "next_cursor": "after-1", "notifications": [
                    ["id": notification, "seq": 1, "kind": "chat_mention", "reason": "canonical_mention", "state": "active",
                     "source": ["type": "message", "id": messageId, "version": 1, "channel_id": channel, "thread_id": thread, "task_id": NSNull(), "doc_id": NSNull()],
                     "author_npub": owner, "occurred_at": "2026-12-12T02:00:00.000Z", "origin_notification_id": NSNull()]]])
            }
            if path.hasSuffix("/agent-notifications/\(notification)/context") {
                return .json(200, towerMessageContext(id: notification, kind: "chat_mention", channel: ["id": channel, "workspace_id": ws, "kind": "channel"],
                                                      message: (try? JSONSerialization.jsonObject(with: messageData)) ?? [:]))
            }
            if path.hasSuffix("/agent-notifications/\(notification)/ack") {
                seen.ack(req.body)
                return .json(200, ["notification_id": notification, "outcome": "handled"])
            }
            return .json(404, ["error": "not_found", "path": path])
        }

        let binding = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: [owner]))
        let admitted = try await engine.pollAndAdmit(binding: binding)

        XCTAssertEqual(admitted, 1, "The owner's first signed mention after enrolment becomes a job.")
        XCTAssertEqual(seen.pollCursor, binding.cursor, "The first poll starts at the subscription's cursor.")
        XCTAssertEqual(seen.ack?["subscription_id"] as? String, binding.subscriptionId)
        XCTAssertEqual(seen.ack?["outcome"] as? String, "handled")
        XCTAssertEqual(try engine.db.listJobs(limit: 5).count, 1)
        XCTAssertEqual(try engine.db.listBindings().first?.cursor, "after-1")
    }

    func testHealthFromAHelperBeforeBuildReportingDecodesWithoutBuild() throws {
        let old = #"{"ok":true,"version":"1.1.0","pid":1,"agentNpub":"npub1a","desiredState":"enabled","connectionState":"connected","internetAllowed":false,"internetMode":"off","providerMode":"managed_tinfoil","modelId":"m","enrolledWorkspaceCount":0,"uncertainOutboxCount":0,"interruptedJobCount":0,"updatedAt":"2026-12-12T00:00:00Z"}"#
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let health = try decoder.decode(AgentHealthSnapshot.self, from: Data(old.utf8))
        XCTAssertNil(health.build, "The app treats a helper that reports no build as stale and replaces it.")
        XCTAssertEqual(LocalAgentHostEngine.hostVersion.compare(health.version, options: .numeric), .orderedDescending)
        // Helpers from builds 248 (1.2.0) and 249 (1.3.0) behave differently, so this version must replace them too.
        XCTAssertEqual(LocalAgentHostEngine.hostVersion.compare("1.2.0", options: .numeric), .orderedDescending)
        XCTAssertEqual(LocalAgentHostEngine.hostVersion.compare("1.3.0", options: .numeric), .orderedDescending)
        XCTAssertEqual(LocalAgentHostEngine.hostVersion.compare("1.4.0", options: .numeric), .orderedDescending)
    }

    func testRevokedConsumerFailsClosedUntilTheOwnerRemovesTheEnrolment() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let first = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        subs.revoke(consumerId: first.consumerId)
        do {
            _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
            XCTFail("A revoked consumer is never replaced silently.")
        } catch LocalAgentError.subscriptionRevoked(let workspaceId) {
            XCTAssertEqual(workspaceId, ws)
        }
        XCTAssertEqual(subs.subscriptionCount, 1, "No new consumer is minted.")
        XCTAssertEqual(try engine.db.listBindings(), [first], "The saved binding is left exactly as it was.")

        // The owner's explicit Remove forgets the consumer; enrolling again then starts a new one.
        try await engine.revokeWorkspaceEnrollment(bindingId: first.id)
        let fresh = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        XCTAssertNotEqual(fresh.consumerId, first.consumerId)
        XCTAssertEqual(fresh.cursor, "\(fresh.subscriptionId!)~fresh")
        XCTAssertEqual(subs.subscriptionCount, 2)
    }

    func testRecoveryWithRetentionGapResumesAtTowersRecoveryCursor() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let first = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        // Polling later found the stored cursor below the retention floor.
        try engine.db.updateBindingCursor(id: first.id, cursor: "expired-cursor", gap: "recovery-from-409")
        subs.recoveryGap = ["code": "cursor_gap", "from_seq": 3, "through_seq": 8, "recovery_seq": 8]
        let recovered = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))

        XCTAssertEqual(recovered.cursor, "\(first.subscriptionId!)~recovery-floor")
        XCTAssertEqual(recovered.cursorGap, "notifications 3-8 expired before delivery", "The skipped range stays visible.")
        XCTAssertEqual(recovered.subscriptionId, first.subscriptionId)
        XCTAssertEqual(try engine.db.listBindings().first?.cursor, recovered.cursor)
    }

    func testReEnrolKeepsACursorAPollAdvancedMeanwhile() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let first = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        let db = engine.db, id = first.id
        subs.duringRecovery = { try? db.updateBindingCursor(id: id, cursor: "advanced-by-poll") }
        let again = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))

        XCTAssertEqual(again.cursor, "advanced-by-poll", "Re-enrolling never rewinds a cursor that moved during the request.")
        XCTAssertEqual(try engine.db.listBindings().first?.cursor, "advanced-by-poll")
    }

    func testChangingDefaultAppPreservesWorkspaceConsumerButInvalidatesOldAuthority() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()

        let a = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        var other = request(server.baseURL, ws, agent, trusted: ["npub1owner"]); other.appNpub = "npub1otherapp"
        let b = try await engine.enrollWorkspace(other)
        let again = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))

        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(a.consumerId, b.consumerId)
        XCTAssertEqual(b.appNpub, other.appNpub)
        XCTAssertFalse(a.sameAuthority(as: b))
        XCTAssertEqual(again.appNpub, a.appNpub)
        XCTAssertEqual(again.id, a.id)
        XCTAssertEqual(again.consumerId, a.consumerId)
        XCTAssertEqual(try engine.db.listBindings().count, 1)
    }

    /// A Tower intake fake: one page of envelopes, a context per notification id, and the recorded acks.
    private final class Intake: @unchecked Sendable {
        private let lock = NSLock()
        private var acks: [(id: String, outcome: String, code: String?)] = []
        func ack(_ id: String, _ body: Data) {
            let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            lock.lock(); defer { lock.unlock() }; acks.append((id, o["outcome"] as? String ?? "", o["code"] as? String))
        }
        var recorded: [(id: String, outcome: String, code: String?)] { lock.lock(); defer { lock.unlock() }; return acks }
    }

    private func runIntake(_ engine: LocalAgentHostEngine, workspaceId: String, owner: String,
                           envelopes: [[String: Any]], contexts: [String: Data]) async throws -> (admitted: Int, acks: [(id: String, outcome: String, code: String?)]) {
        let agent = engine.identity.npub
        let intake = Intake(), subs = FakeSubscriptions()
        let page = try JSONSerialization.data(withJSONObject: ["has_more": false, "next_cursor": "after", "notifications": envelopes])
        let server = try LocalHTTPTestServer { req in
            let path = req.pathAndQuery.split(separator: "?").first.map(String.init) ?? req.pathAndQuery
            if path.hasSuffix("/sync-encryption") { return .json(200, ["enabled": false]) }
            if path.hasSuffix("/me") { return .json(200, ["actor": ["npub": agent, "kind": "agent"]]) }
            if path.hasSuffix("/access-profile") { return .json(200, ["actor_npub": agent, "profile": "notification_only"]) }
            if path.hasSuffix("/subscriptions") {
                let consumer = ((try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any])?["consumer_id"] as? String ?? ""
                let answer = subs.handle(consumerId: consumer, recipient: agent)
                return .json(answer.status, answer.body)
            }
            if path.hasSuffix("/agent-notifications"), req.pathAndQuery.hasSuffix("&limit=1") { return testProbe(req.pathAndQuery) }
            if path.hasSuffix("/agent-notifications"), req.method == "GET" { return .json(200, (try? JSONSerialization.jsonObject(with: page)) ?? [:]) }
            let parts = path.split(separator: "/").map(String.init)
            if path.hasSuffix("/context"), let id = parts.dropLast().last, let data = contexts[id] {
                return .json(200, (try? JSONSerialization.jsonObject(with: data)) ?? [:])
            }
            if path.hasSuffix("/ack"), let id = parts.dropLast().last { intake.ack(id, req.body); return .json(200, ["outcome": "ok"]) }
            return .json(404, ["error": "not_found", "path": path])
        }
        let binding = try await engine.enrollWorkspace(request(server.baseURL, workspaceId, agent, trusted: [owner]))
        let admitted = try await engine.pollAndAdmit(binding: binding)
        return (admitted, intake.recorded)
    }

    private func envelope(_ id: String, kind: String, type: String, sourceId: String, channel: String, thread: Any = NSNull(), task: Any = NSNull(), author: String) -> [String: Any] {
        ["id": id, "seq": 1, "kind": kind, "reason": "canonical_mention", "state": "active",
         "source": ["type": type, "id": sourceId, "version": 1, "channel_id": channel, "thread_id": thread, "task_id": task, "doc_id": NSNull()],
         "author_npub": author, "occurred_at": "2026-12-12T02:00:00.000Z", "origin_notification_id": NSNull()]
    }

    func testNullThreadDecodesButIsNeverAdmitted() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let ownerScalar = Data(repeating: 9, count: 32)
        let owner = NostrKeys.npub(publicKeyHex: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: ownerScalar).xonly.bytes).hexString)!
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased(), messageId = UUID().uuidString.lowercased()
        let notification = UUID().uuidString.lowercased()
        // A correctly signed mention that Tower serves with thread_id null (no reply route).
        var message = try makeSignedChatMessage(authorScalar: ownerScalar, workspaceId: ws, channelId: channel, threadId: "unused", messageId: messageId,
                                                body: "@[A](mention:agent:\(agent)) go", mentionedAgentNpub: agent, rootWithoutThreadTag: true)
        message["thread_id"] = NSNull(); message["thread_source_message_id"] = NSNull()
        var context = towerMessageContext(id: notification, kind: "chat_mention", channel: ["id": channel, "workspace_id": ws, "kind": "channel"], message: message, window: [message])
        context["thread"] = NSNull()
        let decoded = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject: context))
        XCTAssertNil(decoded.trigger_message?.thread_id)
        XCTAssertEqual(decoded.transcript?.count, 1, "A null-thread row in the window does not fail the whole context.")
        guard case .failure = InstructionVerifier.verifyChatTrigger(message: decoded.trigger_message!, channel: decoded.channel, expectedWorkspaceId: ws,
                                                                     agentNpub: agent, trustedAuthors: [owner], allowUnmentionedDirect: false) else {
            return XCTFail("A trigger without a thread route is refused even with a valid signature.")
        }

        let result = try await runIntake(engine, workspaceId: ws, owner: owner,
                                         envelopes: [envelope(notification, kind: "chat_mention", type: "message", sourceId: messageId, channel: channel, author: owner)],
                                         contexts: [notification: try JSONSerialization.data(withJSONObject: context)])
        XCTAssertEqual(result.admitted, 0)
        XCTAssertEqual(result.acks.map(\.outcome), ["suppressed"])
        XCTAssertEqual(result.acks.first?.code, "invalid_instruction")
        XCTAssertTrue(try engine.db.listJobs(limit: 5).isEmpty)
    }

    func testTaskCommentAndTaskMentionAreSuppressedNotRunAsAssignments() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let owner = "npub1owner"
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased(), task = UUID().uuidString.lowercased()
        let commentNote = UUID().uuidString.lowercased(), mentionNote = UUID().uuidString.lowercased()
        let assignedTask: [String: Any] = ["id": task, "workspace_id": ws, "channel_id": channel, "scope_id": UUID().uuidString.lowercased(), "title": "T",
                                           "description": "d", "state": "ready", "priority": NSNull(), "assigned_to_npub": agent, "row_version": 1]
        var commentContext = towerTaskContext(id: commentNote, author: owner, channel: ["id": channel, "workspace_id": ws, "kind": "channel"], task: assignedTask)
        commentContext["trigger"] = ["type": "task_comment", "task": assignedTask,
                                     "comment": ["id": UUID().uuidString.lowercased(), "body": "@agent please", "author_npub": owner, "mentions": [], "created_at": "2026-12-12T02:00:00.000Z"]]
        var mentionContext = towerTaskContext(id: mentionNote, author: owner, channel: ["id": channel, "workspace_id": ws, "kind": "channel"], task: assignedTask)
        mentionContext["notification"] = envelope(mentionNote, kind: "task_mention", type: "task", sourceId: task, channel: channel, task: task, author: owner)

        let decoded = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject: commentContext))
        XCTAssertEqual(decoded.trigger.type, "task_comment")
        XCTAssertNil(decoded.trigger_task)

        let result = try await runIntake(engine, workspaceId: ws, owner: owner, envelopes: [
            envelope(commentNote, kind: "task_comment_mention", type: "task_comment", sourceId: UUID().uuidString.lowercased(), channel: channel, task: task, author: owner),
            envelope(mentionNote, kind: "task_mention", type: "task", sourceId: task, channel: channel, task: task, author: owner),
        ], contexts: [commentNote: try JSONSerialization.data(withJSONObject: commentContext), mentionNote: try JSONSerialization.data(withJSONObject: mentionContext)])
        XCTAssertEqual(result.admitted, 0)
        XCTAssertEqual(result.acks.map(\.outcome), ["suppressed", "suppressed"])
        XCTAssertEqual(Set(result.acks.compactMap(\.code)), ["unsupported_kind"])
        XCTAssertTrue(try engine.db.listJobs(limit: 5).isEmpty, "Neither runs the task the agent is assigned to.")
    }

    func testEnrolmentPreservesAgentProfileProviderGrantFoldersAndInternet() async throws {
        let (engine, root) = try makeEngine(); defer { try? FileManager.default.removeItem(at: root) }
        let agent = engine.identity.npub
        let subs = FakeSubscriptions()
        let server = try makeServer(agentNpub: { agent }, subs: subs)
        let ws = UUID().uuidString.lowercased()
        let folder = root.appendingPathComponent("code", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let profile = try engine.identity.signProfile(content: LocalAgentProfile(name: "Socrates", about: "Mac agent").merging(into: "{}"), createdAt: 1_800_000_000)
        try engine.db.saveJSON(profile, key: "nostr_profile_event")
        try await engine.setProviderConfig(ProviderConfiguration(mode: .managedTinfoil, modelId: ProviderConfiguration.managedDefault.modelId,
                                                           tinfoilRelayOrigin: "https://relay.example", tinfoilGrantId: "grant-123", tinfoilPayerAccountId: "acct-9"))
        try await engine.setFolderGrants([FolderGrant(path: folder.path, mode: .readWrite)])
        _ = try await engine.setInternetPermission(.hours24)
        func snapshot() throws -> (String, String?, ProviderConfiguration, [FolderGrant], InternetPermissionMode) {
            (engine.identity.npub, try engine.db.loadJSON(NostrEvent.self, key: "nostr_profile_event").map { "\($0.id)|\($0.sig)|\($0.content)" },
             try engine.db.providerConfig(), try engine.db.folderGrants(), try engine.db.internetGrant().mode)
        }
        let before = try snapshot()

        let first = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"]))
        subs.revoke(consumerId: first.consumerId)
        do { _ = try await engine.enrollWorkspace(request(server.baseURL, ws, agent, trusted: ["npub1owner"])); XCTFail("revoked") } catch {}

        let after = try snapshot()
        XCTAssertEqual(after.0, before.0, "Same agent key.")
        XCTAssertEqual(after.1, before.1, "Same saved Nostr profile (name Socrates).")
        let savedName = try await engine.savedProfile()?.name
        XCTAssertEqual(savedName, "Socrates")
        XCTAssertEqual(after.2, before.2, "Same provider and spending grant.")
        XCTAssertEqual(after.2.tinfoilGrantId, "grant-123")
        XCTAssertEqual(after.3, before.3, "Same folder grants.")
        XCTAssertEqual(after.4, before.4, "Same internet permission.")
    }

    func testChatSnapshotsUseOnlyMatchingSourceAndBoundHistory() throws {
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased()
        let thread = UUID().uuidString.lowercased(), scope = UUID().uuidString.lowercased()
        let message = try makeSignedChatMessage(authorScalar: Data(repeating: 7, count: 32), workspaceId: ws,
                                                channelId: channel, threadId: thread, body: "current", mentionedAgentNpub: "npub1agent")
        let rows = (0..<25).map { index in
            message.merging(["id": "old-\(index)", "body": "history-\(index)"]) { _, new in new }
        }
        var payload = towerMessageContext(id: "n1", kind: "chat_mention", channel: ["id": channel], message: message, window: rows)
        payload["thread"] = ["id": thread, "title": "A \"title\""]
        func snapshot(_ descriptor: [String: Any]?, expected: String) throws -> [String: String] {
            payload["channel"] = descriptor
            let context = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject: payload))
            let dispatch = try LocalAgentHostEngine.chatDispatch(context, message: XCTUnwrap(context.trigger_message), threadId: thread)
            XCTAssertEqual(dispatch.prompt.components(separatedBy: "history-").count, 21)
            XCTAssertTrue(dispatch.prompt.contains("history-24"))
            let header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(dispatch.metadata.utf8)) as? [String: Any])
            XCTAssertEqual(header["channel_context"] as? String, expected)
            return try XCTUnwrap(header["source"] as? [String: String])
        }
        var descriptor: [String: Any] = ["id": channel, "scope_id": scope, "name": "Features", "metadata": ["basePrompt": "legacy"]]
        let source = try snapshot(descriptor, expected: "legacy")
        XCTAssertEqual(source["scope_id"], scope)
        XCTAssertEqual(source["thread_title"], "A \"title\"")
        XCTAssertEqual(source["workspace_id"], ws)
        descriptor["agent_chat"] = ["context_prompt": "changed"]
        _ = try snapshot(descriptor, expected: "changed")
        descriptor["agent_chat"] = ["context_prompt": " "]
        _ = try snapshot(descriptor, expected: "")
        payload["thread"] = nil
        let missing = try snapshot(nil, expected: "")
        XCTAssertEqual(Set(missing.keys), ["workspace_id", "channel_id", "thread_id", "trigger_message_id"])
    }

    func testTowerContextShapesHydrateMessageAndTaskTriggers() throws {
        let ws = UUID().uuidString.lowercased(), channel = UUID().uuidString.lowercased(), thread = UUID().uuidString.lowercased()
        let message = try makeSignedChatMessage(authorScalar: Data(repeating: 7, count: 32), workspaceId: ws, channelId: channel, threadId: thread,
                                                body: "@[Mac](mention:agent:npub1agent) hi", mentionedAgentNpub: "npub1agent")
        let messageContext = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject:
            towerMessageContext(id: "n1", kind: "chat_mention", channel: ["id": channel, "workspace_id": ws, "kind": "channel"], message: message, window: [message])))
        XCTAssertEqual(messageContext.trigger_message?.thread_id, thread)
        XCTAssertEqual(messageContext.transcript?.count, 1)
        XCTAssertEqual(messageContext.kind, "chat_mention")
        XCTAssertNil(messageContext.trigger_task)

        let task = UUID().uuidString.lowercased()
        let taskContext = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject:
            towerTaskContext(id: "n2", author: "npub1owner", channel: ["id": channel, "workspace_id": ws, "kind": "channel"], task: [
                "id": task, "workspace_id": ws, "channel_id": channel, "title": "T", "description": NSNull(), "state": "ready", "priority": NSNull(),
                "assigned_to_npub": "npub1agent", "row_version": 2])))
        XCTAssertEqual(taskContext.trigger_task?.id, task)
        XCTAssertNil(taskContext.trigger_task?.created_by_actor_npub, "Tower's task context names no creator.")
        XCTAssertEqual(taskContext.notification?.author_npub, "npub1owner")
        guard case .success = InstructionVerifier.verifyTaskTrigger(task: taskContext.trigger_task!, authorNpub: taskContext.notification?.author_npub,
                                                                     expectedWorkspaceId: ws, agentNpub: "npub1agent", trustedAuthors: ["npub1owner"]) else {
            return XCTFail("An assignment by a trusted author is admitted.")
        }
        guard case .failure = InstructionVerifier.verifyTaskTrigger(task: taskContext.trigger_task!, authorNpub: "npub1stranger",
                                                                     expectedWorkspaceId: ws, agentNpub: "npub1agent", trustedAuthors: ["npub1owner"]) else {
            return XCTFail("An assignment by an untrusted author is refused.")
        }

        for (author, trusted) in [("npub1owner", Set<String>()), ("npub1agent", ["npub1agent"])] {
            guard case .failure = InstructionVerifier.verifyTaskTrigger(task: taskContext.trigger_task!, authorNpub: author,
                expectedWorkspaceId: ws, agentNpub: "npub1agent", trustedAuthors: trusted) else {
                return XCTFail("Empty trust and self instructions must fail closed.")
            }
        }

        // Invocation triggers carry a reduced task; they decode without a task trigger instead of failing the whole context.
        var invocation = towerTaskContext(id: "n3", author: "npub1owner", channel: ["id": channel, "workspace_id": ws, "kind": "channel"], task: ["id": task])
        invocation["trigger"] = ["type": "invocation", "invocation": ["id": task, "prompt": "p"], "document": NSNull(), "task": ["id": task, "title": "T", "description": NSNull(), "state": "ready"]]
        let invocationContext = try JSONDecoder().decode(NotificationContextPayload.self, from: JSONSerialization.data(withJSONObject: invocation))
        XCTAssertNil(invocationContext.trigger_task)
        XCTAssertNil(invocationContext.trigger_message)
    }
}
