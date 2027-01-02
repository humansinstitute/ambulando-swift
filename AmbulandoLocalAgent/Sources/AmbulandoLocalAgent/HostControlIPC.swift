import Foundation
import Network

public struct HostPairingStatus: Codable, Sendable, Equatable {
    public let hostVersion: String
    public let supportsBoundPairing: Bool
    public let saved: AgentControlPairing?
    public let running: Bool

    public func requireBoundPairing() throws {
        guard supportsBoundPairing, hostVersion == LocalAgentHostEngine.hostVersion else {
            throw LocalAgentError.message("Update the Agent Host to pair this Mac.")
        }
    }

    /// Device lookup can suspend while the user switches accounts or reconnects.
    @MainActor
    public func registerIfCurrent<Account: Equatable, Engine: AnyObject, Device, Result>(
        account: Account, engine: Engine,
        current: () -> (Account?, Engine?, Bool),
        device: () async throws -> Device,
        register: (Device) async throws -> Result
    ) async throws -> Result {
        try requireBoundPairing()
        let value = try await device()
        try Task.checkCancellation()
        let (activeAccount, activeEngine, helperReady) = current()
        guard activeAccount == account, activeEngine === engine, helperReady else {
            throw LocalAgentError.message("Account, sync engine or Agent Host changed. Retry pairing.")
        }
        return try await register(value)
    }
}

/// Descriptor written with `0600` permissions inside the host runtime directory so `AmbulandoMac`
/// can locate and authenticate to `AmbulandoAgentHost` over loopback HTTP (`local_agent_ipc.v1`).
public struct HostControlEndpointDescriptor: Codable, Sendable, Equatable {
    public let version: String
    public let port: UInt16
    public let token: String
    public let pid: Int32
    public let agentNpub: String
    public let helperBundlePath: String?

    public init(version: String, port: UInt16, token: String, pid: Int32, agentNpub: String, helperBundlePath: String? = nil) {
        self.version = version
        self.port = port
        self.token = token
        self.pid = pid
        self.agentNpub = agentNpub
        self.helperBundlePath = helperBundlePath
    }
}

