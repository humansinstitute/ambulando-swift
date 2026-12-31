import CryptoKit
import Darwin
import Foundation
import Security

/// Routing snapshot for one launched CLI session, taken at job admission.
/// Channel, thread and task are reply defaults. They grant nothing.
public struct HostBridgeContext: Codable, Sendable, Equatable {
    public var origin: String?
    public var workspace_id: String?
    public var app_npub: String?
    public var scope_id: String?
    public var channel_id: String?
    public var thread_id: String?
    public var task_id: String?
    public var trigger_message_id: String?
    public var job_id: String
    public var job_kind: String
    public var routine_id: String?
    public var version_id: String?
    public var occurrence_id: String?
    public var step_key: String?
    public var attempt_id: String?
    public var attempt_no: Int?
    public var upstream_steps: [String]?
    public var repair_only: Bool?

    public init(origin: String? = nil, workspace_id: String? = nil, app_npub: String? = nil, scope_id: String? = nil,
                channel_id: String? = nil, thread_id: String? = nil, task_id: String? = nil,
                trigger_message_id: String? = nil, job_id: String, job_kind: String,
                routine_id: String? = nil, version_id: String? = nil, occurrence_id: String? = nil,
                step_key: String? = nil, attempt_id: String? = nil, attempt_no: Int? = nil,
                upstream_steps: [String]? = nil, repair_only: Bool? = nil) {
        self.origin = origin
        self.workspace_id = workspace_id
        self.app_npub = app_npub
        self.scope_id = scope_id
        self.channel_id = channel_id
        self.thread_id = thread_id
        self.task_id = task_id
        self.trigger_message_id = trigger_message_id
        self.job_id = job_id
        self.job_kind = job_kind
        self.routine_id = routine_id
        self.version_id = version_id
        self.occurrence_id = occurrence_id
        self.step_key = step_key
        self.attempt_id = attempt_id
        self.attempt_no = attempt_no
        self.upstream_steps = upstream_steps
        self.repair_only = repair_only
    }

    /// Builds the snapshot from a stored job trigger and its admitted binding. Values that
    /// are not lowercase UUIDs are dropped rather than passed to the CLI.
    static func from(job: LocalAgentJob, trigger: [String: String]?, binding: WorkspaceEnrollmentBinding?) -> Self {
        func uuid(_ value: String?) -> String? { value.flatMap { isLowercaseUUID($0) ? $0 : nil } }
        var scope: String?
        if let raw = trigger?["dispatch_metadata"],
           let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           let source = object["source"] as? [String: Any] {
            scope = uuid(source["scope_id"] as? String)
        }
        return .init(origin: binding?.origin, workspace_id: binding?.workspaceId, app_npub: binding?.defaultAppNpub,
                     scope_id: scope, channel_id: uuid(trigger?["channel_id"]), thread_id: uuid(trigger?["thread_id"]),
                     task_id: uuid(trigger?["task_id"]), trigger_message_id: uuid(trigger?["message_id"]),
                     job_id: job.id, job_kind: job.kind)
    }
}

/// `ambulando.host-bridge.v1`: lets an `ambulando-cli` started inside a helper-launched CLI job
/// act as that local agent. The helper keeps every key. Signing is limited to structured operations. See docs/mac-cli-host-bridge.md.
public final class HostLaunchBridge: @unchecked Sendable {
    public static let shared = HostLaunchBridge()
    public static let version = 1
    static let maxFrame = 1_048_576

    /// The agent identity and the helper's own signing policy for the job's binding.
    public struct Signer: Sendable {
        let identity: LocalAgentIdentity
        var stepExchange: (@Sendable (Data) async throws -> Data)? = nil
        let policy: AgentSigningPolicy
        public init(identity: LocalAgentIdentity, policy: AgentSigningPolicy) {
            self.identity = identity
            self.policy = policy
        }
    }

    /// Maximum distance between a requested `created_at` and the helper clock.
    static let maxSkew: Int64 = 60

    struct Root: Equatable { let pid: pid_t; let start: UInt64 }

