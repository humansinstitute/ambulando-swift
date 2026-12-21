import Foundation

/// Pin consent to the local head, never to the newest entry in a server response.
public struct FileBlossom: Equatable, Sendable {
    let workspace, file, version, object: String
    let hash: String?
    let number: Int?

    public init?(_ record: FileRecord) {
        guard !record.archived, let object = record.storageObjectId,
              let row = try? JSONSerialization.jsonObject(with: record.raw) as? [String: Any] else { return nil }
        let head = row["current_version"] as? [String: Any] ?? [:]
        guard let id = lowerUUID(head["id"] as? String ?? row["current_version_id"] as? String),
              row["current_version_id"] == nil || lowerUUID(row["current_version_id"] as? String) == id,
              head["storage_object_id"] == nil || lowerUUID(head["storage_object_id"] as? String) == object else { return nil }
        workspace = record.workspaceId
        file = record.id
        version = id
        self.object = object
        hash = record.sha256
        number = flexibleInt(head["version_number"])
    }

    public enum Status: Equatable, Sendable {
        case denied, ready(Int), shared(String, byYou: Bool)
    }

    private struct Response: Decodable {
        struct Version: Decodable {
            let version_id, storage_object_id: String
            let version_number: Int
            let sha256_hex, blossom_url: String?
            let available, `public`, published_by_you: Bool
        }
        let file_id: String
        let can_publish: Bool
        let versions: [Version]
    }

    func request(publish: Bool, send: (String, String) async throws -> Data) async throws -> Status {
        let base = try TowerAPI.base(workspace) + "/files/" + TowerAPI.uuid(file)
        let path = try publish ? base + "/versions/" + TowerAPI.uuid(version) + "/blossom" : base + "/blossom"
        let data = try await send(publish ? "PUT" : "GET", path)
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.file_id == file, let row = response.versions.first(where: { $0.version_id == version }),
              row.available, row.version_number > 0, number == nil || row.version_number == number, row.storage_object_id == object,
              let digest = row.sha256_hex, digest.count == 64, digest.allSatisfy({ $0.isHexDigit }),
              hash == nil || digest == hash else { throw TowerError.malformed("Blossom version") }
        if row.public {
            guard let link = row.blossom_url, let url = URL(string: link),
                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.lastPathComponent == digest,
                  url.absoluteString == link else { throw TowerError.malformed("Blossom link") }
            return .shared(link, byYou: row.published_by_you)
        }
        guard !publish else { throw TowerError.malformed("Publication unconfirmed") }
        return response.can_publish ? .ready(row.version_number) : .denied
    }

    public struct Panel {
        public private(set) var target: FileBlossom?
        public private(set) var status: Status?
        public private(set) var pending: UUID?
        public private(set) var consent: FileBlossom?
        public init() {}

        public mutating func ask() {
            if case .ready = status { consent = target }
        }

        public mutating func cancel() { consent = nil }

        public mutating func begin(_ target: FileBlossom, publish: Bool) -> UUID? {
            if publish {
                guard consent == target, self.target == target, pending == nil, case .ready = status else { return nil }
            }
            consent = nil
            self.target = target
            status = nil
            pending = UUID()
            return pending
        }

        public mutating func finish(_ token: UUID, _ result: Status?) {
            guard pending == token else { return }
            pending = nil
            status = result
        }
    }
}

extension WorkspaceSync {
    public func blossom(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord,
                        target: FileBlossom, publish: Bool) async throws -> FileBlossom.Status {
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        guard boundary.workspaceId == target.workspace else { throw CancellationError() }
        return try await engine.perform("blossom:\(boundary.id):\(target.file):\(target.version):\(publish)") {
            try await self.identity.requireSigner(npub: connection.signerNpub)
            let api = self.api(origin: try TowerOrigin(connection.origin))
            guard try await api.client.encryptedScope(workspaceId: workspace.id, appNpub: workspace.appNpub) == nil,
                  let record = try await self.store.reader.file(workspaceId: workspace.id, id: target.file),
                  FileBlossom(record) == target else { throw CancellationError() }
            return try await target.request(publish: publish) { method, path in
                try Task.checkCancellation()
                return try await api.client.request(method: method, path: path, appNpub: workspace.appNpub)
            }
        }
    }
}
