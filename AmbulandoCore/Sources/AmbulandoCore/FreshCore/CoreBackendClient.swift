import Foundation

public struct CoreBackendBoundary: Codable, Sendable, Equatable {
    public let origin: String
    public let signerNpub: String
    public let serviceNpub: String
    public init(origin: TowerOrigin, signerNpub: String, serviceNpub: String) throws {
        self.origin = origin.description
        self.signerNpub = try CoreValidation.npub(signerNpub)
        self.serviceNpub = try CoreValidation.npub(serviceNpub)
    }
}

/// Original transport and signer only. It never forwards legacy Authorization or tries typed APIs.
public struct CoreBackendClient: Sendable {
    public let boundary: CoreBackendBoundary
    let origin: TowerOrigin
    let transport: HTTPTransport
    let signer: EventSigner
    let current: @Sendable () async -> CoreBackendBoundary?
    let writeActivity: WorkspaceActivity?

    public init(client: TowerClient, boundary: CoreBackendBoundary, writeActivity: WorkspaceActivity? = nil,
                currentBoundary: @escaping @Sendable () async -> CoreBackendBoundary?) throws {
        guard client.origin.description == boundary.origin, let signer = client.signer else { throw FreshCoreError("backend_boundary_mismatch") }
        self.boundary = boundary; origin = client.origin; transport = client.transport; self.signer = signer; current = currentBoundary; self.writeActivity = writeActivity
    }
    func scoped(to workspace: WorkspaceBoundary, currentWorkspace: @escaping @Sendable () async -> WorkspaceBoundary?) throws -> Self {
        let original = self
        return try Self(client: TowerClient(origin: origin, transport: transport, signer: signer), boundary: boundary, writeActivity: writeActivity) {
            guard await currentWorkspace() == workspace else { return nil }
            return await original.current()
        }
    }
    public func requireBoundary() async throws {
        try Task.checkCancellation()
        guard await current() == boundary else { throw FreshCoreError("backend_boundary_changed") }
    }
    func exchange(method: String, path: String, body: Data? = nil, query: [URLQueryItem] = [], profile: Int64? = nil,
                  contentType: String = "application/json", range: Range<Int>? = nil, total: Int? = nil) async throws -> (status: Int, body: Data) {
        try await requireBoundary()
        guard Self.allowedPath(path), ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else { throw TowerError.unsafePath }
        var components = URLComponents(url: origin.url, resolvingAgainstBaseURL: false)!
        components.path = path; components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw TowerError.unsafePath }
        guard NostrKeys.npub(publicKeyHex: try await signer.publicKeyHex()) == boundary.signerNpub else { throw FreshCoreError("identity_changed") }
        let mutating = method != "GET" && !["/query", "/sync", "/installation/preview"].contains(where: { path.hasSuffix($0) })
        let writeLease = try mutating ? writeActivity?.lease() : nil
        let auth = try await NIP98.authorization(url: url, method: method, body: body, signer: CoreBoundSigner(inner: signer, client: self))
        try await requireBoundary() // Identity changes while the signer is suspended must not dispatch.
        if let writeLease { try writeActivity?.check(writeLease) }
        var request = URLRequest(url: url)
        request.httpMethod = method; request.httpBody = body
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        } else { request.setValue("application/json", forHTTPHeaderField: "Accept") }
        if body != nil { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let profile { request.setValue(String(profile), forHTTPHeaderField: AppDataTransport.profileHeader) }
        let (data, response): (Data, HTTPURLResponse)
        if mutating, let writeActivity { (data, response) = try await WorkspaceHTTPTransport(base: transport, activity: writeActivity).send(request) }
        else { (data, response) = try await transport.send(request) }
        try await requireBoundary()
        if let writeLease { try writeActivity?.check(writeLease) }
        if let range, let total {
            guard response.statusCode == 206 else { throw FreshCoreError("range_unavailable", status: response.statusCode) }
            guard response.value(forHTTPHeaderField: "Content-Range") == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)",
                  data.count == range.count else { throw Multipart.invalid }
        }
        return (response.statusCode, data)
    }
    func send(method: String = "GET", path: String, body: CoreJSON? = nil, rawBody: Data? = nil,
              query: [URLQueryItem] = [], profile: Int64? = nil) async throws -> CoreJSON {
        let response = try await exchange(method: method, path: path, body: try rawBody ?? body?.canonicalData(), query: query, profile: profile)
        let value = try? CoreJSON.parse(response.body, limit: 4_000_000)
        guard (200..<300).contains(response.status) else {
            throw FreshCoreError(value?["code"]?.text ?? "core_backend_unavailable", status: response.status)
        }
        guard let value, value.fields != nil else { throw FreshCoreError("malformed_core_response") }
        return value
    }

    /// Closed route grammar for generic core contracts. No SQL, arbitrary URL or Autopilot proxy.
    static func allowedPath(_ path: String) -> Bool {
        let p = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.contains(".."), !path.contains("%"), !path.contains("?"), !path.contains("#"),
              p.count >= 4, Array(p.prefix(4)) == ["", "api", "v5", "workspaces"] else { return false }
        if p.count == 4 { return true }
        guard (try? CoreValidation.uuid(p[4])) != nil else { return false }
        if p.count == 5 { return true }
        if p.count == 6 { return ["capabilities", "installations", "authority", "authority-change"].contains(p[5]) }
        guard p.count >= 8, p[5] == "apps", (try? CoreValidation.npub(p[6])) != nil else { return false }
        let r = Array(p.dropFirst(7))
        if r.count == 1 { return ["installation", "manifest", "capabilities", "sync", "batch", "resources"].contains(r[0]) }
        if r == ["installation", "preview"] { return true }
        if r[0] == "resources" {
            if r.count == 2 { return ["graph", "transaction"].contains(r[1]) || (try? CoreValidation.uuid(r[1])) != nil }
            return r.count == 3 && (try? CoreValidation.uuid(r[1])) != nil && ["grants", "move-preview"].contains(r[2])
        }
        guard r.count >= 3, r[0] == "tables", r[1].range(of: "^[a-z][a-z0-9_]{0,62}$", options: .regularExpression) != nil else { return false }
        if r.count == 3 { return r[2] == "query" }
        guard r[2] == "rows", CoreValidation.token(r[3]) else { return false }
        if r.count == 4 { return true }
        if r.count == 5 { return ["history", "objects", "edit-sessions"].contains(r[4]) }
        if r.count >= 6, r[4] == "objects", r[5] == "multipart" {
            if r.count == 6 { return true }
            guard (try? CoreValidation.uuid(r[6])) != nil else { return false }
            return r.count == 7 || r.count == 8 && ["parts", "complete"].contains(r[7])
        }
        if r.count == 6 { return r[4] == "objects" && (try? CoreValidation.uuid(r[5])) != nil || r[4] == "edit-sessions" && r[5] == "acquire" }
        return r.count == 7 && r[4] == "edit-sessions" && (try? CoreValidation.uuid(r[5])) != nil && ["renew", "release"].contains(r[6])
    }
}

