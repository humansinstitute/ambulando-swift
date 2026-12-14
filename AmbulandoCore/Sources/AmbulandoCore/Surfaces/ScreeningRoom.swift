import Foundation

/// A submission is a channel File. Its author may nominate revisions, never storage locations or credentials.
public struct ScreeningProject: Sendable, Equatable, Identifiable {
    public struct Film: Sendable, Equatable, Identifiable {
        public let id: String
        public let submitted: String
        public let title: String
        public let note: String
    }
    public let id: String
    public let workspace: String
    public let channel: String
    public let version: String
    public let title: String
    public let detail: String
    public let films: [Film]

    public static let suffix = ".screening.json"
    static let limit = 256 * 1024

    static func accepts(_ file: FileRecord) -> Bool {
        !file.archived && file.displayName.lowercased().hasSuffix(suffix) &&
        file.contentType?.lowercased() == "application/json"
    }

    init(bytes: Data, file: FileRecord, version: String) throws {
        guard Self.accepts(file), bytes.count <= Self.limit,
              let body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              body["schema"] as? String == "ambulando.screening.v1",
              lowerUUID(body["workspace_id"] as? String) == file.workspaceId,
              lowerUUID(body["channel_id"] as? String) == file.channelId,
              let videos = body["videos"] as? [[String: Any]], (1...32).contains(videos.count)
        else { throw ScreeningError.invalid }
        func label(_ value: Any?, limit: Int, required: Bool = false) throws -> String {
            if !required, value == nil || value is NSNull { return "" }
            guard let text = value as? String, text.count <= limit else { throw ScreeningError.invalid }
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !required || !clean.isEmpty else { throw ScreeningError.invalid }
            return clean
        }
        self.id = file.id
        self.workspace = file.workspaceId
        self.channel = file.channelId
        self.version = version
        self.title = try label(body["title"], limit: 120, required: true)
        self.detail = try label(body["description"], limit: 1000)
        var seen = Set<String>()
        self.films = try videos.map { row in
            guard let fileId = lowerUUID(row["file_id"] as? String), seen.insert(fileId).inserted,
                  let versionId = lowerUUID(row["version_id"] as? String) else { throw ScreeningError.invalid }
            return Film(id: fileId, submitted: versionId, title: try label(row["title"], limit: 120, required: true),
                        note: try label(row["note"], limit: 500))
        }
    }
}

public enum ScreeningError: LocalizedError, Sendable {
    case invalid, unavailable, changed, integrity, unsupported, tooLarge
    public var errorDescription: String? {
        switch self {
        case .invalid: "The submission is incomplete or belongs to another channel."
        case .unavailable: "The file or selected revision is unavailable in this channel."
        case .changed: "The project has changed. Reopen it to load the current submission."
        case .integrity: "The downloaded file failed verification."
        case .unsupported: "This video format is unavailable on this device."
        case .tooLarge: "This video needs a storage connection that supports large media transfers."
        }
    }
}

public struct ScreeningCut: Sendable, Identifiable, Equatable {
    public let id: String
    public let number: Int
    public let createdAt: String
    public let size: Int
    public let type: String
    public let latest: Bool
    let file: String
    let hash: String
    let objectId: String?

    init(row: [String: Any], file: FileRecord, head: String) throws {
        guard let id = lowerUUID(row["id"] as? String),
              lowerUUID(row["file_id"] as? String) == file.id,
              lowerUUID(row["workspace_id"] as? String) == file.workspaceId,
              let number = flexibleInt(row["version_number"]), number > 0,
              let size = flexibleInt(row["size_bytes"]), size > 0,
              let type = (row["content_type"] as? String)?.lowercased(),
              let sha = (row["sha256_hex"] as? String)?.lowercased(), CoreValidation.hash(sha)
        else { throw ScreeningError.unavailable }
        self.id = id
        self.number = number
        self.createdAt = row["created_at"] as? String ?? ""
        self.size = size
        self.type = type
        self.latest = id == head
        self.hash = sha
        self.file = file.id
        self.objectId = lowerUUID(row["storage_object_id"] as? String)
    }

