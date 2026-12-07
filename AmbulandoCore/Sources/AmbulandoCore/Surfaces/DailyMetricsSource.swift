import Foundation

/// Scoped authorization/version checks reuse verified immutable bytes until the File actually changes.
actor DailyMetricsSource {
    let api: TowerAPI
    let workspace: String
    let app: String
    let viewer: String
    let codeFile: String
    let code: FileNappletCode
    var previous: FileNappletData?
    init(api: TowerAPI, workspace: String, app: String, viewer: String, codeFile: String, code: FileNappletCode) {
        self.api = api; self.workspace = workspace; self.app = app; self.viewer = viewer; self.codeFile = codeFile; self.code = code
    }
    func read() async throws -> FileNappletData {
        let result = try await api.dailyMetricsSource(workspace: workspace, app: app, viewer: viewer, codeFile: codeFile, code: code, previous: previous)
        previous = result; return result
    }
}

extension TowerAPI {
    private func dailyMetricsHead(workspace: String, app: String, file: String, mime: String, limit: Int) async throws -> (String, Int, String) {
        let history = try object(try await client.request(path: try Self.base(workspace) + "/files/" + Self.uuid(file) + "/versions", query: [URLQueryItem(name: "limit", value: "1")], appNpub: app), "tracker head")
        guard lowerUUID(history["file_id"] as? String) == file, let version = lowerUUID(history["current_version_id"] as? String),
              let head = (history["versions"] as? [[String: Any]])?.first, lowerUUID(head["id"] as? String) == version,
              head["content_type"] as? String == mime, let size = flexibleInt(head["size_bytes"]), (0...limit).contains(size),
              let sha = head["sha256_hex"] as? String, sha.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw FileNappletError.invalid }
        return (version, size, sha)
    }
    func dailyMetricsSource(workspace: String, app: String, viewer: String, codeFile: String, code: FileNappletCode, previous: FileNappletData?) async throws -> FileNappletData {
        guard let binding = code.binding else { throw FileNappletError.invalid }
        let codeRow = try await nappletFile(workspace: workspace, app: app, id: codeFile)
        guard try FileNappletBinding.parse(html: code.html, metadata: rawJSON(codeRow["metadata"] as? [String: Any] ?? [:])) == binding else { throw FileNappletError.unavailable }
        let codeHead = try await dailyMetricsHead(workspace: workspace, app: app, file: codeFile, mime: "text/html", limit: 4 * 1024 * 1024)
        guard codeHead.0 == code.versionId, codeHead.1 == Data(code.html.utf8).count, codeHead.2 == code.sha256 else { throw FileNappletError.unavailable }
        let row = try await nappletFile(workspace: workspace, app: app, id: binding.dataFileId)
        guard let channel = lowerUUID(row["channel_id"] as? String) else { throw FileNappletError.unavailable }
        let result = try object(try await client.request(path: try Self.base(workspace) + "/channels/" + Self.uuid(channel), appNpub: app), "tracker private channel")
        guard let c = result["channel"] as? [String: Any], lowerUUID(c["id"] as? String) == channel,
              lowerUUID(c["workspace_id"] as? String) == workspace, c["kind"] as? String == "dm", c["participant_npubs"] as? [String] == [viewer],
              c["archived_at"] == nil || c["archived_at"] is NSNull else { throw FileNappletError.unavailable }
        let head = try await dailyMetricsHead(workspace: workspace, app: app, file: binding.dataFileId, mime: "application/json", limit: TrackerDocument.maxBytes)
        if let previous, previous.versionId == head.0 {
            guard previous.bytes.count == head.1, SHA256Hex.of(previous.bytes) == head.2 else { throw FileNappletError.invalid }
            return FileNappletData(bytes: previous.bytes, versionId: head.0, canWrite: TrackerDocument.boolean(row["can_write"]) == true, channelId: channel)
        }
        // A changed source is fetched/verified in full and subsequently compared to the immutable import anchor.
        let (bytes, version) = try await nappletBytes(workspace: workspace, app: app, file: row, mime: "application/json", limit: TrackerDocument.maxBytes)
        try TrackerDocument.validate(bytes)
        return FileNappletData(bytes: bytes, versionId: version, canWrite: TrackerDocument.boolean(row["can_write"]) == true, channelId: channel)
    }
}
