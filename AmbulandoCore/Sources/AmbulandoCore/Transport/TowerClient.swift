import Foundation

public enum TowerError: LocalizedError, Equatable, Sendable {
    case unsafeOrigin
    case fipsNotSupported
    case unsafePath
    case http(status: Int, code: String?, stage: String?)
    case malformed(String)
    case listLimitReached(String)
    case descriptor(String)

    public var errorDescription: String? {
        switch self {
        case .unsafeOrigin: "Use an HTTPS origin without credentials, path, query or fragment."
        case .fipsNotSupported: "FIPS needs a canonical http://npub….fips:port host and an explicitly approved native transport. No other transport was attempted."
        case .unsafePath: "Refused a request outside the Tower API."
        case .http(let status, let code, let stage):
            "Tower returned HTTP \(status)" + (stage.map { " during \($0)" } ?? "") + (code.map { " (\(TowerClient.summary($0)))" } ?? "") + "."
        case .malformed(let what): "Tower returned an unexpected \(what) response."
        case .listLimitReached(let what): "Tower returned a full page of \(what) without a continuation cursor; the list may be incomplete."
        case .descriptor(let reason): "nStack descriptor rejected: \(reason)."
        }
    }
}

/// Validated HTTPS origin, or a canonical direct FIPS origin on supported native clients. Never switches transport implicitly.
public struct TowerOrigin: Sendable, Hashable, Codable, CustomStringConvertible {
    public let url: URL
    public var description: String { url.absoluteString }
    public var isFips: Bool { FipsEndpoint.isProtected(url) }

    public init(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else { throw TowerError.unsafeOrigin }
        if let candidate = components.url, FipsEndpoint.isProtected(candidate) {
            #if os(macOS) || os(iOS)
            guard components.query == nil, components.fragment == nil, components.path.isEmpty || components.path == "/" else { throw TowerError.unsafeOrigin }
            let endpoint = try FipsEndpoint(candidate)
            guard let canonical = URL(string: endpoint.origin) else { throw TowerError.unsafeOrigin }
            self.url = canonical
            return
            #else
            throw TowerError.fipsNotSupported
            #endif
        }
        guard components.scheme?.lowercased() == "https", components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { throw TowerError.unsafeOrigin }
        var normalized = URLComponents()
        normalized.scheme = "https"
        normalized.host = host.lowercased()
        normalized.port = components.port == 443 ? nil : components.port
        guard let url = normalized.url else { throw TowerError.unsafeOrigin }
        self.url = url
    }

    /// Only the documented activation endpoints may use the Autopilot API namespace. No arbitrary signed proxy.
    private static let autopilotAdministrationPaths: Set<String> = ["/api/wapps/activation-catalog", "/api/wapps/install-intents/process"]