    func verify(_ bytes: Data) throws {
        guard bytes.count == size, SHA256Hex.of(bytes) == hash else { throw ScreeningError.integrity }
    }
}

extension StoreReader {
    /// Filter before any UI paging limit. Other File types (including HTML preview assets) never displace projects.
    public func screeningFiles(workspaceId: String) throws -> [FileRecord] {
        let s = try db.prepare("""
        SELECT \(Self.fileColumns) FROM files WHERE workspace_id = ? AND archived = 0
          AND display_name LIKE '%.screening.json' AND lower(content_type) = 'application/json'
          AND channel_id IN (SELECT id FROM channels WHERE workspace_id = ?)
        ORDER BY updated_at DESC, id
        """)
        try s.bind([.text(workspaceId), .text(workspaceId)])
        var rows: [FileRecord] = []
        while try s.step() { rows.append(Self.file(s, workspaceId: workspaceId)) }
        return rows
    }
}

extension TowerAPI {
    private func screeningFile(_ w: WorkspaceRecord, id: String, channel: String) async throws -> FileRecord {
        let row = try await nappletFile(workspace: w.id, app: w.appNpub, id: id)
        let file = try FileRecord(raw: rawJSON(row))
        guard !file.archived, file.channelId == channel else { throw ScreeningError.unavailable }
        return file
    }

    private func screeningVersions(_ w: WorkspaceRecord, file: FileRecord) async throws -> [ScreeningCut] {
        let path = try Self.base(w.id) + "/files/" + Self.uuid(file.id) + "/versions"
        var cursor: String?
        var seen = Set<String>()
        var result = [ScreeningCut]()
        var head: String?
        repeat {
            var query = [URLQueryItem(name: "limit", value: "200")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let data = try await client.request(path: path, query: query, appNpub: w.appNpub)
            let page = try object(data, "revision history")
            guard lowerUUID(page["file_id"] as? String) == file.id,
                  let current = lowerUUID(page["current_version_id"] as? String), head == nil || head == current,
                  let rows = page["versions"] as? [[String: Any]] else { throw ScreeningError.unavailable }
            head = current
            for row in rows {
                let revision = try ScreeningCut(row: row, file: file, head: current)
                guard seen.insert(revision.id).inserted else { throw ScreeningError.changed }
                result.append(revision)
            }
            cursor = page["next_cursor"] as? String
            if cursor != nil && (rows.isEmpty || result.count >= 10_000) { throw TowerError.listLimitReached("video revisions") }
            if cursor == nil && page["has_more"] as? Bool == true { throw TowerError.listLimitReached("video revisions") }
        } while cursor != nil
        guard result.contains(where: \.latest) else { throw ScreeningError.unavailable }
        return result.sorted { $0.number > $1.number }
    }

    private func screeningBytes(_ w: WorkspaceRecord, revision: ScreeningCut) async throws -> Data {
        let path = try Self.base(w.id) + "/files/" + Self.uuid(revision.file) + "/versions/" + Self.uuid(revision.id) + "/object"
        let bytes = try await client.request(path: path, appNpub: w.appNpub)
        try Task.checkCancellation()
        try revision.verify(bytes)
        return bytes
    }

    func screeningProject(_ w: WorkspaceRecord, id: String, channel: String) async throws -> ScreeningProject {
        let file = try await screeningFile(w, id: id, channel: channel)
        guard ScreeningProject.accepts(file),
              let revision = try await screeningVersions(w, file: file).first(where: \.latest),
              revision.type == "application/json", revision.size <= ScreeningProject.limit else { throw ScreeningError.invalid }
        let bytes = try await screeningBytes(w, revision: revision)
        return try ScreeningProject(bytes: bytes, file: file, version: revision.id)
    }

    func screeningCuts(_ w: WorkspaceRecord, project: ScreeningProject, film: ScreeningProject.Film) async throws -> [ScreeningCut] {
        guard project.workspace == w.id, project.films.contains(film) else { throw ScreeningError.invalid }
        let file = try await screeningFile(w, id: film.id, channel: project.channel)
        guard file.contentType?.lowercased().hasPrefix("video/") == true else { throw ScreeningError.unavailable }
        let cuts = try await screeningVersions(w, file: file).filter { $0.type.hasPrefix("video/") }
        guard !cuts.isEmpty else { throw ScreeningError.unavailable }
        return cuts
    }

    func screeningMedia(_ w: WorkspaceRecord, project: ScreeningProject, film: ScreeningProject.Film,
                        cut: ScreeningCut, boundary: WorkspaceBoundary?) async throws -> ScreeningMedia {
        guard project.workspace == w.id, project.films.contains(film), cut.file == film.id else { throw ScreeningError.invalid }
        let manifest = try await screeningFile(w, id: project.id, channel: project.channel)
        let row = try object(manifest.raw, "project")
        guard ScreeningProject.accepts(manifest), lowerUUID(row["current_version_id"] as? String) == project.version else { throw ScreeningError.changed }
        let video = try await screeningFile(w, id: film.id, channel: project.channel)
        guard video.contentType?.lowercased().hasPrefix("video/") == true else { throw ScreeningError.unavailable }
        // Only self-contained movie formats. Never forward author-supplied URLs or network playlists to AVPlayer.
        guard ["video/mp4", "video/quicktime", "video/x-m4v"].contains(cut.type) else { throw ScreeningError.unsupported }
        if cut.size <= Self.maxDownloadBytes {
            return .memory(try await screeningBytes(w, revision: cut))
        }
        guard let boundary, let storage = cut.objectId else { throw ScreeningError.tooLarge }
        let immutable = FileRecord(workspaceId: w.id, id: video.id, scopeId: video.scopeId, channelId: video.channelId,
                                   folderId: nil, storageObjectId: storage, displayName: video.displayName, contentType: cut.type,
                                   sizeBytes: cut.size, sha256: cut.hash, createdAt: cut.createdAt, updatedAt: cut.createdAt)
        let endpoint: TransferEndpoint = client.coreServices.map { .application($0.app) } ?? .channel(client, boundary)
        let resource = try TransferResource(endpoint: endpoint, file: immutable)
        _ = try await resource.read(0..<1)
        return .stream(resource)
    }
}

public enum ScreeningMedia: Sendable {
    case memory(Data)
    case stream(TransferResource)
    public var size: Int {
        switch self { case .memory(let data): data.count; case .stream(let resource): resource.size }
    }
    public func read(_ range: Range<Int>) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= size, !range.isEmpty else { throw ScreeningError.integrity }
        switch self {
        case .memory(let data): return data.subdata(in: range)
        case .stream(let resource): return try await resource.read(range)
        }
    }
}