    final class Session: @unchecked Sendable {
        let context: HostBridgeContext
        let agentId: String
        let agentNpub: String
        let sign: Signer?
        let authorized: @Sendable () -> Bool
        var noteSigner: Signer? {
            guard let sign, sign.identity.npub == agentNpub, context.repair_only != true,
                  let workspace = context.workspace_id, sign.policy.allowedWorkspaces == [workspace],
                  let origin = context.origin, let url = URL(string: origin),
                  let normalized = try? AgentSigningPolicy.normalizedOrigin(url),
                  sign.policy.allowedNStackOrigins == [normalized] else { return nil }
            return sign
        }
        var root: Root?
        init(context: HostBridgeContext, agentId: String, agentNpub: String, sign: Signer?,
             authorized: @escaping @Sendable () -> Bool) {
            self.context = context
            self.agentId = agentId
            self.agentNpub = agentNpub
            self.sign = sign
            self.authorized = authorized
        }
    }

    /// One job's session. Close it when the launched process finishes.
    public final class Lease: @unchecked Sendable {
        public let environment: [String: String]
        private let key: String
        private weak var bridge: HostLaunchBridge?
        init(environment: [String: String], key: String, bridge: HostLaunchBridge) {
            self.environment = environment
            self.key = key
            self.bridge = bridge
        }
        /// Binds the session to the launched root process. Until then every request fails.
        public func attach(pid: pid_t) { bridge?.attach(key: key, pid: pid) }
        public func close() { bridge?.revoke(key: key) }
        deinit { close() }
    }

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private weak var reviewRegistry: LocalAgentRegistry?
    private var store: LocalAgentSecretStore?
    private var listener: Int32 = -1
    public private(set) var socketPath: String?

    typealias Approval = @Sendable (String, String) -> Bool
    typealias Delivery = @Sendable (NostrEvent, URL, @escaping @Sendable () -> Bool) async -> Bool
    private let approve: Approval
    private let deliver: Delivery
    private let prompt = DispatchSemaphore(value: 1)

    typealias NoteSigning = @Sendable (LocalAgentIdentity, String) throws -> NostrEvent
    private let signNote: NoteSigning

    init(approve: @escaping Approval, deliver: @escaping Delivery,
         signNote: @escaping NoteSigning = { try $0.signPublicNote(content: $1) }) {
        self.signNote = signNote
        self.approve = approve
        self.deliver = deliver
    }

    public convenience init() {
        self.init(approve: { npub, content in
            var response: CFOptionFlags = 0
            let destinations = LocalAgentProfileRelays.urls.map(\.absoluteString).joined(separator: ", ")
            let detail = "Bot \(npub)\n\(destinations)\n\nExact note (quoted)\n\(content.debugDescription)"
            let status = CFUserNotificationDisplayAlert(20, 0, nil, nil, nil,
                "Publish this bot note publicly on Nostr?" as CFString, detail as CFString,
                "Cancel" as CFString, "Publish once" as CFString, nil, &response)
            return status == 0 && response == kCFUserNotificationAlternateResponse
        }, deliver: { event, url, valid in
            await LocalAgentProfileRelays().sendNote(event, to: url, valid: valid)
        })
    }

    // MARK: Listener