    private static func autopilotSetupReadPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count == 6 && parts[0] == "api" && parts[1] == "owners"
            && NostrKeys.isValidNpub(parts[2]) && parts[3] == "control-plane" && parts[4] == "v1"
            && ["health", "agents"].contains(parts[5])
    }

    /// Closed owner-space app consumer review and revisioned configuration routes.
    private static func autopilotConsumerPath(_ path: String) -> Bool {
        let p = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 6, p[0].isEmpty, p[1] == "api", p[2] == "owners", NostrKeys.isValidNpub(p[3]), p[4] == "app-consumers" else { return false }
        if p.count == 6 { return p[5] == "targets" || (try? CoreValidation.uuid(p[5])) != nil }
        return p.count == 7 && p[5] == "enrollment" && ["plan", "approve"].contains(p[6])
    }

    /// `/api/pipelines/definitions/:id/runs` (resolved in the signer's own space) or the owner-space form
    /// `/api/owners/:npub/pipelines/definitions/:id/runs` (resolved in that owner's space).
    private static func autopilotPipelineRunPath(_ path: String) -> Bool {
        var parts = path.split(separator: "/").map(String.init)
        if parts.count == 7, parts[0] == "api", parts[1] == "owners", NostrKeys.isValidNpub(parts[2]) {
            parts.removeSubrange(1...2)
        }
        return parts.count == 5 && parts[0] == "api" && parts[1] == "pipelines"
            && parts[2] == "definitions" && parts[4] == "runs"
            && isSafePipelineDefinitionId(parts[3])
    }

    /// Autopilot definition IDs: 1–128 of `A-Z a-z 0-9 . _ -`, never a bare `.`/`..` path segment.
    public static func isSafePipelineDefinitionId(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id != "." && id != ".."
            && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || [0x2E, 0x5F, 0x2D].contains($0) }
    }

    /// The only App Data v5 routes the client calls: `/api/v5/workspaces/<uuid>/apps/<npub>/` then `capabilities`, `sync`, `batch`, `tables/<known table>/query`
    /// or `tables/<known table>/rows/<key>`. Manifest and registration routes are administration and never signed here.
    static func appDataPath(_ path: String) -> Bool {
        let p = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 8, p[0].isEmpty, p[1] == "api", p[2] == "v5", p[3] == "workspaces", UUID(uuidString: p[4]) != nil, p[5] == "apps",
              NostrKeys.isValidNpub(p[6]) else { return false }
        let rest = Array(p[7...])
        // Remote review history is append-only and separate from the v7 agents profile.
        if rest.starts(with: ["tables", RemoteReview.table]) || rest.starts(with: ["tables", "quick_data_values"]) || rest.starts(with: ["tables", "quick_data_responses"]) {
            if rest.count == 3 { return rest[2] == "query" }
            return rest.count == 4 && rest[2] == "rows" && UUID(uuidString: rest[3])?.uuidString.lowercased() == rest[3]
        }
        if rest == ["tables", "routine_declarations", "query"] { return true }
        if rest.starts(with: ["tables", "routine_declarations", "rows"]) {
            return rest.count == 4 && UUID(uuidString: rest[3])?.uuidString.lowercased() == rest[3]
        }
        if rest == ["tables", "routine_step_data", "query"] { return true }
        if rest == ["sync"] || rest == ["batch"] || rest == ["capabilities"] { return true }
        if rest.count >= 3, rest[0] == "tables", RoutineLibrary.names.contains(rest[1]) {
            if rest.count == 3 { return rest[2] == "query" }
            guard rest[2] == "rows", UUID(uuidString: rest[3]) != nil else { return false }
            if rest.count == 4 { return ["devices", "routine_decisions", "routines", "routine_versions"].contains(rest[1]) }
            return rest.count == 6 && rest[1] == "artifact_refs" && rest[4] == "objects" && UUID(uuidString: rest[5]) != nil
        }
        guard rest.count >= 3, rest[0] == "tables", AppDataFamily.forTable(rest[1]) != nil || TypedInboxTables.names.contains(rest[1]) || ChiefOfStaffTables.names.contains(rest[1])
                || AgentsSchema.tables.contains(rest[1]) else { return false }
        if rest.count == 3 { return rest[2] == "query" }
        return rest.count == 4 && rest[2] == "rows" && AppDataTransport.isSafeToken(rest[3])
    }

    /// The exact app-data base of one workspace and one application: `/api/v5/workspaces/<uuid>/apps/<npub>`.
    static func typedManifestBaseIsValid(_ base: String) -> Bool {
        let p = base.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return p.count == 7 && p[0].isEmpty && p[1] == "api" && p[2] == "v5" && p[3] == "workspaces"
            && UUID(uuidString: p[4])?.uuidString.lowercased() == p[4] && p[5] == "apps" && NostrKeys.isValidNpub(p[6])
    }

    /// Admits exactly `{base}/manifest` and `{base}/manifest/approve` for the one workspace and application named by `base`.
    /// Anything else (registration, another app or workspace, look-alike suffixes, the bare workspace manifest) is refused.
    func manifestURL(path: String, base: String) throws -> URL {
        guard Self.typedManifestBaseIsValid(base), path == base + "/manifest" || path == base + "/manifest/approve" else { throw TowerError.unsafePath }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.path = path
        guard let result = components.url, result.host == url.host, result.scheme == url.scheme else { throw TowerError.unsafePath }
        return result
    }

    /// Exact NStack Encrypted Agent Control Plane v1 routes (`/api/v5/agent-control`).
    static func agentControlPath(_ path: String) -> Bool {
        let p = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 4, p[0].isEmpty, p[1] == "api", p[2] == "v5", p[3] == "agent-control" else { return false }
        let rest = Array(p[4...])
        if rest.isEmpty { return true }
        if rest.count == 1 {
            return ["init", "stream", "policy", "rotate", "agents"].contains(rest[0])
        }
        if rest.count == 2 && rest[0] == "devices" {
            return AgentControlBech32.isValidLowercaseNpub(rest[1])
        }
        if rest.count == 3 && rest[0] == "agents" {
            return AgentControlCrypto.isLowercaseUUID(rest[1]) && ["desired", "reported"].contains(rest[2])
        }
        return false
    }

    /// Absolute URL for an exact API path plus optional query items.
    public func url(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard path.hasPrefix("/api/v4/") || Self.appDataPath(path) || Self.agentControlPath(path) || path == "/.well-known/nstack.json" || Self.autopilotAdministrationPaths.contains(path) || Self.autopilotSetupReadPath(path) || Self.autopilotConsumerPath(path) || Self.autopilotPipelineRunPath(path), !path.contains(".."), !path.contains("?"), !path.contains("#") else {
            throw TowerError.unsafePath
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let result = components.url, result.host == url.host, result.scheme == url.scheme else { throw TowerError.unsafePath }
        return result
    }
}

