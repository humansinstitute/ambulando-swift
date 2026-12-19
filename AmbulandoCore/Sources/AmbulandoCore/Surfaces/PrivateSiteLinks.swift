import Foundation

/// Discovery metadata only. A link is never a package, installation or permission.
public struct PrivateSiteLink: Codable, Equatable, Sendable {
    public let schema: Int
    public let workspace_id, file_id, channel_id, title, alias, sha256: String
    public let revision: Int
    public let version_id: String?

    public init(workspace: String, file: String, channel: String, title: String, alias: String,
                sha256: String, revision: Int, version: String?) {
        schema = 1
        workspace_id = workspace.lowercased()
        file_id = file.lowercased()
        channel_id = channel.lowercased()
        self.title = title
        self.alias = alias
        self.sha256 = sha256
        self.revision = revision
        version_id = version?.lowercased()
    }

    func valid(in boundary: WorkspaceBoundary) -> Bool {
        schema == 1 && workspace_id == boundary.workspaceId && revision > 0 &&
        lowerUUID(file_id) == file_id && lowerUUID(channel_id) == channel_id &&
        lowerUUID(version_id) == version_id && sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil &&
        !title.isEmpty && title.utf8.count <= 256 && !alias.isEmpty && alias.utf8.count <= 128
    }

    func key(_ owner: String) -> String {
        SHA256Hex.of(owner + "-" + workspace_id.lowercased() + "-" + file_id.lowercased())
    }
}

struct PrivateSiteDirectory: Sendable {
    static let collection = "ambulando_nsite_installs_v1"
    let boundary: WorkspaceBoundary
    let client: TowerClient
    let path: String

    init(boundary: WorkspaceBoundary, client: TowerClient) throws {
        guard NostrKeys.isValidNpub(boundary.appNpub), boundary.origin == client.origin.description else {
            throw TowerError.unsafePath
        }
        self.boundary = boundary
        self.client = client
        path = try TowerAPI.base(boundary.workspaceId) + "/apps/\(boundary.appNpub)/db/\(Self.collection)/rows"
    }

    struct Row: Codable {
        let row_id, owner_npub, visibility: String
        let data: PrivateSiteLink
    }

    // App rows have no protection envelope. A cached sync decision cannot
    // authorize a later page or write, even within the same refresh.
    private func requireStandardWorkspace() async throws {
        struct Identity: Decodable { let workspace_id, app_npub: String }
        struct State: Decodable { let workspace_id, mode: String; let identity: Identity? }
        struct SyncState: Decodable { let workspace_id, app_npub: String?; let identity: Identity?; let enabled: Bool }
        func matches(_ identity: Identity?) -> Bool {
            guard let identity else { return true }
            return identity.workspace_id == boundary.workspaceId && identity.app_npub == boundary.appNpub
        }
        func absent(_ fields: [String], in data: Data) -> Bool {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return fields.allSatisfy { object[$0] == nil || object[$0] is NSNull }
        }
        let workspace = boundary.workspaceId
        let base = try TowerAPI.base(workspace)
        let state = try await client.exchange(method: "GET", path: base + "/encryption/state",
                                              appNpub: boundary.appNpub, jsonBody: nil)
        guard state.status == 200, let mode = try? JSONDecoder().decode(State.self, from: state.body),
              mode.workspace_id == workspace, matches(mode.identity), mode.mode == "standard",
              absent(["active_epoch", "key_id"], in: state.body) else {
            throw FreshCoreError("standard_workspace_required")
        }
        let sync = try await client.exchange(method: "GET", path: base + "/sync-encryption",
                                             appNpub: boundary.appNpub, jsonBody: nil)
        guard sync.status == 200, let protection = try? JSONDecoder().decode(SyncState.self, from: sync.body),
              !protection.enabled, absent(["epoch", "protocol", "encryption_epoch"], in: sync.body),
              // v4 returns identity alongside enabled. Check every supplied boundary.
              (protection.workspace_id ?? protection.identity?.workspace_id) == workspace,
              matches(protection.identity), protection.app_npub == nil || protection.app_npub == boundary.appNpub else {
            throw FreshCoreError("standard_workspace_required")
        }
    }

    func list() async throws -> (links: [PrivateSiteLink], occupied: Set<String>) {
        var occupied = Set<String>()
        let owner = boundary.signerNpub
        var found = [String: PrivateSiteLink]()
        var offset = 0
        while true {
            try await requireStandardWorkspace()
            let bytes = try await client.request(path: path, query: [
                .init(name: "visibility", value: "private"), .init(name: "owner_npub", value: owner),
                .init(name: "limit", value: "100"), .init(name: "offset", value: String(offset))
            ], appNpub: boundary.appNpub)
            guard let page = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  page["workspace_id"] as? String == boundary.workspaceId,
                  page["app_npub"] as? String == boundary.appNpub,
                  page["collection"] as? String == Self.collection,
                  let rows = page["rows"] as? [Any], rows.count <= 100 else { throw TowerError.malformed("app rows") }
            for case let raw as [String: Any] in rows {
                if let id = raw["row_id"] as? String { occupied.insert(id) }
                guard raw["app_npub"] as? String == boundary.appNpub,
                      raw["collection"] as? String == Self.collection,
                      let row = try? JSONDecoder().decode(Row.self, from: rawJSON(raw)),
                      row.owner_npub == owner, row.visibility == "private", row.data.valid(in: boundary),
                      row.row_id == row.data.key(owner) else { continue }
                if found[row.row_id] == nil { found[row.row_id] = row.data }
            }
            offset += rows.count
            if rows.count < 100 { return (found.values.sorted { $0.file_id < $1.file_id }, occupied) }
            guard offset < 10000 else { throw TowerError.malformed("app row pagination") }
        }
    }

    func create(_ link: PrivateSiteLink) async throws {
        guard link.valid(in: boundary) else { throw TowerError.malformed("private site link") }
        let owner = boundary.signerNpub
        try await requireStandardWorkspace()
        let row = Row(row_id: link.key(owner), owner_npub: owner, visibility: "private", data: link)
        do {
            _ = try await client.request(method: "POST", path: path, appNpub: boundary.appNpub,
                                         jsonBody: JSONEncoder().encode(row))
        } catch TowerError.http(409, "row_conflict", _) {
            // Another client created the row. Never patch, even for a newer local installation.
        }
    }
}