struct CoreBoundSigner: EventSigner {
    let inner: EventSigner
    let client: CoreBackendClient
    func publicKeyHex() async throws -> String { try await inner.publicKeyHex() }
    func sign(_ template: NostrEventTemplate) async throws -> NostrEvent {
        try await client.requireBoundary()
        let signed = try await inner.sign(template)
        try await client.requireBoundary()
        guard NostrKeys.npub(publicKeyHex: signed.pubkey) == client.boundary.signerNpub else { throw FreshCoreError("identity_changed") }
        return signed
    }
}

public struct CoreWorkspace: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let ownerNpub: String
    public let serviceNpub: String
    public let namespaceNpub: String
    init(_ value: CoreJSON, backend: CoreBackendBoundary) throws {
        guard let id = value["workspace_id"]?.text, let owner = value["workspace_owner_npub"]?.text,
              let namespace = value["workspace_service_npub"]?.text, value["service_npub"]?.text == backend.serviceNpub,
              let name = value["name"]?.text, !name.isEmpty, name.utf16.count <= 200,
              let description = value["description"]?.text, description.utf16.count <= 4096 else { throw FreshCoreError("malformed_core_workspace") }
        self.id = try CoreValidation.uuid(id); ownerNpub = try CoreValidation.npub(owner)
        serviceNpub = backend.serviceNpub; namespaceNpub = try CoreValidation.npub(namespace)
        let identity = CoreJSON.array(["nstack-workspace-v1", backend.serviceNpub, owner, id].map(CoreJSON.string))
        guard namespace == NostrKeys.npub(publicKeyHex: SHA256Hex.of(try identity.canonicalData())) else { throw FreshCoreError("workspace_namespace_mismatch") }
        self.name = name; self.description = description
    }
}

