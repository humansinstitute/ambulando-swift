import Foundation

/// Identity a page session's references are bound to. Any change invalidates every reference and handle.
public struct NappletBridgeBinding: Hashable, Sendable {
    public let context: NappletRuntimeContext
    public let installation: String
    public let digest: String
    public let session: String
    public init(context: NappletRuntimeContext, installation: String, digest: String, session: String) {
        self.context = context; self.installation = installation; self.digest = digest; self.session = session
    }
}

/// In-memory references for one mounted document. Nothing here is persisted or shared between pages.
public actor NappletBridgeSession {
    struct FileRef: Equatable, Sendable { let file: String; let channel: String }
    public struct MediaHandle: Equatable, Sendable {
        public let sourceFile: String
        public let sourceVersion: String
        public let channel: String
        public let file: String
        public let version: String
        public let title: String
        public let label: String
        public let type: String
        public let size: Int
        public let sha256: String
        let expires: Date
    }
    public static let handleLifetime: TimeInterval = 15 * 60
    public nonisolated let binding: NappletBridgeBinding
    private let now: @Sendable () -> Date
    private var refs: [String: FileRef] = [:]
    private var handles: [String: MediaHandle] = [:]
    private var closed = false
    public init(binding: NappletBridgeBinding, now: @escaping @Sendable () -> Date = Date.init) { self.binding = binding; self.now = now }

    static func token() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { preconditionFailure("CSPRNG unavailable") }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    func reference(file: String, channel: String) throws -> String {
        guard !closed, refs.count < 5000 else { throw NappletBridgeFailure.unavailable }
        if let existing = refs.first(where: { $0.value == FileRef(file: file, channel: channel) })?.key { return existing }
        let t = Self.token(); refs[t] = FileRef(file: file, channel: channel); return t
    }
    func resolve(ref: String) throws -> FileRef {
        guard !closed, let r = refs[ref] else { throw NappletBridgeFailure.unavailable }; return r
    }
    func issue(_ h: MediaHandle) throws -> String {
        guard !closed else { throw NappletBridgeFailure.unavailable }
        handles = handles.filter { $0.value.expires > now() }
        guard handles.count < 5000 else { throw NappletBridgeFailure.unavailable }
        let t = Self.token(); handles[t] = h; return t
    }
    func mediaHandle(sourceFile: String, sourceVersion: String, channel: String, file: String, version: String,
                     title: String, label: String, type: String, size: Int, sha256: String) -> MediaHandle {
        MediaHandle(sourceFile: sourceFile, sourceVersion: sourceVersion, channel: channel, file: file, version: version,
                    title: title, label: label, type: type, size: size, sha256: sha256, expires: now().addingTimeInterval(Self.handleLifetime))
    }
    /// Forged, expired and closed-session handles are indistinguishable to the frame.
    public func handle(_ token: String) throws -> MediaHandle {
        guard !closed, NappletRuntimeRequest.token(token), let h = handles[token] else { throw NappletBridgeFailure.unavailable }
        guard h.expires > now() else { handles[token] = nil; throw NappletBridgeFailure.unavailable }
        return h
    }
    public func close() { closed = true; refs.removeAll(); handles.removeAll() }
    public var isClosed: Bool { closed }
}

/// One immutable File revision from NStack's version history.
struct NappletRevision: Sendable, Equatable {
    let id: String, number: Int, createdAt: String, size: Int, type: String, sha256: String
    init(row: [String: Any], file: String, workspace: String) throws {
        guard let id = lowerUUID(row["id"] as? String), lowerUUID(row["file_id"] as? String) == file,
              lowerUUID(row["workspace_id"] as? String) == workspace,
              let number = flexibleInt(row["version_number"]), number > 0, let size = flexibleInt(row["size_bytes"]), size >= 0,
              let type = (row["content_type"] as? String)?.lowercased(),
              let sha = (row["sha256_hex"] as? String)?.lowercased(), CoreValidation.hash(sha) else { throw NappletBridgeFailure.unavailable }
        self.id = id; self.number = number; self.createdAt = row["created_at"] as? String ?? ""; self.size = size; self.type = type; self.sha256 = sha
    }
}

extension TowerAPI {
    static let bridgeDocumentLimit = 256 * 1024
    public static let bridgeMediaTypes: Set<String> = ["video/mp4", "video/quicktime", "video/x-m4v", "audio/mp4", "audio/x-m4a", "audio/mpeg"]

