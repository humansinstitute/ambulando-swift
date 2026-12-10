import Foundation
import Network

/// Descriptor written with `0600` permissions inside the host runtime directory so `AmbulandoMac`
/// can locate and authenticate to `AmbulandoAgentHost` over loopback HTTP (`local_agent_ipc.v1`).
public struct HostControlEndpointDescriptor: Codable, Sendable, Equatable {
    public let version: String
    public let port: UInt16
    public let token: String
    public let pid: Int32
    public let agentNpub: String
}

/// Authenticated loopback JSON control server owned by `AmbulandoAgentHost`.
/// Requires exact per-launch bearer token; never accepts unauthenticated requests or exposes raw secrets.
public final class HostControlServer: @unchecked Sendable {
    private let engine: LocalAgentHostEngine
    private let descriptorURL: URL
    private let token: String
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "studio.otherstuff.ambulando.local-agent.ipc")
    public private(set) var boundPort: UInt16 = 0

    public init(engine: LocalAgentHostEngine, descriptorURL: URL) throws {
        self.engine = engine
        self.descriptorURL = descriptorURL
        self.token = try LocalAgentIdentity.randomNonceHex() + LocalAgentIdentity.randomNonceHex()
    }

    public func start() async throws -> HostControlEndpointDescriptor {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = OnceBox()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, once.claim() {
                        continuation.resume(returning: p)
                    }
                case .failed(let error):
                    if once.claim() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.start(queue: queue)
        }
        self.boundPort = port
        let agentNpub = engine.identity.npub
        let descriptor = HostControlEndpointDescriptor(
            version: "local_agent_ipc.v1",
            port: port,
            token: token,
            pid: getpid(),
            agentNpub: agentNpub
        )
        let parent = descriptorURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(descriptor)
        try data.write(to: descriptorURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: descriptorURL.path)
        return descriptor
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        try? FileManager.default.removeItem(at: descriptorURL)
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTP(conn, buffer: Data())
    }

    private func receiveHTTP(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count > 1_048_576 {
                self.sendResponse(conn, status: 413, body: Data("{\"error\":\"payload_too_large\"}".utf8))
                return
            }
            if let range = acc.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: acc[..<range.lowerBound], as: UTF8.self)
                let bodyStart = range.upperBound
                var contentLength = 0
                for line in headerText.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
                if acc.count - bodyStart >= contentLength {
                    let body = Data(acc[bodyStart..<(bodyStart + contentLength)])
                    Task {
                        let (status, respBody) = await self.dispatchRequest(headerText: headerText, body: body)
                        self.sendResponse(conn, status: status, body: respBody)
                    }
                    return
                }
            }
            if isComplete { conn.cancel() }
            else { self.receiveHTTP(conn, buffer: acc) }
        }
    }

    private func sendResponse(_ conn: NWConnection, status: Int, body: Data) {
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(value)) ?? Data("{\"ok\":true}".utf8)
    }

    private func dispatchRequest(headerText: String, body: Data) async -> (Int, Data) {
        let lines = headerText.split(separator: "\r\n").map(String.init)
        guard let requestLine = lines.first else {
            return (400, Data("{\"error\":\"bad_request\"}".utf8))
        }
        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return (400, Data("{\"error\":\"bad_request\"}".utf8)) }
        let method = parts[0].uppercased()
        let path = parts[1]

        // Require exact bearer token on EVERY control route.
        let authHeader = lines.first(where: { $0.lowercased().hasPrefix("authorization:") })
            .map { String($0.dropFirst(14)).trimmingCharacters(in: .whitespaces) }
        guard authHeader == "Bearer \(token)" else {
            return (401, Data("{\"error\":\"unauthorized\"}".utf8))
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        do {
            switch (method, path) {
            case ("GET", "/v1/health"):
                let snapshot = try await engine.healthSnapshot()
                return (200, encodeJSON(snapshot))

            case ("POST", "/v1/start"):
                try await engine.start()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("POST", "/v1/stop"):
                try await engine.stop()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("POST", "/v1/cancel"):
                await engine.cancelActiveJob()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("GET", "/v1/state"):
                return (200, encodeJSON(try await engine.stateSnapshot()))

            case ("POST", "/v1/enroll"):
                struct Req: Decodable { let origin: String; let workspaceId: String; let appNpub: String; let trustedAuthors: [String] }
                let req = try decoder.decode(Req.self, from: body)
                let binding = WorkspaceEnrollmentBinding(origin: req.origin, workspaceId: req.workspaceId, appNpub: req.appNpub,
                                                         agentNpub: engine.identity.npub, trustedAuthors: req.trustedAuthors)
                return (200, encodeJSON(try await engine.enrollWorkspace(binding)))

            case ("POST", "/v1/enroll/revoke"):
                struct Req: Decodable { let bindingId: String }
                let req = try decoder.decode(Req.self, from: body)
                try await engine.revokeWorkspaceEnrollment(bindingId: req.bindingId)
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/provider/openrouter-key/clear"):
                try await engine.clearOpenRouterAPIKey()
                return (200, Data("{\"ok\":true}".utf8))

            case ("GET", "/v1/jobs"):
                return (200, encodeJSON(try engine.db.listJobs(limit: 50)))

            case ("GET", "/v1/logs"):
                return (200, encodeJSON(try engine.db.recentLogs(limit: 100)))

            case ("POST", "/v1/permissions/internet"):
                struct Req: Decodable { let mode: InternetPermissionMode }
                let req = try decoder.decode(Req.self, from: body)
                let grant = try await engine.setInternetPermission(req.mode)
                return (200, encodeJSON(grant))

            case ("POST", "/v1/permissions/internet/revoke"):
                let grant = try await engine.revokeInternetPermission()
                return (200, encodeJSON(grant))

            case ("POST", "/v1/permissions/folders"):
                let grants = try decoder.decode([FolderGrant].self, from: body)
                try await engine.setFolderGrants(grants)
                return (200, encodeJSON(grants))

            case ("POST", "/v1/provider"):
                let cfg = try decoder.decode(ProviderConfiguration.self, from: body)
                try await engine.setProviderConfig(cfg)
                return (200, encodeJSON(cfg))

            case ("POST", "/v1/provider/openrouter-key"):
                struct Req: Decodable { let apiKey: String }
                let req = try decoder.decode(Req.self, from: body)
                try await engine.setOpenRouterAPIKey(req.apiKey)
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/jobs/run-local"):
                struct Req: Decodable { let prompt: String; let folderPath: String }
                let req = try decoder.decode(Req.self, from: body)
                let job = try await engine.runLocalFolderTask(prompt: req.prompt, folderPath: req.folderPath)
                return (200, encodeJSON(job))

            default:
                return (404, Data("{\"error\":\"not_found\"}".utf8))
            }
        } catch {
            let msg = SecretRedactor.redact(error.localizedDescription).replacingOccurrences(of: "\"", with: "'")
            return (400, Data("{\"error\":\"\(msg)\"}".utf8))
        }
    }
}