/// Minimal transport seam: production uses URLSession; tests inject a recorder.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionTransport: HTTPTransport {
    let session: URLSession

    public init(timeout: TimeInterval = 45) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Delegate callbacks run on URLSession's own serial queue, never the main queue.
        session = URLSession(configuration: config, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let url = request.url, FipsEndpoint.isProtected(url) { throw TowerError.fipsNotSupported }
        // A proxy ignoring Range must never turn a seek into a multi-gigabyte Data allocation.
        if request.value(forHTTPHeaderField: "Range") != nil {
            let (file, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse else { throw TowerError.malformed("non-HTTP") }
            guard http.statusCode == 206 else { return (Data(), http) }
            guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Multipart.part else { throw Multipart.invalid }
            return (try Data(contentsOf: file), http)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TowerError.malformed("non-HTTP") }
        return (data, http)
    }
}

/// Signed Tower API client. Each request gets a fresh NIP-98 event over the exact bytes sent.
public struct TowerClient: Sendable {
    public let origin: TowerOrigin
    let transport: HTTPTransport
    let signer: EventSigner?
    /// Set only by the workspace manager's explicit Inbox approval: the exact app-data base whose `manifest` and `manifest/approve`
    /// routes this client may sign. Nil on every ordinary client, which refuses those routes.
    let typedManifestBase: String?

    public init(origin: TowerOrigin, transport: HTTPTransport, signer: EventSigner?) {
        self.origin = origin
        self.transport = transport
        self.signer = signer
        self.typedManifestBase = nil
    }

    init(origin: TowerOrigin, transport: HTTPTransport, signer: EventSigner?, typedManifestBase: String) {
        self.origin = origin
        self.transport = transport
        self.signer = signer
        self.typedManifestBase = typedManifestBase
    }

    static func summary(_ detail: String) -> String {
        let line = detail.components(separatedBy: .controlCharacters).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }

    static func stage(_ path: String, method: String = "GET") -> String? {
        if path == "/.well-known/nstack.json" { return "service discovery" }
        if path.hasSuffix("/flightdeck-pg/workspaces") { return "workspace discovery" }
        if path.hasSuffix("/scopes") { return method == "POST" ? "scope creation" : "scope list" }
        if path.hasSuffix("/channels") { return method == "POST" ? "channel creation" : "channel list" }
        if path.hasSuffix("/messages") { return "messages" }
        if path.hasSuffix("/threads") || path.contains("/threads/") { return "threads" }
        if path.hasSuffix("/members") { return "member directory" }
        if path.hasSuffix("/scope-order") { return "scope order" }
        return nil
    }