    func bridgeFile(_ w: String, app: String, id: String) async throws -> (FileRecord, String) {
        do {
            let row = try await nappletFile(workspace: w, app: app, id: id)
            let file = try FileRecord(raw: rawJSON(row))
            guard !file.archived, file.workspaceId == w, let head = lowerUUID(row["current_version_id"] as? String) else { throw NappletBridgeFailure.unavailable }
            return (file, head)
        } catch { throw NappletBridgeFailure.from(error) }
    }

    /// Complete history, newest first. A changed head while paging is reported rather than merged.
    func bridgeHistory(_ w: String, app: String, file: String) async throws -> (head: String, revisions: [NappletRevision]) {
        do {
            let path = try Self.base(w) + "/files/" + Self.uuid(file) + "/versions"
            var cursor: String?, head: String?, seen = Set<String>(), rows: [NappletRevision] = []
            repeat {
                var query = [URLQueryItem(name: "limit", value: "200")]
                if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
                let page = try object(try await client.request(path: path, query: query, appNpub: app), "revision history")
                guard lowerUUID(page["file_id"] as? String) == file, let current = lowerUUID(page["current_version_id"] as? String),
                      head == nil || head == current, let list = page["versions"] as? [[String: Any]] else { throw NappletBridgeFailure.unavailable }
                head = current
                for row in list {
                    let r = try NappletRevision(row: row, file: file, workspace: w)
                    guard seen.insert(r.id).inserted else { throw NappletBridgeFailure.changed }
                    rows.append(r)
                }
                cursor = page["next_cursor"] as? String
                if cursor != nil && (list.isEmpty || rows.count >= 10_000) { throw NappletBridgeFailure.unavailable }
                if cursor == nil && page["has_more"] as? Bool == true { throw NappletBridgeFailure.unavailable }
            } while cursor != nil
            guard let head, rows.contains(where: { $0.id == head }) else { throw NappletBridgeFailure.unavailable }
            return (head, rows.sorted { $0.number > $1.number })
        } catch { throw NappletBridgeFailure.from(error) }
    }

    /// Exact immutable bytes, checked against history before allocation and after download.
    func bridgeObject(_ w: String, app: String, file: String, revision: NappletRevision, limit: Int) async throws -> Data {
        guard revision.size <= limit else { throw NappletBridgeFailure.tooLarge }
        do {
            let path = try Self.base(w) + "/files/" + Self.uuid(file) + "/versions/" + Self.uuid(revision.id) + "/object"
            let bytes = try await client.request(path: path, appNpub: app)
            try Task.checkCancellation()
            guard bytes.count == revision.size, SHA256Hex.of(bytes) == revision.sha256 else { throw NappletBridgeFailure.unavailable }
            return bytes
        } catch { throw NappletBridgeFailure.from(error) }
    }
}

extension StoreReader {
    /// Declaration-filtered local File index, newest first, before any paging limit.
    func bridgeCandidates(workspaceId: String, suffix: String, channel: String?, after: (String, String)?, limit: Int) throws -> [FileRecord] {
        let pattern = "%" + suffix.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        var sql = """
        SELECT \(Self.fileColumns) FROM files WHERE workspace_id = ? AND archived = 0
          AND lower(display_name) LIKE ? ESCAPE '\\' AND lower(content_type) = 'application/json'
          AND channel_id IN (SELECT id FROM channels WHERE workspace_id = ?)
        """
        var values: [SQLValue] = [.text(workspaceId), .text(pattern), .text(workspaceId)]
        if let channel { sql += " AND channel_id = ?"; values.append(.text(channel)) }
        if let after { sql += " AND (updated_at < ? OR (updated_at = ? AND id < ?))"; values += [.text(after.0), .text(after.0), .text(after.1)] }
        sql += " ORDER BY updated_at DESC, id DESC LIMIT ?"; values.append(.int(Int64(limit)))
        let s = try db.prepare(sql)
        try s.bind(values)
        var rows: [FileRecord] = []
        while try s.step() { rows.append(Self.file(s, workspaceId: workspaceId)) }
        return rows
    }
}

extension WorkspaceSync {
    static let bridgeCandidateBudget = 40

    private func bridgeContext(_ c: ConnectionRecord, _ w: WorkspaceRecord, _ session: NappletBridgeSession) async throws -> NappletRuntimeContext {
        let context = try runtimeContext(c, w)
        guard session.binding.context == context, await !session.isClosed else { throw NappletBridgeFailure.unavailable }
        return context
    }