extension WorkspaceSync {
    public func screeningProject(_ c: ConnectionRecord, _ w: WorkspaceRecord, file: FileRecord) async throws -> ScreeningProject {
        guard w.id == file.workspaceId else { throw ScreeningError.invalid }
        return try await engine.perform("screen-project:\(w.id):\(file.id)") {
            try await identity.requireReader(npub: c.signerNpub)
            return try await api(origin: TowerOrigin(c.origin)).screeningProject(w, id: file.id, channel: file.channelId)
        }
    }

    public func screeningCuts(_ c: ConnectionRecord, _ w: WorkspaceRecord, project: ScreeningProject,
                              film: ScreeningProject.Film) async throws -> [ScreeningCut] {
        try await engine.perform("screen-cuts:\(w.id):\(film.id)") {
            try await identity.requireReader(npub: c.signerNpub)
            return try await api(origin: TowerOrigin(c.origin)).screeningCuts(w, project: project, film: film)
        }
    }

    public func screeningMedia(_ c: ConnectionRecord, _ w: WorkspaceRecord, project: ScreeningProject,
                               film: ScreeningProject.Film, cut: ScreeningCut) async throws -> ScreeningMedia {
        try await engine.perform("screen-media:\(w.id):\(film.id):\(cut.id)") {
            try await identity.requireReader(npub: c.signerNpub)
            let result = try await api(origin: TowerOrigin(c.origin)).screeningMedia(w, project: project, film: film, cut: cut, boundary: boundary)
            try await identity.requireReader(npub: c.signerNpub)
            return result
        }
    }
}