/// Authenticated loopback JSON control server owned by `AmbulandoAgentHost`.
/// Requires exact per-launch bearer token; never accepts unauthenticated requests or exposes raw secrets.
public final class HostControlServer: @unchecked Sendable {
    private let fixedEngine: LocalAgentHostEngine?
    private let registry: LocalAgentRegistry?
    private let descriptorURL: URL
    private let token: String
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "studio.otherstuff.ambulando.local-agent.ipc")
    public private(set) var boundPort: UInt16 = 0

    /// Single-agent server (tests and tools): every route addresses `engine`.
    public init(engine: LocalAgentHostEngine, descriptorURL: URL) throws {
        self.fixedEngine = engine
        self.registry = nil
        self.descriptorURL = descriptorURL
        self.token = try LocalAgentIdentity.randomNonceHex() + LocalAgentIdentity.randomNonceHex()
    }

    /// Multi-agent server: `/v1/agents` manages agents, `/v1/agents/<id>/...` addresses one, and the original `/v1/...` routes
    /// address the original agent so installed clients keep working.
    public init(registry: LocalAgentRegistry, descriptorURL: URL) throws {
        self.fixedEngine = nil
        self.registry = registry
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
        let agentNpub: String
        if let fixedEngine { agentNpub = fixedEngine.identity.npub } else { agentNpub = try await registry!.engine(id: nil).identity.npub }
        let helperPath = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.bundleURL.resolvingSymlinksInPath().path
            : nil
        let descriptor = HostControlEndpointDescriptor(
            version: "local_agent_ipc.v1",
            port: port,
            token: token,
            pid: getpid(),
            agentNpub: agentNpub,
            helperBundlePath: helperPath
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
            var path = path
            var targetRecordId: String? = nil
            let engine: LocalAgentHostEngine
            if let fixedEngine {
                engine = fixedEngine
            } else if let registry {
                switch (method, path) {
                case ("GET", "/v1/login-item"):
                    return (200, Data("{\"status\":\"\(LocalAgentLoginItem.status().rawValue)\"}".utf8))
                case ("POST", "/v1/login-item"):
                    struct Req: Decodable { let enabled: Bool }
                    let status = try LocalAgentLoginItem.set(enabled: try decoder.decode(Req.self, from: body).enabled)
                    return (200, Data("{\"status\":\"\(status.rawValue)\"}".utf8))
                case ("POST", "/v1/quit"):
                    guard await registry.prepareForUpgrade() else {
                        return (409, Data(#"{"error":"routine_running"}"#.utf8))
                    }
                    // Answer first, then leave; the process manager sees a normal exit and nothing relaunches it.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGTERM) }
                    return (200, Data("{\"ok\":true}".utf8))
                case ("GET", "/v1/device/capacity"):
                    return (200, encodeJSON(await registry.cachedCapacity))
                case ("POST", "/v1/device/capacity"):
                    let value = try decoder.decode(DeviceCapacity.self, from: body)
                    return (200, encodeJSON(try await registry.applyCapacity(value)))
                case ("GET", "/v1/device"):
                    return (200, encodeJSON(await registry.deviceIdentity()))
                case ("GET", "/v1/control-plane/pair-status"):
                    return (200, encodeJSON(try await registry.pairingStatus()))
                case ("GET", "/v1/control-plane/pairing"):
                    return (200, encodeJSON(try await registry.controlPlanePairing()))
                case ("POST", "/v1/control-plane/pair-bound"):
                    struct Req: Decodable { let origin: String; let ownerNpub: String; let deviceNpub: String }
                    let req = try decoder.decode(Req.self, from: body)
                    return (200, encodeJSON(try await registry.pairControlPlane(origin: req.origin, ownerNpub: req.ownerNpub, deviceNpub: req.deviceNpub)))
                case ("POST", "/v1/control-plane/unpair"):
                    try await registry.unpairControlPlane()
                    return (200, Data("{\"ok\":true}".utf8))
                case ("POST", "/v1/control-plane/adopt/prepare"):
                    struct Req: Decodable { let localAgentId: String; let controlPlaneAgentId: String }
                    let req = try decoder.decode(Req.self, from: body)
                    return (200, encodeJSON(try await registry.prepareControlPlaneAdoption(
                        localAgentId: req.localAgentId,
                        controlPlaneAgentId: req.controlPlaneAgentId
                    )))
                case ("POST", "/v1/control-plane/adopt/commit"):
                    let req = try decoder.decode(ControlPlaneAdoptionCommit.self, from: body)
                    return (200, encodeJSON(try await registry.commitControlPlaneAdoption(req)))
                case ("POST", "/v1/device/name"):
                    struct Req: Decodable { let name: String }
                    try await registry.renameDevice(try decoder.decode(Req.self, from: body).name)
                    return (200, encodeJSON(await registry.deviceIdentity()))
                case ("GET", "/v1/runtime-diagnostics"):
                    return (200, encodeJSON(await registry.runtimeDiagnostics()))
                case ("GET", "/v1/agents"):
                    return (200, encodeJSON(try await registry.list()))
                case ("POST", "/v1/agents/claude"):
                    struct Req: Decodable { let name: String; let baseFolder: String?; let claudeToken: String }
                    let req = try decoder.decode(Req.self, from: body)
                    return (200, encodeJSON(try await registry.create(name: req.name, baseFolder: req.baseFolder, claudeToken: req.claudeToken)))
                case ("POST", "/v1/agents/provision"), ("POST", "/v1/agents/provision-claimed"):
                    let req = try decoder.decode(RemoteProvisionBody.self, from: body)
                    return (200, encodeJSON(try await registry.provision(req.request())))
                case ("GET", "/v1/agents/remote"):
                    return (200, encodeJSON(await registry.remoteBindings()))
                case ("POST", "/v1/agents"):
                    struct Req: Decodable { let name: String; let baseFolder: String? }
                    let req = try decoder.decode(Req.self, from: body)
                    return (200, encodeJSON(try await registry.create(name: req.name, baseFolder: req.baseFolder)))
                default: break
                }
                let parts = path.split(separator: "/").map(String.init)
                if parts.count >= 4, parts[0] == "v1", parts[1] == "agents" {
                    if method == "POST", parts.count == 4, parts[3] == "adopt" || parts[3] == "home" {
                        let req = try decoder.decode(RemoteHomeBody.self, from: body)
                        let home = try AgentHomeWorkspace(origin: req.origin, workspaceId: req.workspaceId, appNpub: req.appNpub)
                        if parts[3] == "adopt" {
                            guard let definition = req.definitionId else { throw LocalAgentError.message("Missing agent definition.") }
                            return (200, encodeJSON(try await registry.adopt(agentId: parts[2], definitionId: definition, home: home)))
                        }
                        return (200, encodeJSON(try await registry.promoteHome(agentId: parts[2], to: home)))
                    }
                    if method == "POST", parts.count == 4, parts[3] == "remove" {
                        try await registry.remove(id: parts[2])
                        return (200, Data("{\"ok\":true}".utf8))
                    }
                    targetRecordId = parts[2]
                    engine = try await registry.engine(id: parts[2])
                    path = "/v1/" + parts[3...].joined(separator: "/")
                } else {
                    targetRecordId = "primary"
                    engine = try await registry.engine(id: nil)
                }
            } else {
                return (500, Data("{\"error\":\"no_agent_host\"}".utf8))
            }

            switch (method, path) {
            case ("GET", "/v1/health"):
                let snapshot = try await engine.healthSnapshot()
                return (200, encodeJSON(snapshot))

            case ("POST", "/v1/home/open"):
                try await engine.openHome()
                return (200, Data(#"{"ok":true}"#.utf8))

            case ("POST", "/v1/start"):
                try await engine.start()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("POST", "/v1/stop"):
                try await engine.stop()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("POST", "/v1/jobs/cancel"):
                struct Cancel: Decodable { let id: String }
                let id = try decoder.decode(Cancel.self, from: body).id
                await engine.cancelJob(id)
                return (200, encodeJSON(try await engine.healthSnapshot()))
            case ("POST", "/v1/cancel"):
                await engine.cancelActiveJob()
                return (200, encodeJSON(try await engine.healthSnapshot()))

            case ("GET", "/v1/managed-access"):
                return (200, encodeJSON(await engine.managedChallenge))
            case ("POST", "/v1/managed-access"):
                try await engine.answerManaged(decoder.decode(ManagedAnswer.self, from: body))
                return (200, encodeJSON(true))

            case ("GET", "/v1/state"):
                return (200, encodeJSON(try await engine.stateSnapshot()))

            case ("POST", "/v1/management-profile"):
                guard let registry else { throw LocalAgentError.message("Missing device") }
                let command = try decoder.decode(ManagementCommand.self, from: body)
                if let targetRecordId, let record = await registry.record(id: targetRecordId),
                   record.controlPlaneAgentId != nil, command.event != nil {
                    throw LocalAgentError.message("This agent is managed by the encrypted control plane.")
                }
                let device = await registry.deviceIdentity().deviceId
                return (200, encodeJSON(try await engine.management(command, device: device)))

            case ("POST", "/v1/account-settings"):
                let command = try decoder.decode(SettingsCommand.self, from: body)
                guard registry == nil || command.edit == nil else { throw LocalAgentError.message("Signed settings required") }
                return (200, encodeJSON(try await engine.accountSettings(command)))

            case ("GET", "/v1/profile"):
                return (200, encodeJSON(ProfileRead(profile: try await engine.readProfile())))

            case ("POST", "/v1/profile/avatar-authorization"):
                let request = try decoder.decode(AvatarAuthorization.self, from: body)
                return (200, encodeJSON(try engine.identity.authorizeAvatar(npub: request.npub, hash: request.hash)))

            case ("POST", "/v1/profile"):
                let profile = try decoder.decode(LocalAgentProfile.self, from: body)
                return (200, encodeJSON(try await engine.saveProfile(profile)))

            case ("POST", "/v1/enroll/author"):
                let change = try decoder.decode(AuthorChange.self, from: body)
                return (200, encodeJSON(try await engine.changeAuthor(change)))

            case ("POST", "/v1/enroll"):
                struct Req: Decodable {
                    let origin: String
                    let workspaceId: String
                    let appNpub: String?
                    let trustedAuthors: [String]
                    let allowedApps: [String]?
                    let encrypted: Bool?
                }
                let req = try decoder.decode(Req.self, from: body)
                guard req.trustedAuthors.count == 1, let owner = req.trustedAuthors.first,
                      owner != engine.identity.npub, NostrKeys.isValidNpub(owner) else {
                    throw LocalAgentError.message("Enrollment requires one owner.")
                }
                let binding = WorkspaceEnrollmentBinding(
                    origin: req.origin,
                    workspaceId: req.workspaceId,
                    appNpub: req.appNpub ?? "",
                    agentNpub: engine.identity.npub,
                    trustedAuthors: req.trustedAuthors,
                    allowedApps: req.allowedApps ?? ["*"]
                )
                return (200, encodeJSON(try await engine.enrollWorkspace(binding, requireEncryption: req.encrypted == true)))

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

            case ("GET", "/v1/runtime-diagnostics"):
                return (200, encodeJSON([try await engine.runtimeDiagnostics()]))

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

            case ("POST", "/v1/default-directory"):
                let path = try decoder.decode([String].self, from: body)
                guard let first = path.first else { throw LocalAgentError.message("Missing directory") }
                try await engine.setDefaultDirectory(first)
                return (200, encodeJSON(path))

            case ("POST", "/v1/permissions/folders"):
                let grants = try decoder.decode([FolderGrant].self, from: body)
                try await engine.setFolderGrants(grants)
                return (200, encodeJSON(grants))

            case ("POST", "/v1/provider/replace"):
                let update = try decoder.decode(ProviderUpdate.self, from: body)
                try await engine.replaceProvider(update)
                return (200, encodeJSON(update.next))

            case ("POST", "/v1/folder-access"):
                try await engine.setUnrestrictedAccess(decoder.decode(Bool.self, from: body))
                return (200, encodeJSON(true))

            case ("POST", "/v1/provider"):
                let cfg = try decoder.decode(ProviderConfiguration.self, from: body)
                try await engine.setProviderConfig(cfg)
                return (200, encodeJSON(cfg))

            case ("POST", "/v1/provider/claude-token"):
                struct Req: Decodable { let token: String }
                try await engine.updateClaudeToken(decoder.decode(Req.self, from: body).token)
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/provider/claude-token/clear"):
                try await engine.updateClaudeToken(nil)
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/provider/numes-access"):
                try await engine.grantRouter(decoder.decode(RouterGrant.self, from: body), numes: true)
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/provider/openrouter-access"):
                try await engine.grantRouter(decoder.decode(RouterGrant.self, from: body))
                return (200, Data("{\"ok\":true}".utf8))

            case ("POST", "/v1/jobs/run-local"):
                struct Req: Decodable { let prompt: String; let folderPath: String; let waitForCompletion: Bool? }
                let req = try decoder.decode(Req.self, from: body)
                let job = try await engine.runLocalFolderTask(prompt: req.prompt, folderPath: req.folderPath,
                                                             waitForCompletion: req.waitForCompletion ?? true)
                return (200, encodeJSON(job))

            case ("POST", "/v1/jobs/status"):
                struct Req: Decodable { let id: String }
                let req = try decoder.decode(Req.self, from: body)
                let job = try await engine.localJobResult(req.id)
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

private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct HostErrorBody: Decodable { let error: String }

/// Typed client used by `AmbulandoMac` (WP6 UI) to control `AmbulandoAgentHost`.
public actor LocalAgentHostClient {
    private let descriptor: HostControlEndpointDescriptor
    private let session: URLSession
    /// Nil addresses the original agent; otherwise the agent with this id.
    public let agentId: String?

    public init(descriptor: HostControlEndpointDescriptor, agentId: String? = nil) {
        self.agentId = agentId
        self.descriptor = descriptor
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: cfg, delegate: LoopbackOnly(), delegateQueue: nil)
    }

    public static func loadDescriptor(from url: URL) throws -> HostControlEndpointDescriptor {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(HostControlEndpointDescriptor.self, from: data)
    }

    private func send<T: Decodable>(_ method: String, path: String, body: Data? = nil, timeout: TimeInterval? = nil, as type: T.Type) async throws -> T {
        let routed = agentId.map { "/v1/agents/\($0)" + path.dropFirst(3) } ?? path
        guard let url = URL(string: "http://127.0.0.1:\(descriptor.port)\(routed)") else {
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

    /// A client for one agent on the same host.
    public nonisolated func scoped(to agentId: String?) -> LocalAgentHostClient { LocalAgentHostClient(descriptor: descriptor, agentId: agentId) }

    public func capacity(_ value: DeviceCapacity? = nil) async throws -> DeviceCapacity? {
        try await send(value == nil ? "GET" : "POST", path: "/v1/device/capacity",
                       body: try value.map { try JSONEncoder().encode($0) }, as: DeviceCapacity?.self)
    }

    public func cancelJob(_ id: String) async throws {
        _ = try await send("POST", path: "/v1/jobs/cancel", body: JSONEncoder().encode(["id": id]), as: AgentHealthSnapshot.self)
    }

    public func device() async throws -> LocalDeviceIdentity {
        try await send("GET", path: "/v1/device", as: LocalDeviceIdentity.self)
    }

    public func pairingStatus() async throws -> HostPairingStatus {
        let status = try await send("GET", path: "/v1/control-plane/pair-status", as: HostPairingStatus.self)
        try status.requireBoundPairing()
        return status
    }

    public func controlPlanePairing() async throws -> AgentControlPairing? {
        try await send("GET", path: "/v1/control-plane/pairing", as: AgentControlPairing?.self)
    }

    public func pairControlPlane(origin: String, ownerNpub: String, deviceNpub: String) async throws -> AgentControlPairing {
        struct Req: Encodable { let origin: String; let ownerNpub: String; let deviceNpub: String }
        let body = try JSONEncoder().encode(Req(origin: origin, ownerNpub: ownerNpub, deviceNpub: deviceNpub))
        return try await send("POST", path: "/v1/control-plane/pair-bound", body: body, as: AgentControlPairing.self)
    }

    public func unpairControlPlane() async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/control-plane/unpair", as: Ack.self)
    }

    public func prepareControlPlaneAdoption(localAgentId: String, controlPlaneAgentId: String) async throws -> ControlPlaneAdoptionDraft {
        struct Req: Encodable { let localAgentId: String; let controlPlaneAgentId: String }
        let body = try JSONEncoder().encode(Req(localAgentId: localAgentId, controlPlaneAgentId: controlPlaneAgentId))
        return try await send("POST", path: "/v1/control-plane/adopt/prepare", body: body, as: ControlPlaneAdoptionDraft.self)
    }

    public func commitControlPlaneAdoption(_ commit: ControlPlaneAdoptionCommit) async throws -> LocalAgentSummary {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(commit)
        return try await send("POST", path: "/v1/control-plane/adopt/commit", body: body, as: LocalAgentSummary.self)
    }

    public func loginItemStatus() async throws -> LocalAgentLoginItem.Status {
        struct Body: Decodable { let status: LocalAgentLoginItem.Status }
        return try await send("GET", path: "/v1/login-item", as: Body.self).status
    }

    @discardableResult
    public func setLoginItem(enabled: Bool) async throws -> LocalAgentLoginItem.Status {
        struct Body: Decodable { let status: LocalAgentLoginItem.Status }
        return try await send("POST", path: "/v1/login-item", body: try JSONEncoder().encode(["enabled": enabled]), as: Body.self).status
    }

    /// Asks the helper to exit (it also stops being a login item first if the caller turned that off).
    public func quitHelper() async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/quit", as: Ack.self)
    }

    public func agents() async throws -> [LocalAgentSummary] {
        try await send("GET", path: "/v1/agents", as: [LocalAgentSummary].self)
    }

    public func createAgent(name: String, baseFolder: String?, claudeToken: String? = nil) async throws -> LocalAgentSummary {
        struct Req: Encodable { let name: String; let baseFolder: String?; let claudeToken: String? }
        // Older helpers ignore unknown fields on /v1/agents. Require explicit support for token setup.
        let path = claudeToken == nil ? "/v1/agents" : "/v1/agents/claude"
        let body = try JSONEncoder().encode(Req(name: name, baseFolder: baseFolder, claudeToken: claudeToken))
        return try await send("POST", path: path, body: body, timeout: 60, as: LocalAgentSummary.self)
    }

    /// Provisions (or resumes) the agent for a verified remote definition. Use the host-level client (`agentId == nil`).
    public func provisionAgent(_ request: RemoteProvisionRequest) async throws -> LocalAgentSummary {
        let body = try JSONEncoder().encode(RemoteProvisionBody(request))
        return try await send("POST", path: request.launch == nil ? "/v1/agents/provision" : "/v1/agents/provision-claimed", body: body, timeout: 60, as: LocalAgentSummary.self)
    }

    /// Local agents bound to workspace definitions. Use the host-level client.
    public func remoteAgents() async throws -> [RemoteAgentEntry] {
        try await send("GET", path: "/v1/agents/remote", as: [RemoteAgentEntry].self)
    }

    /// Binds this client's existing agent to a new definition in `home` without a new identity.
    public func adopt(definitionId: String, home: AgentHomeWorkspace) async throws -> RemoteAgentBinding {
        let body = try JSONEncoder().encode(RemoteHomeBody(home: home, definitionId: definitionId))
        return try await send("POST", path: "/v1/adopt", body: body, as: RemoteAgentBinding.self)
    }

    /// Makes `home` this client's agent's authoritative workspace (explicit owner promotion).
    public func promoteHome(_ home: AgentHomeWorkspace) async throws -> RemoteAgentBinding {
        let body = try JSONEncoder().encode(RemoteHomeBody(home: home, definitionId: nil))
        return try await send("POST", path: "/v1/home", body: body, as: RemoteAgentBinding.self)
    }

    public func openHome() async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/home/open", as: Ack.self)
    }

    public func removeAgent(id: String) async throws {
        struct Ack: Decodable { let ok: Bool }
        guard try await send("POST", path: "/v1/agents/\(id)/remove", timeout: 60, as: Ack.self).ok else {
            throw LocalAgentError.message("Helper rejected the request.")
        }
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

    public func runtimeDiagnostics() async throws -> [RuntimeDiagnostics?] {
        try await send("GET", path: "/v1/runtime-diagnostics", timeout: 2, as: [RuntimeDiagnostics?].self)
    }

    public func recentLogs() async throws -> [LocalAgentLogEntry] {
        try await send("GET", path: "/v1/logs", as: [LocalAgentLogEntry].self)
    }

    public func management(_ command: ManagementCommand) async throws -> NostrEvent {
        try await send("POST", path: "/v1/management-profile", body: JSONEncoder().encode(command), as: NostrEvent.self)
    }

    public func accountSettings(owner: String, origin: String, agent: String, link: Bool = false,
                                edit: AgentSettings? = nil, namespace: String? = nil) async throws -> AgentSettings? {
        let command = SettingsCommand(owner: owner, origin: origin, agent: agent, link: link, edit: edit, namespace: namespace)
        return try await send("POST", path: "/v1/account-settings", body: JSONEncoder().encode(command), as: AgentSettings?.self)
    }

    public func profile() async throws -> LocalAgentProfile? {
        try await send("GET", path: "/v1/profile", as: ProfileRead.self).profile
    }

    public func uploadAvatar(_ image: PrimalAvatar, npub: String) async throws -> URL {
        try Task.checkCancellation()
        let event = try await avatarAuthorization(npub: npub, hash: image.hash)
        return try await image.upload(event: event)
    }

    func avatarAuthorization(npub: String, hash: String) async throws -> NostrEvent {
        let body = try JSONEncoder().encode(AvatarAuthorization(npub: npub, hash: hash))
        let event = try await send("POST", path: "/v1/profile/avatar-authorization", body: body, as: NostrEvent.self)
        guard event.pubkey == NostrKeys.publicKeyHex(npub: npub), event.kind == 24242,
              event.tags.contains(["x", hash]), event.tags.contains(["server", "blossom.primal.net"]),
              event.tags.contains(["t", "upload"]), NostrSerialization.verify(event) else {
            throw LocalAgentError.message("Could not verify avatar authorization.")
        }
        return event
    }

    public func saveProfile(_ profile: LocalAgentProfile) async throws -> LocalAgentProfileSave {
        try await send("POST", path: "/v1/profile", body: JSONEncoder().encode(profile), as: LocalAgentProfileSave.self)
    }

    public func challenge() async throws -> ManagedChallenge? {
        try await send("GET", path: "/v1/managed-access", as: ManagedChallenge?.self)
    }

    private func encodeProvider<T: Encodable>(_ payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    public func answer(_ challenge: ManagedChallenge, provider: ProviderConfiguration?, failure: String?) async throws {
        let reply = ManagedAnswer(nonce: challenge.nonce, provider: provider, failure: failure)
        _ = try await send("POST", path: "/v1/managed-access", body: encodeProvider(reply), as: Bool.self)
    }

    public func state() async throws -> LocalAgentStateSnapshot {
        try await send("GET", path: "/v1/state", as: LocalAgentStateSnapshot.self)
    }

    public func setDefaultDirectory(_ path: String) async throws {
        _ = try await send("POST", path: "/v1/default-directory", body: try JSONEncoder().encode([path]), as: [String].self)
    }

    public func setUnrestrictedAccess(_ enabled: Bool) async throws {
        _ = try await send("POST", path: "/v1/folder-access", body: JSONEncoder().encode(enabled), as: Bool.self)
    }

    public func setFolders(_ grants: [FolderGrant]) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        _ = try await send("POST", path: "/v1/permissions/folders", body: try encoder.encode(grants), as: [FolderGrant].self)
    }

    public func replaceProvider(_ next: ProviderConfiguration, expected: ProviderConfiguration,
                                bindings: [WorkspaceEnrollmentBinding]) async throws {
        let update = ProviderUpdate(expected: expected, next: next, bindings: bindings)
        _ = try await send("POST", path: "/v1/provider/replace", body: try encodeProvider(update),
                           as: ProviderConfiguration.self)
    }

    public func setProvider(_ config: ProviderConfiguration) async throws {
        _ = try await send("POST", path: "/v1/provider", body: try encodeProvider(config), as: ProviderConfiguration.self)
    }

    public func updateClaudeToken(_ token: String?) async throws {
        struct Ack: Decodable { let ok: Bool }
        let path = "/v1/provider/claude-token" + (token == nil ? "/clear" : "")
        let body = try token.map { try JSONEncoder().encode(["token": $0]) }
        _ = try await send("POST", path: path, body: body, as: Ack.self)
    }

    public func grantRouter(owner: String, origin: String, agent: String, revision: UInt64, token: String?, numes: Bool = false, models: [String: Int]? = nil) async throws {
        struct Ack: Decodable { let ok: Bool }
        let grant = RouterGrant(owner: owner, origin: origin, agent: agent, revision: revision, token: token, models: models)
        guard try await send("POST", path: numes ? "/v1/provider/numes-access" : "/v1/provider/openrouter-access", body: try JSONEncoder().encode(grant), as: Ack.self).ok else {
            throw LocalAgentError.message("Helper rejected the request.")
        }
    }

    public func clearOpenRouterKey() async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/provider/openrouter-key/clear", as: Ack.self)
    }

    public func enroll(origin: String, workspaceId: String, appNpub: String, trustedAuthors: [String], encrypted: Bool = false) async throws -> WorkspaceEnrollmentBinding {
        struct Req: Encodable { let origin: String; let workspaceId: String; let appNpub: String; let trustedAuthors: [String]; let encrypted: Bool? }
        let body = try JSONEncoder().encode(Req(origin: origin, workspaceId: workspaceId, appNpub: appNpub, trustedAuthors: trustedAuthors, encrypted: encrypted))
        return try await send("POST", path: "/v1/enroll", body: body, timeout: 60, as: WorkspaceEnrollmentBinding.self)
    }

    public func changeAuthor(_ change: AuthorChange) async throws -> WorkspaceEnrollmentBinding {
        try await send("POST", path: "/v1/enroll/author", body: JSONEncoder().encode(change), as: WorkspaceEnrollmentBinding.self)
    }

    public func revokeEnrollment(bindingId: String) async throws {
        struct Ack: Decodable { let ok: Bool }
        _ = try await send("POST", path: "/v1/enroll/revoke", body: try JSONEncoder().encode(["bindingId": bindingId]), as: Ack.self)
    }

    public func cancelActiveJob() async throws -> AgentHealthSnapshot {
        try await send("POST", path: "/v1/cancel", as: AgentHealthSnapshot.self)
    }

    /// Submit once and follow the exact job across bounded loopback requests.
    public func runLocalTask(prompt: String, folderPath: String, wait: Bool = true) async throws -> LocalAgentJob {
        struct Start: Encodable { let prompt: String; let folderPath: String; let waitForCompletion = false }
        let body = try JSONEncoder().encode(Start(prompt: prompt, folderPath: folderPath))
        var job = try await send("POST", path: "/v1/jobs/run-local", body: body, as: LocalAgentJob.self)
        if !wait { return job }
        let query = try JSONEncoder().encode(["id": job.id])
        while ["queued", "running"].contains(job.status) {
            try await Task.sleep(for: .seconds(1))
            if let result = try await send("POST", path: "/v1/jobs/status", body: query, as: LocalAgentJob?.self) {
                job = result
            }
        }
        return job
    }
}

private struct AvatarAuthorization: Codable { let npub: String; let hash: String }
private struct ProfileRead: Codable { let profile: LocalAgentProfile? }

struct ProviderUpdate: Codable, Sendable {
    let expected, next: ProviderConfiguration
    let bindings: [WorkspaceEnrollmentBinding]
}