    private func bridgeChannels(_ w: WorkspaceRecord) async throws -> [String: String] {
        Dictionary(try await store.reader.channels(workspaceId: w.id).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    static func bridgeCursor(_ file: FileRecord) -> String {
        Data((file.updatedAt + "\n" + file.id).utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func bridgeCursor(_ value: String) -> (String, String)? {
        var b = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let data = Data(base64Encoded: b), let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard parts.count == 2, GenericJSON.uuid(String(parts[1])), parts[0].count <= 64 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    /// Discovery reads the synced index, then confirms every candidate with NStack before returning its title.
    public func bridgeDiscover(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                               request: NappletRuntimeRequest, session: NappletBridgeSession) async throws -> Data {
        guard let declaration = try NappletHostCapabilities.parse(manifest).files, declaration.operations.contains("discover"),
              let limit = request.limit else { throw NappletBridgeFailure.unavailable }
        _ = try await bridgeContext(c, w, session)
        try await identity.requireReader(npub: c.signerNpub)
        if let channel = request.channel, !declaration.allows(channel: channel) { throw NappletBridgeFailure.unavailable }
        var after: (String, String)?
        if let cursor = request.cursor { guard let parsed = Self.bridgeCursor(cursor) else { throw NappletBridgeFailure.unavailable }; after = parsed }
        let channels = try await bridgeChannels(w).filter { declaration.allows(channel: $0.key) }
        let api = try api(origin: TowerOrigin(c.origin))
        var files: [[String: Any]] = [], examined = 0, more = false, last: FileRecord?
        scan: while files.count < limit {
            let batch = try await store.reader.bridgeCandidates(workspaceId: w.id, suffix: declaration.suffix, channel: request.channel, after: after, limit: 10)
            if batch.isEmpty { break }
            for candidate in batch {
                if files.count >= limit || examined >= Self.bridgeCandidateBudget { more = true; break scan }
                examined += 1; last = candidate; after = (candidate.updatedAt, candidate.id)
                guard channels[candidate.channelId] != nil else { continue }
                let fresh: FileRecord, head: String
                do { (fresh, head) = try await api.bridgeFile(w.id, app: w.appNpub, id: candidate.id) }
                catch let e as NappletBridgeFailure where e == .unavailable { continue }
                try Task.checkCancellation()
                guard let channelName = channels[fresh.channelId], request.channel == nil || fresh.channelId == request.channel,
                      fresh.displayName.lowercased().hasSuffix(declaration.suffix), fresh.contentType?.lowercased() == "application/json" else { continue }
                files.append(["ref": try await session.reference(file: fresh.id, channel: fresh.channelId), "file_id": fresh.id, "version_id": head,
                              "title": fresh.displayName, "channel_id": fresh.channelId, "channel_name": channelName, "updated_at": fresh.updatedAt])
            }
            if batch.count < 10 { break }
        }
        if !more, let last {
            let rest = try await store.reader.bridgeCandidates(workspaceId: w.id, suffix: declaration.suffix, channel: request.channel,
                                                               after: (last.updatedAt, last.id), limit: 1)
            more = !rest.isEmpty
        }
        // Completeness and freshness come from the existing per-channel File list state.
        var complete = true, stale = false
        for channel in channels.keys where request.channel == nil || channel == request.channel {
            let key = Self.filesKey(w.id, channel)
            if try await store.reader.listSyncComplete(workspaceId: w.id, key: key) != true { complete = false }
            if !(try await store.reader.listSyncFresh(workspaceId: w.id, key: key)) { stale = true }
        }
        if stale && request.cursor == nil {
            await refreshFiles(c, w, channelId: request.channel, reuseRecent: true, priority: .background)
        }
        let result: [String: Any] = ["files": files, "next_cursor": more && last != nil ? Self.bridgeCursor(last!) : NSNull(),
                                     "index": complete ? "complete" : "partial", "syncing": stale && request.cursor == nil]
        return try GenericJSON.canonical(result)
    }

    /// Reads the exact current revision of a referenced document after a fresh access check.
    func bridgeDocument(_ c: ConnectionRecord, _ w: WorkspaceRecord, declaration: NappletFileDeclaration, ref: String,
                        expected: String?, session: NappletBridgeSession) async throws -> (FileRecord, NappletRevision, Data, String) {
        _ = try await bridgeContext(c, w, session)
        try await identity.requireReader(npub: c.signerNpub)
        let source = try await session.resolve(ref: ref)
        let api = try api(origin: TowerOrigin(c.origin))
        let (file, head) = try await api.bridgeFile(w.id, app: w.appNpub, id: source.file)
        let channels = try await bridgeChannels(w)
        guard file.channelId == source.channel, declaration.allows(channel: file.channelId), let channelName = channels[file.channelId],
              file.displayName.lowercased().hasSuffix(declaration.suffix), file.contentType?.lowercased() == "application/json" else { throw NappletBridgeFailure.unavailable }
        if let expected, expected != head { throw NappletBridgeFailure.changed }
        let history = try await api.bridgeHistory(w.id, app: w.appNpub, file: file.id)
        guard history.head == head, let revision = history.revisions.first(where: { $0.id == head }) else { throw NappletBridgeFailure.changed }
        guard revision.type == "application/json" else { throw NappletBridgeFailure.unavailable }
        guard revision.size <= TowerAPI.bridgeDocumentLimit else { throw NappletBridgeFailure.tooLarge }
        let bytes = try await api.bridgeObject(w.id, app: w.appNpub, file: file.id, revision: revision, limit: TowerAPI.bridgeDocumentLimit)
        guard (try? GenericJSON.canonicalData(bytes)) != nil else { throw NappletBridgeFailure.unavailable }
        return (file, revision, bytes, channelName)
    }

    public func bridgeRead(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                           request: NappletRuntimeRequest, session: NappletBridgeSession) async throws -> Data {
        guard let declaration = try NappletHostCapabilities.parse(manifest).files, declaration.operations.contains("read"),
              let ref = request.ref else { throw NappletBridgeFailure.unavailable }
        let (file, revision, bytes, channelName) = try await bridgeDocument(c, w, declaration: declaration, ref: ref, expected: request.version, session: session)
        let header: [String: Any] = ["ref": ref, "file_id": file.id, "version_id": revision.id, "version_number": revision.number,
                                     "title": file.displayName, "channel_id": file.channelId, "channel_name": channelName,
                                     "updated_at": file.updatedAt, "size_bytes": revision.size]
        let head = String(decoding: try GenericJSON.canonical(header), as: UTF8.self)
        // The verified document stays textual so object keys keep their exact scalar identity.
        return try GenericJSON.canonicalData(Data((String(head.dropLast()) + ",\"document\":" + String(decoding: bytes, as: UTF8.self) + "}").utf8))
    }

    /// Media references come only from the authorised document through the declared mapping.
    public func bridgeResolve(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                              request: NappletRuntimeRequest, session: NappletBridgeSession,
                              playable: Set<String> = TowerAPI.bridgeMediaTypes, sizeLimit: Int = TowerAPI.maxDownloadBytes) async throws -> Data {
        let host = try NappletHostCapabilities.parse(manifest)
        guard let files = host.files, let media = host.media, media.operations.contains("resolve"),
              let ref = request.ref, let version = request.version else { throw NappletBridgeFailure.unavailable }
        let (source, revision, bytes, _) = try await bridgeDocument(c, w, declaration: files, ref: ref, expected: version, session: session)
        guard let document = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let entries = document[media.list] as? [Any], entries.count <= 32 else { throw NappletBridgeFailure.unsupported }
        let api = try api(origin: TowerOrigin(c.origin))
        var items: [[String: Any]] = []
        for (index, raw) in entries.enumerated() {
            try Task.checkCancellation()
            let entry = raw as? [String: Any]
            let fileId = lowerUUID(entry?[media.file] as? String), pinned = lowerUUID(entry?[media.version] as? String)
            var item: [String: Any] = ["index": index, "file_id": fileId ?? NSNull(), "pinned_version_id": pinned ?? NSNull(), "status": "unavailable"]
            defer { items.append(item) }
            guard let fileId, let pinned else { continue }
            let target: FileRecord
            do { (target, _) = try await api.bridgeFile(w.id, app: w.appNpub, id: fileId) }
            catch let e as NappletBridgeFailure where e == .unavailable { continue }
            guard target.channelId == source.channelId else { continue }
            guard let type = target.contentType?.lowercased(), media.types.contains(type) else {
                item["status"] = "unsupported"; item["title"] = target.displayName; continue
            }
            let history: (head: String, revisions: [NappletRevision])
            do { history = try await api.bridgeHistory(w.id, app: w.appNpub, file: target.id) }
            catch let e as NappletBridgeFailure where e == .unavailable || e == .changed { continue }
            var shown = Array(history.revisions.prefix(50))
            for extra in history.revisions where (extra.id == pinned || extra.id == history.head) && !shown.contains(extra) { shown.append(extra) }
            var revisions: [[String: Any]] = []
            for r in shown {
                var row: [String: Any] = ["version_id": r.id, "version_number": r.number, "created_at": r.createdAt, "size_bytes": r.size,
                                          "content_type": r.type, "latest": r.id == history.head, "pinned": r.id == pinned, "playable": false]
                if !media.types.contains(r.type) || !playable.contains(r.type) { row["reason"] = "unsupported" }
                else if r.size > sizeLimit || r.size == 0 { row["reason"] = "too_large" }
                else {
                    row["playable"] = true
                    row["handle"] = try await session.issue(await session.mediaHandle(
                        sourceFile: source.id, sourceVersion: revision.id, channel: source.channelId, file: target.id, version: r.id,
                        title: target.displayName, label: "V\(r.number)", type: r.type, size: r.size, sha256: r.sha256))
                }
                revisions.append(row)
            }
            item["status"] = "ready"; item["title"] = target.displayName; item["content_type"] = type
            item["pinned"] = history.revisions.contains(where: { $0.id == pinned }) ? "available" : "missing"
            item["revisions_complete"] = shown.count == history.revisions.count
            item["revisions"] = revisions
        }
        return try GenericJSON.canonical(["ref": ref, "version_id": revision.id, "items": items] as [String: Any])
    }

    /// Metadata-only check of an issued presentation: source head and channel, media File, channel and exact revision.
    /// Used before any media bytes are allocated and periodically while the player is open; it never downloads media.
    func bridgeRevision(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                        media h: NappletBridgeSession.MediaHandle, session: NappletBridgeSession) async throws -> NappletRevision {
        guard let media = try NappletHostCapabilities.parse(manifest).media, media.operations.contains("present") else { throw NappletBridgeFailure.unavailable }
        _ = try await bridgeContext(c, w, session)
        try await identity.requireReader(npub: c.signerNpub)
        let api = try api(origin: TowerOrigin(c.origin))
        let (source, head) = try await api.bridgeFile(w.id, app: w.appNpub, id: h.sourceFile)
        guard source.channelId == h.channel else { throw NappletBridgeFailure.unavailable }
        guard head == h.sourceVersion else { throw NappletBridgeFailure.changed }
        let (target, _) = try await api.bridgeFile(w.id, app: w.appNpub, id: h.file)
        guard target.channelId == h.channel, target.contentType.map({ media.types.contains($0.lowercased()) }) == true else { throw NappletBridgeFailure.unavailable }
        let history = try await api.bridgeHistory(w.id, app: w.appNpub, file: h.file)
        guard let revision = history.revisions.first(where: { $0.id == h.version }), revision.sha256 == h.sha256,
              revision.size == h.size, revision.type == h.type else { throw NappletBridgeFailure.unavailable }
        return revision
    }

    /// Throws `offline` on connection loss (playback may continue) and any other code when playback must stop.
    public func bridgeRecheck(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                              media h: NappletBridgeSession.MediaHandle, session: NappletBridgeSession) async throws {
        _ = try await bridgeRevision(c, w, manifest: manifest, media: h, session: session)
    }

    /// Rechecks access, then downloads and verifies the exact revision the handle names.
    public func bridgeMedia(_ c: ConnectionRecord, _ w: WorkspaceRecord, manifest: NappletRuntimeManifest,
                            handle token: String, session: NappletBridgeSession, sizeLimit: Int = TowerAPI.maxDownloadBytes) async throws -> (NappletBridgeSession.MediaHandle, Data) {
        let h = try await session.handle(token)
        let revision = try await bridgeRevision(c, w, manifest: manifest, media: h, session: session)
        let bytes = try await api(origin: TowerOrigin(c.origin)).bridgeObject(w.id, app: w.appNpub, file: h.file, revision: revision, limit: sizeLimit)
        try await identity.requireReader(npub: c.signerNpub)
        _ = try await session.handle(token)
        return (h, bytes)
    }
}