private struct HostErrorBody: Decodable { let error: String }

/// Typed client used by `AmbulandoMac` (WP6 UI) to control `AmbulandoAgentHost`.
public actor LocalAgentHostClient {
    private let descriptor: HostControlEndpointDescriptor
    private let session: URLSession

    public init(descriptor: HostControlEndpointDescriptor) {
        self.descriptor = descriptor
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    public static func loadDescriptor(from url: URL) throws -> HostControlEndpointDescriptor {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(HostControlEndpointDescriptor.self, from: data)
    }

    private func send<T: Decodable>(_ method: String, path: String, body: Data? = nil, timeout: TimeInterval? = nil, as type: T.Type) async throws -> T {
        guard let url = URL(string: "http://127.0.0.1:\(descriptor.port)\(path)") else {
            throw LocalAgentError.message("Invalid host IPC URL.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        if let timeout { req.timeoutInterval = timeout }
        req.setValue("Bearer \(descriptor.token)", forHTTPHeaderField: "Authorization")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let message = try? JSONDecoder().decode(HostErrorBody.self, from: data).error { throw LocalAgentError.message(message) }
            throw LocalAgentError.httpError(status: status, code: "ipc_error", body: String(decoding: data, as: UTF8.self))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    public func health() async throws -> AgentHealthSnapshot {
        try await send("GET", path: "/v1/health", as: AgentHealthSnapshot.self)
    }

    public func start() async throws -> AgentHealthSnapshot {
        try await send("POST", path: "/v1/start", as: AgentHealthSnapshot.self)
    }

    public func stop() async throws -> AgentHealthSnapshot {
        try await send("POST", path: "/v1/stop", as: AgentHealthSnapshot.self)
    }

    public func setInternet(_ mode: InternetPermissionMode) async throws -> InternetPermissionGrant {
        let body = try JSONEncoder().encode(["mode": mode.rawValue])
        return try await send("POST", path: "/v1/permissions/internet", body: body, as: InternetPermissionGrant.self)
    }

    public func revokeInternet() async throws -> InternetPermissionGrant {
        try await send("POST", path: "/v1/permissions/internet/revoke", as: InternetPermissionGrant.self)
    }

    public func recentLogs() async throws -> [LocalAgentLogEntry] {
        try await send("GET", path: "/v1/logs", as: [LocalAgentLogEntry].self)
    }

    public func state() async throws -> LocalAgentStateSnapshot {
        try await send("GET", path: "/v1/state", as: LocalAgentStateSnapshot.self)
    }

    public func setFolders(_ grants: [FolderGrant]) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        _ = try await send("POST", path: "/v1/permissions/folders", body: try encoder.encode(grants), as: [FolderGrant].self)
    }

    public func setProvider(_ config: ProviderConfiguration) async throws {
        _ = try await send("POST", path: "/v1/provider", body: try JSONEncoder().encode(config), as: ProviderConfiguration.self)
    }

    public func setOpenRouterKey(_ apiKey: String) async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/provider/openrouter-key", body: try JSONEncoder().encode(["apiKey": apiKey]), as: Ack.self)
    }

    public func clearOpenRouterKey() async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/provider/openrouter-key/clear", as: Ack.self)
    }

    public func enroll(origin: String, workspaceId: String, appNpub: String, trustedAuthors: [String]) async throws -> WorkspaceEnrollmentBinding {
        struct Req: Encodable { let origin: String; let workspaceId: String; let appNpub: String; let trustedAuthors: [String] }
        let body = try JSONEncoder().encode(Req(origin: origin, workspaceId: workspaceId, appNpub: appNpub, trustedAuthors: trustedAuthors))
        return try await send("POST", path: "/v1/enroll", body: body, timeout: 60, as: WorkspaceEnrollmentBinding.self)
    }

    public func revokeEnrollment(bindingId: String) async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/enroll/revoke", body: try JSONEncoder().encode(["bindingId": bindingId]), as: Ack.self)
    }

    public func cancelActiveJob() async throws -> AgentHealthSnapshot {
        try await send("POST", path: "/v1/cancel", as: AgentHealthSnapshot.self)
    }

    /// Runs the first useful task inside a granted folder. Blocks until the host finishes the job, which can take minutes.
    public func runLocalTask(prompt: String, folderPath: String) async throws -> LocalAgentJob {
        let body = try JSONEncoder().encode(["prompt": prompt, "folderPath": folderPath])
        return try await send("POST", path: "/v1/jobs/run-local", body: body, timeout: 1800, as: LocalAgentJob.self)
    }
}