    /// Unsigned GET for public metadata (the nStack descriptor only).
    public func getPublic(path: String) async throws -> Data {
        guard path == "/.well-known/nstack.json" else { throw TowerError.unsafePath }
        var request = URLRequest(url: try origin.url(path: path))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await perform(request, path: path)
    }

    public func request(method: String = "GET", path: String, query: [URLQueryItem] = [], appNpub: String? = nil,
                        jsonBody: Data? = nil) async throws -> Data {
        try await perform(try await signedRequest(method: method, path: path, query: query, appNpub: appNpub, jsonBody: jsonBody), path: path)
    }

    /// Like `request`, with Tower's clock as reported by the response's `Date` header and the request's round trip
    /// (for `ServerClock`; the header has one-second resolution).
    public func requestTimed(path: String, query: [URLQueryItem] = [], appNpub: String? = nil) async throws -> (data: Data, serverDate: Date?, roundTrip: TimeInterval) {
        let request = try await signedRequest(method: "GET", path: path, query: query, appNpub: appNpub, jsonBody: nil)
        try Task.checkCancellation()
        let started = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        let (data, response) = try await transport.send(request)
        let roundTrip = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC) &- started) / 1e9
        try Task.checkCancellation()
        try Self.check(data, response, path: path, method: request.httpMethod ?? "GET")
        return (data, ServerClock.httpDate(response.value(forHTTPHeaderField: "Date")), roundTrip)
    }

    /// Signed request that returns any HTTP status with its body, for callers that classify failures themselves
    /// (the outbox). Every call signs the final wire body with a fresh NIP-98 event.
    public func exchange(method: String, path: String, appNpub: String?, jsonBody: Data?, query: [URLQueryItem] = [],
                         appDataManifestVersion: String? = nil, localId: String? = nil) async throws -> (status: Int, body: Data) {
        var request = try await signedRequest(method: method, path: path, query: query, appNpub: appNpub, jsonBody: jsonBody, localId: localId)
        // App Data v5 read-profile selection (only for the signable v5 routes): omission selects the workspace's declared legacy profile.
        if let appDataManifestVersion, TowerOrigin.appDataPath(path) { request.setValue(appDataManifestVersion, forHTTPHeaderField: AppDataTransport.profileHeader) }
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request)
        try Task.checkCancellation()
        await observeRejection(response.statusCode, data, path: path)
        return (response.statusCode, (200..<300).contains(response.statusCode) ? try await revealed(data, path: path, appNpub: appNpub) : data)
    }

    /// A signed request that the caller sends itself (the event stream). Same NIP-98 rules as `request`.
    public func signed(method: String, path: String, query: [URLQueryItem], appNpub: String?, jsonBody: Data?) async throws -> URLRequest {
        try await signedRequest(method: method, path: path, query: query, appNpub: appNpub, jsonBody: jsonBody)
    }

    private func signedRequest(method: String, path: String, query: [URLQueryItem], appNpub: String?, jsonBody: Data?, localId: String? = nil) async throws -> URLRequest {
        var jsonBody = jsonBody
        guard let signer else { throw IdentityError.locked }
        try Task.checkCancellation()
        if path.hasPrefix("/api/v5/"), path.contains("/tables/\(RemoteReview.table)/") {
            guard method == "POST", query.isEmpty else { throw TowerError.unsafePath }
        }
        if path.hasPrefix("/api/v5/"), path.contains("/tables/artifact_refs/rows/"), method != "GET" {
            throw TowerError.unsafePath
        }
        let url: URL
        if let base = typedManifestBase, path.hasPrefix(base + "/manifest") {
            guard query.isEmpty else { throw TowerError.unsafePath }
            if path == base + "/manifests", method == "GET", jsonBody == nil {
                let manifest = try origin.manifestURL(path: base + "/manifest", base: base)
                guard var parts = URLComponents(url: manifest, resolvingAgainstBaseURL: false) else { throw TowerError.unsafePath }
                parts.path = path
                parts.queryItems = [URLQueryItem(name: "status", value: "staged")]
                guard let staged = parts.url else { throw TowerError.unsafePath }
                url = staged
            } else {
                url = try origin.manifestURL(path: path, base: base)
            }
        } else {
            url = try origin.url(path: path, query: query)
        }
        let requestSigner: EventSigner
        if method.uppercased() != "GET", let parts = SyncEncryption.split(path: path) {
            let expected = try await signer.publicKeyHex()
            requestSigner = BoundSigner(inner: signer, expectedHex: expected)
            let admin = parts.rest.range(of: "^/sync-encryption/(keys|rotate|invites(/[0-9a-f-]{36}/(redeem|revoke))?)$", options: .regularExpression) != nil
            if !admin, let scope = try await encryptedScope(workspaceId: parts.workspaceId, appNpub: appNpub) {
                guard NostrKeys.npub(publicKeyHex: expected) == scope.signerNpub else { throw IdentityError.signerMismatch }
                do {
                    try await SyncEncryption.shared.gate(method: method.uppercased(), path: path, body: jsonBody, scope: scope)
                } catch SyncEncryptionError.unsupported {
                    jsonBody = try await typedContent(method: method.uppercased(), rest: parts.rest, body: jsonBody,
                                                      scope: scope, app: appNpub, localId: localId)
                }
            }
        } else { requestSigner = signer }
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        request.httpBody = jsonBody
        request.setValue(try await NIP98.authorization(url: url, method: method, body: jsonBody, signer: requestSigner), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let appNpub { request.setValue(appNpub, forHTTPHeaderField: "x-flightdeck-pg-app-npub") }
        if jsonBody != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func perform(_ request: URLRequest, path: String) async throws -> Data {
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request)
        try Task.checkCancellation()
        await observeRejection(response.statusCode, data, path: path)
        try Self.check(data, response, path: path, method: request.httpMethod ?? "GET")
        return try await revealed(data, path: path, appNpub: request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"))
    }

    /// Key scope of a workspace route when that workspace is already known to be sync-encrypted (no network). Legacy
    /// plaintext workspaces never get here, so their traffic is exactly what it was before sync encryption existed.
    func syncScope(path: String) async -> WorkspaceKeyScope? {
        guard let signer, let (workspaceId, _) = SyncEncryption.split(path: path), let hex = try? await signer.publicKeyHex(),
              let npub = NostrKeys.npub(publicKeyHex: hex) else { return nil }
        let scope = WorkspaceKeyScope(origin: origin.description, signerNpub: npub, workspaceId: workspaceId)
        return await SyncEncryption.shared.isEncrypted(scope) ? scope : nil
    }

    /// The key scope of `workspaceId` when it is sync-encrypted, asking NStack first if this launch has not (one
    /// `GET /sync-encryption` per workspace per launch). Used where plaintext could otherwise be produced.
    public func encryptedScope(workspaceId: String, appNpub: String?) async throws -> WorkspaceKeyScope? {
        // FreshCoreTransport translates synthetic requests locally. It never owns a typed PG workspace.
        if coreServices != nil { return nil }
        guard let signer, let npub = NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) else { throw IdentityError.locked }
        let scope = WorkspaceKeyScope(origin: origin, signerNpub: npub, workspaceId: workspaceId)
        let identity = (signer as? IdentityService) ?? ((signer as? BoundSigner)?.inner as? IdentityService) ?? ((signer as? BoundarySigner)?.inner as? IdentityService)
        try await SyncEncryption.shared.probe(client: self, workspaceId: workspaceId, appNpub: appNpub, identity: identity, signerNpub: npub)
        return await SyncEncryption.shared.isEncrypted(scope) ? scope : nil
    }

    private func observeRejection(_ status: Int, _ data: Data, path: String) async {
        guard status == 422 || status == 409,
              let code = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["code"] as? String,
              let parts = SyncEncryption.split(path: path), let signer, let hex = try? await signer.publicKeyHex(),
              let npub = NostrKeys.npub(publicKeyHex: hex) else { return }
        let scope = WorkspaceKeyScope(origin: origin, signerNpub: npub, workspaceId: parts.workspaceId)
        if code == "plaintext_write_rejected" { await SyncEncryption.shared.rejectedPlaintext(scope) }
        if code == "stale_encryption_epoch" || code == "encryption_rotation_required" { await SyncEncryption.shared.forceReprobe(scope) }
    }

    /// Like `encryptedScope`, without any request: only what this device already knows.
    public func knownEncryptedScope(workspaceId: String) async -> WorkspaceKeyScope? {
        await syncScope(path: (try? TowerAPI.base(workspaceId)).map { $0 + "/x" } ?? "")
    }

    /// Decrypts typed records of an encrypted workspace before the caller (and so the local database) sees them. A
    /// workspace not yet known to be encrypted is probed the moment a response carries a sealed record, so ciphertext
    /// placeholders are never stored as content.
    func revealed(_ data: Data, path: String, appNpub: String?) async throws -> Data {
        guard let (workspaceId, rest) = SyncEncryption.split(path: path), !rest.hasPrefix("/sync-encryption") else { return data }
        let sync = SyncEncryption.shared
        if let scope = await syncScope(path: path) {
            do { return try await sync.reveal(data, scope: scope) }
            catch SyncEncryptionError.keyMissing {
                await sync.forceReprobe(scope)
                guard try await encryptedScope(workspaceId: workspaceId, appNpub: appNpub) == scope else { throw SyncEncryptionError.checking }
                return try await sync.reveal(data, scope: scope)
            }
        }
        guard data.range(of: Data("\"sync_enc\"".utf8)) != nil, let root = try? JSONSerialization.jsonObject(with: data),
              Self.containsEnvelope(root) else { return data }
        guard let appNpub, let scope = try await encryptedScope(workspaceId: workspaceId, appNpub: appNpub) else {
            if let signer, let npub = NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) {
                await sync.rejectedPlaintext(.init(origin: origin, signerNpub: npub, workspaceId: workspaceId))
            }
            throw SyncEncryptionError.checking
        }
        return try await sync.reveal(data, scope: scope)
    }

    private static func containsEnvelope(_ value: Any) -> Bool {
        if let rows = value as? [Any] { return rows.contains(where: containsEnvelope) }
        guard let row = value as? [String:Any] else { return false }
        if row["sync_enc"] is [String:Any] { return true }
        return row.values.contains(where: containsEnvelope)
    }

    private static func check(_ data: Data, _ response: HTTPURLResponse, path: String, method: String) throws {
        guard (200..<300).contains(response.statusCode) else {
            let failure = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw TowerError.http(status: response.statusCode, code: failure?["code"] as? String ?? failure?["error"] as? String,
                                  stage: Self.stage(path, method: method))
        }
    }

    /// Reads every page of a list route. Tower list routes cap `limit` at 200 and some return
    /// `next_cursor: null` always, so a full page without a cursor is reported, not silently truncated.
    public func list(path: String, appNpub: String?, key: String) async throws -> [Data] {
        var rows: [Data] = []
        var cursor: String?
        var seen = Set<String>()
        var pages = 0
        repeat {
            pages += 1
            guard pages <= 500 else { throw TowerError.listLimitReached(key) }
            var query = [URLQueryItem(name: "limit", value: "200")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let data = try await request(path: path, query: query, appNpub: appNpub)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let page = object[key] as? [[String: Any]] else { throw TowerError.malformed(key) }
            for row in page { rows.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])) }
            cursor = object["next_cursor"] as? String
            if let cursor {
                guard !cursor.isEmpty, seen.insert(cursor).inserted else { throw TowerError.malformed("\(key) cursor") }
            } else if object["has_more"] as? Bool == true || object["partial"] as? Bool == true || (page.count >= 200 && object["has_more"] as? Bool != false) {
                throw TowerError.listLimitReached(key)
            }
        } while cursor != nil
        return rows
    }
}