public struct CoreWorkspaceCreateIntent: Codable, Sendable, Equatable {
    public let boundary: CoreBackendBoundary
    public let workspaceId: String
    public let body: Data
    public init(boundary: CoreBackendBoundary, name: String, description: String = "", workspaceId: String = UUID().uuidString.lowercased()) throws {
        self.workspaceId = try CoreValidation.uuid(workspaceId); self.boundary = boundary
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 200, description.utf16.count <= 4096, !name.contains("\0"), !description.contains("\0") else { throw FreshCoreError("invalid_workspace_name") }
        body = try CoreJSON.object(["workspace_id": .string(workspaceId), "name": .string(name), "description": .string(description)]).canonicalData()
    }
}

extension CoreBackendClient {
    public func workspaces() async throws -> [CoreWorkspace] {
        var after: String?, rows: [CoreWorkspace] = []
        for _ in 0..<100 {
            var query = [URLQueryItem(name: "limit", value: "100")]
            if let after { query.append(URLQueryItem(name: "after", value: after)) }
            let value = try await send(path: "/api/v5/workspaces", query: query)
            guard let page = value["workspaces"]?.values, page.count <= 100, let more = value["has_more"]?.flag else { throw FreshCoreError("malformed_workspace_page") }
            var previous = after
            for raw in page {
                let row = try CoreWorkspace(raw, backend: boundary)
                guard previous == nil || row.id > previous! else { throw FreshCoreError("workspace_page_order") }
                previous = row.id; rows.append(row)
            }
            if !more { guard value["next_after"] == .null else { throw FreshCoreError("malformed_workspace_page") }; return rows }
            guard !page.isEmpty, value["next_after"]?.text == previous else { throw FreshCoreError("malformed_workspace_page") }
            after = previous
        }
        throw FreshCoreError("workspace_list_limit")
    }
    public func workspace(_ id: String) async throws -> CoreWorkspace {
        let value = try await send(path: "/api/v5/workspaces/" + CoreValidation.uuid(id))
        guard let raw = value["workspace"] else { throw FreshCoreError("malformed_core_workspace") }
        let workspace = try CoreWorkspace(raw, backend: boundary)
        guard workspace.id == id else { throw FreshCoreError("workspace_binding_mismatch") }; return workspace
    }
    public func createWorkspace(_ intent: CoreWorkspaceCreateIntent) async throws -> CoreWorkspace {
        guard intent.boundary == boundary else { throw FreshCoreError("create_intent_mismatch") }
        _ = try CoreValidation.uuid(intent.workspaceId)
        let body = try CoreJSON.parse(intent.body)
        guard body["workspace_id"]?.text == intent.workspaceId else { throw FreshCoreError("create_intent_mismatch") }
        let value = try await send(method: "POST", path: "/api/v5/workspaces", rawBody: intent.body)
        guard let raw = value["workspace"] else { throw FreshCoreError("malformed_core_workspace") }
        let row = try CoreWorkspace(raw, backend: boundary)
        guard row.id == intent.workspaceId, row.ownerNpub == boundary.signerNpub, row.name == body["name"]?.text, row.description == body["description"]?.text else { throw FreshCoreError("create_intent_mismatch") }
        return row
    }
    public func capabilities(workspaceId: String, requiring requirements: [String: Int64]) async throws -> CoreJSON {
        let value = try await send(path: "/api/v5/workspaces/" + CoreValidation.uuid(workspaceId) + "/capabilities")
        guard value["contract"]?.text == "nstack-core-capabilities-v1", value["workspace_id"]?.text == workspaceId,
              value["ready"]?.flag == true, let features = value["features"]?.values, features.count <= 128 else { throw FreshCoreError("core_capability_contract_mismatch") }
        var ids = Set<String>()
        for f in features { guard let id = f["id"]?.text, ids.insert(id).inserted, f["version"]?.number ?? 0 > 0, f["ready"]?.flag != nil else { throw FreshCoreError("malformed_core_capabilities") } }
        for (id, version) in requirements {
            guard version > 0, features.contains(where: { $0["id"]?.text == id && $0["ready"]?.flag == true && ($0["version"]?.number ?? 0) >= version }) else { throw FreshCoreError("required_core_capability_unavailable") }
        }
        return value
    }
}