    /// Per-user temporary directory, outside the helper private root that Seatbelt denies to CLIs.
    public static func defaultDirectory() -> URL {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = buffer.withUnsafeMutableBufferPointer { raw in
            raw.withMemoryRebound(to: CChar.self) { confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) }
        }
        let base = (1...buffer.count).contains(length)
            ? String(decoding: buffer.prefix(length - 1), as: UTF8.self) : NSTemporaryDirectory()
        return URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent("ambulando-host", isDirectory: true)
    }

    /// Opens the listening socket. `store` is the helper vault holding the routine installation key.
    public func listen(directory: URL = HostLaunchBridge.defaultDirectory(), store: LocalAgentSecretStore, registry: LocalAgentRegistry? = nil) throws {
        let dir = directory.path
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { throw LocalAgentError.message("Host bridge directory unavailable.") }
        var info = stat()
        guard lstat(dir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else {
            throw LocalAgentError.message("Host bridge directory is not private to this user.")
        }
        let fd = try AgentKeyChannel.socketAt(directory, server: true, name: "bridge.sock")
        lock.lock()
        if listener >= 0 { Darwin.close(listener) }
        listener = fd
        self.store = store
        reviewRegistry = registry
        socketPath = directory.appendingPathComponent("bridge.sock").path
        lock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "ambulando.host-bridge"
        thread.start()
    }

    public func stop() {
        lock.lock()
        if listener >= 0 { Darwin.close(listener) }
        listener = -1
        if let socketPath { unlink(socketPath) }
        socketPath = nil
        sessions.removeAll()
        lock.unlock()
    }

    private func acceptLoop(_ fd: Int32) {
        let slots = DispatchSemaphore(value: 16)
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            guard slots.wait(timeout: .now()) == .success else { Darwin.close(client); continue }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { Darwin.close(client); slots.signal() }
                serve(client)
            }
        }
    }

    private func serve(_ fd: Int32) {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let response: [String: Any]
        if let peer = Self.peer(fd) {
            if let request = try? Self.readFrame(fd) {
                response = respond(to: request, peerUID: peer.uid, peerPID: peer.pid, socket: fd)
            } else {
                response = Self.failure("bad_request", "Unreadable request frame.")
            }
        } else {
            response = Self.failure("unauthenticated", "Peer credentials unavailable.")
        }
        if let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes]) {
            try? Self.writeFrame(fd, data)
        }
    }

    // MARK: Sessions

    /// Creates a session for one CLI job. Returns nil when the bridge is not listening.
    public func open(context: HostBridgeContext, agentId: String, agentNpub: String, sign: Signer?,
                     authorized: @escaping @Sendable () -> Bool) -> Lease? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let key = SHA256Hex.of(token)
        lock.lock()
        defer { lock.unlock() }
        guard let socketPath else { return nil }
        sessions[key] = Session(context: context, agentId: agentId, agentNpub: agentNpub, sign: sign, authorized: authorized)
        return Lease(environment: ["AMBULANDO_HOST_BRIDGE": "v\(Self.version)", "AMBULANDO_HOST_SOCKET": socketPath,
                                   "AMBULANDO_HOST_SESSION": token, "AMBULANDO_AGENT_NPUB": agentNpub],
                     key: key, bridge: self)
    }

    func attach(key: String, pid: pid_t) {
        guard let start = Self.processInfo(pid)?.start else { return }
        lock.lock()
        sessions[key]?.root = Root(pid: pid, start: start)
        lock.unlock()
    }

    func revoke(key: String) {
        lock.lock()
        sessions[key] = nil
        lock.unlock()
    }

    var activeSessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    // MARK: Request handling

    func respond(to request: [String: Any], peerUID: uid_t, peerPID: pid_t, socket: Int32? = nil) -> [String: Any] {
        guard request["v"] as? Int == Self.version else { return Self.failure("bad_request", "Unsupported bridge version.") }
        guard peerUID == geteuid(), let token = request["session"] as? String, token.count == 43 else {
            return Self.failure("unauthenticated", "Bridge session not recognized.")
        }
        lock.lock()
        let session = sessions[SHA256Hex.of(token)]
        let store = self.store
        lock.unlock()
        guard let session, let root = session.root, Self.descends(peerPID, from: root) else {
            return Self.failure("unauthenticated", "Bridge session not recognized.")
        }
        guard session.authorized() else { return Self.failure("session_expired", "This job no longer has workspace access.") }
        switch request["op"] as? String {
        case "nostr_publish":
            guard Set(request.keys) == ["v", "session", "op", "content"],
                  let version = request["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                  let content = request["content"] as? String, content.utf8.count <= 4096,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Self.failure("bad_request", "Expected only a nonempty note of up to 4096 bytes.")
            }
            guard let socket, let signer = session.noteSigner, let start = Self.processInfo(peerPID)?.start,
                  prompt.wait(timeout: .now()) == .success else {
                return Self.failure("operation_denied", "Publishing unavailable.")
            }
            defer { prompt.signal() }
            let key = SHA256Hex.of(token)
            let valid: @Sendable () -> Bool = { [self] in
                lock.withLock { sessions[key] === session && session.root == root }
                    && Self.processInfo(peerPID)?.start == start && Self.descends(peerPID, from: root)
                    && session.authorized() && Self.awaitingReply(socket)
            }
            guard valid(), approve(session.agentNpub, content), valid(),
                  let event = try? signNote(signer.identity, content) else {
                return Self.failure("operation_denied", "No current approval to publish.")
            }
            let reply = StepReply()
            Task.detached { [deliver] in
                defer { reply.done.signal() }
                await withTaskGroup(of: String?.self) { group in
                    for url in LocalAgentProfileRelays.urls {
                        group.addTask {
                            guard valid(), await deliver(event, url, valid) else { return nil }
                            return url.absoluteString
                        }
                    }
                    for await url in group { if let url { reply.relays.append(url) } }
                }
            }
            reply.done.wait()
            guard !reply.relays.isEmpty, valid() else {
                return Self.failure("publish_unconfirmed", "Publication unconfirmed.")
            }
            return ["v": Self.version, "ok": true, "result": ["event_id": event.id, "relays": reply.relays.sorted()] as [String: Any]]
        case "session_review":
            guard Set(request.keys) == ["v", "session", "op", "message_id"],
                  let id = request["message_id"] as? String, isLowercaseUUID(id),
                  session.noteSigner != nil, session.context.job_kind == "chat",
                  let registry = lock.withLock({ reviewRegistry }) else {
                return Self.failure("operation_denied", "Session unavailable.")
            }
            let reply = StepReply()
            let key = SHA256Hex.of(token)
            let task = Task.detached {
                defer { reply.done.signal() }
                reply.data = try? await registry.reviewSession(session, message: id)
            }
            guard reply.done.wait(timeout: .now() + 12) == .success,
                  lock.withLock({ sessions[key] === session }), session.authorized(),
                  let bytes = reply.data, bytes.count < Self.maxFrame - 1024,
                  let result = try? JSONSerialization.jsonObject(with: bytes) else {
                task.cancel()
                return Self.failure("operation_denied", "Session unavailable.")
            }
            return ["v": Self.version, "ok": true, "result": result]
        case "hello":
            return hello(session, store: store)
        case "quick_data":
            let key = SHA256Hex.of(token)
            let valid: @Sendable () -> Bool = { [self] in
                lock.withLock { sessions[key] === session } && session.authorized()
            }
            guard let (bridge, body) = try? DocumentUpdate.quickData(request, session: session, valid: valid) else {
                return Self.failure("operation_denied", "Invalid Quick Data request.")
            }
            let reply = StepReply()
            let task = Task.detached {
                defer { reply.done.signal() }
                reply.data = Data((await bridge.handle(body)).utf8)
            }
            guard reply.done.wait(timeout: .now() + 30) == .success, valid(),
                  let bytes = reply.data, bytes.count < Self.maxFrame - 1024,
                  let result = try? JSONSerialization.jsonObject(with: bytes) else {
                task.cancel()
                return Self.failure("quick_data_unavailable", "Refresh before retrying.")
            }
            return ["v": Self.version, "ok": true, "result": result]
        case "doc_update", "content_create":
            let key = SHA256Hex.of(token)
            return DocumentUpdate.run(request, session: session) {
                self.lock.withLock { self.sessions[key] === session } && session.authorized()
            }
        case "routine_step_data":
            guard session.context.job_kind == "routine", let exchange = session.sign?.stepExchange,
                  let encoded = request["body_base64"] as? String, let bytes = Data(base64Encoded: encoded),
                  Self.permitsStepBody(bytes, context: session.context)
            else { return Self.failure("operation_denied", "Expected an attempt-bound request.") }
            // Only the bounded socket worker waits. Network work runs on the executor.
            let reply = StepReply()
            let key = SHA256Hex.of(token)
            Task.detached { [self] in
                defer { reply.done.signal() }
                guard lock.withLock({ sessions[key] === session }), session.authorized() else { return }
                do { reply.data = try await exchange(bytes) }
                catch let error as StepConflict { reply.conflict = error.revision }
                catch {}
            }
            reply.done.wait()
            guard lock.withLock({ sessions[key] === session }), session.authorized() else {
                return Self.failure("session_expired", "Routine attempt ended.")
            }
            if let revision = reply.conflict {
                var error = Self.failure("step_data_conflict", "Step data changed.")
                error["current_revision"] = revision
                return error
            }
            guard let data = reply.data, let result = try? JSONSerialization.jsonObject(with: data) as? RoutineObject
            else { return Self.failure("step_data_unavailable", "Step data unavailable.") }
            return ["v": Self.version, "ok": true, "result": result]
        case "sign_nip98":
            return signNIP98(session, request, token: token)
        case "sign_message":
            return signMessage(session, request)
        default:
            return Self.failure("unsupported_op", "Unsupported bridge operation.")
        }
    }

    private func hello(_ session: Session, store: LocalAgentSecretStore?) -> [String: Any] {
        var response: [String: Any] = ["v": Self.version, "ok": true,
                                       "agent": ["id": session.agentId, "npub": session.agentNpub],
                                       "operations": Self.operations + (session.noteSigner == nil ? [] : ["nostr_publish", "doc_update", "content_create", "quick_data"]) + (session.sign?.stepExchange == nil ? [] : ["routine_step_data"]), "expires_at": NSNull()]
        if session.context.job_kind == "chat", session.noteSigner != nil,
           lock.withLock({ reviewRegistry != nil }), var ops = response["operations"] as? [String] {
            ops.append("session_review")
            response["operations"] = ops
        }
        if let data = try? JSONEncoder().encode(session.context),
           let context = try? JSONSerialization.jsonObject(with: data) {
            response["context"] = context
        }
        // The routine installation key is this Mac's device identity. Reuse the pinned key
        // and create it once only if it has never existed. Never sign with it here.
        do {
            guard let store else { throw RoutineError.unsupportedAuthority }
            let machine = try Self.deviceLock.withLock { try RoutineMachine(store: store) }
            guard let npub = NostrKeys.npub(publicKeyHex: machine.publicKey) else { throw RoutineError.unsupportedAuthority }
            response["device"] = ["npub": npub, "fingerprint": machine.fingerprint]
        } catch {
            response["device_error"] = "device_unavailable"
        }
        return response
    }

    static let deviceLock = NSLock()
    static let methods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE"]
    static let operations = ["hello", "sign_nip98", "sign_message"]

    /// Requested event time as an integer within `maxSkew` of now.
    static func createdAt(_ value: Any?, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let exact = Int64(exactly: number.doubleValue), abs(exact - now) <= maxSkew else { return nil }
        return exact
    }

    static func hex64(_ value: Any?) -> String?? {
        switch value {
        case nil, is NSNull: return .some(nil)
        case let text as String where text.wholeMatch(of: /[0-9a-f]{64}/) != nil: return .some(text)
        default: return nil
        }
    }

    static func permitsStepBody(_ bytes: Data, context: HostBridgeContext) -> Bool {
        guard bytes.first == 123, bytes.last == 125, !bytes.contains(0),
              String(data: bytes, encoding: .utf8) != nil,
              let body = try? JSONSerialization.jsonObject(with: bytes) as? RoutineObject,
              let attempt = context.attempt_id, let occurrence = context.occurrence_id,
              let routine = context.routine_id, let channel = context.channel_id,
              let current = context.step_key,
              body["attempt_id"] as? String == attempt, body["occurrence_id"] as? String == occurrence,
              body["subject_id"] as? String == routine, body["channel_id"] as? String == channel
        else { return false }

        // Count top-level members before trusting a dictionary that collapses duplicate keys.
        var depth = 0, members = 0
        var quoted = false, escaped = false
        for byte in bytes {
            if escaped { escaped = false; continue }
            if quoted && byte == 92 { escaped = true; continue }
            if byte == 34 { quoted.toggle(); continue }
            if quoted { continue }
            switch byte {
            case 123, 91: depth += 1
            case 125, 93: depth -= 1
            case 58 where depth == 1: members += 1
            default: break
            }
        }
        guard members == body.count else { return false }
        let key = body["step_key"] as? String
        switch body["action"] as? String {
        case "write": return key == current && body["data"] != nil
        case "read":
            return key == current || (context.repair_only != true && (context.upstream_steps ?? []).contains(key ?? ""))
        case "list": return context.repair_only != true
        default: return false
        }
    }

    private func signNIP98(_ session: Session, _ request: [String: Any], token: String) -> [String: Any] {
        guard let signer = session.sign, let origin = session.context.origin, let workspace = session.context.workspace_id
        else { return Self.failure("no_workspace_binding", "This job has no workspace binding.") }
        guard let method = (request["method"] as? String), Self.methods.contains(method),
              let raw = request["url"] as? String, raw.utf8.count <= 4096, let url = URL(string: raw),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.host != nil
        else { return Self.failure("bad_request", "Method or URL is invalid.") }
        guard let parsed = Self.hex64(request["body_sha256"]) else {
            return Self.failure("bad_request", "body_sha256 must be 64 lowercase hex characters.")
        }
        let hash = parsed
        // NStack requires a payload digest on every write, including sha256 of an empty body.
        if ["POST", "PUT", "PATCH"].contains(method), hash == nil {
            return Self.failure("bad_request", "body_sha256 is required for \(method).")
        }
        guard let created = Self.createdAt(request["created_at"]) else {
            return Self.failure("bad_request", "created_at must be an integer within 60 seconds of the host clock.")
        }
        guard let expected = URL(string: origin), let bound = try? AgentSigningPolicy.normalizedOrigin(expected),
              let actual = try? AgentSigningPolicy.normalizedOrigin(url), actual == bound
        else { return Self.failure("origin_denied", "URL is not this job's NStack origin.") }
        let prefix = "/api/v4/flightdeck-pg/workspaces/"
        if url.path.hasPrefix(prefix) {
            let rest = url.path.dropFirst(prefix.count)
            let id = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard id == workspace else { return Self.failure("workspace_denied", "URL is not this job's workspace.") }
        }
        let v5Prefix = "/api/v5/workspaces/"
        if url.path.hasPrefix(v5Prefix) {
            let rest = url.path.dropFirst(v5Prefix.count)
            let id = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard id == workspace else { return Self.failure("workspace_denied", "URL is not this job's workspace.") }
        }
        do {
            var policy = signer.policy
            policy.routineApp = nil
            guard session.context.repair_only != true else {
                return Self.failure("operation_denied", "Routine data uses a scoped host operation.")
            }
            if session.context.job_kind == "routine", url.path.hasPrefix(v5Prefix) {
                return Self.failure("operation_denied", "Routine data uses a scoped host operation.")
            }
            if request["source_message_id"] != nil || url.path.hasPrefix("/api/v4/storage/") {
                guard method == "GET", hash == nil, let message = request["source_message_id"] as? String,
                      let app = session.context.app_npub,
                      let verified = try VerifiedAttachment.check(raw: raw, origin: bound, workspace: workspace,
                                                                  app: app, message: message, signer: signer)
                else { return Self.failure("operation_denied", "Attachment membership could not be verified.") }
                guard lock.withLock({ sessions[SHA256Hex.of(token)] === session }),
                      session.authorized(), Self.createdAt(request["created_at"]) != nil else {
                    return Self.failure("session_expired", "Attachment request expired.")
                }
                policy.verifiedAttachment = verified
            }
            // Exactly the requested event: tags u, method and payload when present, no nonce.
            let header = try signer.identity.nstackAuthorization(url: url, method: method, payloadHash: hash,
                                                                 policy: policy, includeNonce: false, createdAt: created)
            var response: [String: Any] = ["v": Self.version, "ok": true, "authorization": header]
            if let app = session.context.app_npub { response["app_npub"] = app }
            return response
        } catch let error as LocalAgentError {
            if case .message(let text) = error, text.hasPrefix("Agent signer denied") {
                return Self.failure("operation_denied", "The host signing policy does not allow this operation.")
            }
            return Self.failure("signer_unavailable", "The host could not sign this request.")
        } catch {
            return Self.failure("signer_unavailable", "The host could not sign this request.")
        }
    }

    /// Structured kind 33358 message instruction for the session workspace. Channel and thread
    /// may differ from the session defaults; NStack permissions decide whether the post is allowed.
    private func signMessage(_ session: Session, _ request: [String: Any]) -> [String: Any] {
        if session.context.repair_only == true {
            return Self.failure("operation_denied", "Chat message writes are disabled during routine data repair.")
        }
        guard let signer = session.sign, let workspace = session.context.workspace_id
        else { return Self.failure("no_workspace_binding", "This job has no workspace binding.") }
        guard let requested = request["workspace_id"] as? String, isLowercaseUUID(requested) else {
            return Self.failure("bad_request", "workspace_id must be a lowercase UUID.")
        }
        guard requested == workspace else { return Self.failure("workspace_denied", "Message is not for this job's workspace.") }
        func uuid(_ key: String) -> String?? {
            switch request[key] {
            case nil, is NSNull: return .some(nil)
            case let value as String where isLowercaseUUID(value): return .some(value)
            default: return nil
            }
        }
        var revision: Int?
        switch request["revision"] {
        case nil, is NSNull: revision = nil
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            guard let exact = Int(exactly: number.doubleValue), exact >= 0 else {
                return Self.failure("bad_request", "revision must be a non-negative integer.")
            }
            revision = exact
        default: return Self.failure("bad_request", "revision must be a non-negative integer.")
        }
        guard let channel = uuid("channel_id"), let channel, let thread = uuid("thread_id"), let message = uuid("message_id"),
              let mentions = Self.hex64(request["mentions_sha256"]), let body = request["body"] as? String,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf8.count <= 64_000
        else { return Self.failure("bad_request", "Message route, digest or body is invalid.") }
        guard let created = Self.createdAt(request["created_at"]) else {
            return Self.failure("bad_request", "created_at must be an integer within 60 seconds of the host clock.")
        }
        do {
            let event = try signer.identity.messageInstructionEvent(body: body, workspaceId: workspace, channelId: channel,
                threadId: thread, messageId: message, revision: revision, mentionsHash: mentions, createdAt: created)
            return ["v": Self.version, "ok": true, "event": event.jsonObject]
        } catch {
            return Self.failure("signer_unavailable", "The host could not sign this message.")
        }
    }

    static func failure(_ code: String, _ message: String) -> [String: Any] {
        ["v": version, "ok": false, "code": code, "message": message]
    }

    // MARK: Peer verification

    // One request per connection. Only an idle stream is valid while awaiting
    // the reply. EOF, unexpected bytes and socket errors all cancel approval.
    // serve owns the descriptor until all delivery tasks have finished.
    private static func awaitingReply(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == -1 && errno == EAGAIN
    }

    static func peer(_ fd: Int32) -> (uid: uid_t, pid: pid_t)? {
        var cred = xucred()
        var credLength = socklen_t(MemoryLayout<xucred>.size)
        var pid: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLength) == 0, cred.cr_version == XUCRED_VERSION,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLength) == 0, pid > 1 else { return nil }
        return (cred.cr_uid, pid)
    }

    static func processInfo(_ pid: pid_t) -> (parent: pid_t, start: UInt64)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid,
              info.kp_proc.p_stat != SZOMB else { return nil }
        let start = UInt64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + UInt64(info.kp_proc.p_starttime.tv_usec)
        return (info.kp_eproc.e_ppid, start)
    }

    /// True when `pid` is the launched root or a live descendant. A reused root pid fails the start-time check.
    static func descends(_ pid: pid_t, from root: Root) -> Bool {
        guard processInfo(root.pid)?.start == root.start else { return false }
        var current = pid
        for _ in 0..<64 {
            if current == root.pid { return true }
            guard current > 1, let info = processInfo(current) else { return false }
            current = info.parent
        }
        return false
    }

    // MARK: Framing (4-byte big-endian length + JSON)

    static func readFrame(_ fd: Int32) throws -> [String: Any] {
        func receive(_ count: Int) throws -> Data {
            var data = Data(count: count)
            guard data.withUnsafeMutableBytes({ recv(fd, $0.baseAddress, count, MSG_WAITALL) }) == count else {
                throw LocalAgentError.message("Short bridge frame.")
            }
            return data
        }
        let count = Int(try receive(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (2...maxFrame).contains(count),
              let object = try JSONSerialization.jsonObject(with: receive(count)) as? [String: Any]
        else { throw LocalAgentError.message("Invalid bridge frame.") }
        return object
    }

    static func writeFrame(_ fd: Int32, _ data: Data) throws {
        guard data.count <= maxFrame else { throw LocalAgentError.message("Bridge frame too large.") }
        var size = UInt32(data.count).bigEndian
        let bytes = withUnsafeBytes(of: &size) { Data($0) } + data
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < bytes.count {
                let n = send(fd, buffer.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                guard n > 0 else { throw LocalAgentError.message("Bridge write failed.") }
                offset += n
            }
        }
    }
}

struct StepConflict: Error { let revision: Int }

private final class StepReply: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    var data: Data?
    var relays: [String] = []
    var conflict: Int?
}
