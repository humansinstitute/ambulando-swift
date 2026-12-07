import Foundation

/// App-owned JSON format over NStack's generic, exact-actor rows-v1 contract.
/// Original File IDs remain the identity/provenance; this adapter never writes a File.
public struct DailyMetricsRow: Codable, Sendable {
    public let revision: String
    public let token: String
    public let bytes: Data
    public let sourceFile: String
    public let sourceCode: String
    public let sourceVersion: String
    public let sourceHash: String
}

public enum DailyMetricsRows {
    public static let collection = "daily-metrics"
    public static func rowID(viewer: String, dataFile: String) throws -> String {
        guard let hex = NostrKeys.publicKeyHex(npub: viewer), let file = TrackerDocument.uuid(dataFile) else { throw FileNappletError.invalid }
        return hex + ".daily-tracker." + file + ".head"
    }
    static func decode(_ raw: [String: Any], id: String, owner: String) throws -> DailyMetricsRow {
        guard raw["row_id"] as? String == id, raw["owner_npub"] as? String == owner,
              TrackerDocument.boolean(raw["deleted"]) == false,
              let revision = raw["revision"] as? String, revision.range(of: "^[1-9][0-9]*$", options: .regularExpression) != nil,
              let data = raw["data"] as? [String: Any], let metadata = raw["metadata"] as? [String: Any],
              let token = TrackerDocument.uuid(metadata["content_version"]), metadata["format"] as? String == "daily-tracker-v1" else { throw FileNappletError.invalid }
        let bytes = try rawJSON(data); try TrackerDocument.validate(bytes)
        guard let sourceFile = TrackerDocument.uuid(metadata["source_file_id"]), let sourceCode = TrackerDocument.uuid(metadata["source_code_file_id"]),
              let sourceVersion = TrackerDocument.uuid(metadata["source_version_id"]), let sourceHash = metadata["source_sha256"] as? String,
              sourceHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw FileNappletError.invalid }
        return DailyMetricsRow(revision: revision, token: token, bytes: bytes, sourceFile: sourceFile, sourceCode: sourceCode, sourceVersion: sourceVersion, sourceHash: sourceHash)
    }
    /// Three-way merge at each answer and definition field; overlapping edits fail without losing either draft.
    public static func merge(base: Data, draft: Data, remote: Data) throws -> Data {
        try TrackerDocument.validate(draft, previous: base); try TrackerDocument.validate(remote)
        func object(_ bytes: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: bytes) as! [String: Any] }
        let b = try object(base), d = try object(draft), r = try object(remote)
        func equal(_ a: Any?, _ b: Any?) -> Bool {
            if a == nil || b == nil { return a == nil && b == nil }
            return NSDictionary(dictionary: ["v": a!]).isEqual(to: ["v": b!])
        }
        func field(_ base: Any?, _ draft: Any?, _ remote: Any?) throws -> Any? {
            if equal(base, draft) { return remote }
            if equal(base, remote) || equal(draft, remote) { return draft }
            throw FileNappletError.conflict
        }
        let bm = b["metrics"] as! [[String: Any]], dm = d["metrics"] as! [[String: Any]], rm = r["metrics"] as! [[String: Any]]
        func keyed(_ rows: [[String: Any]]) -> [String: [String: Any]] { Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as! String, $0) }) }
        let bk = keyed(bm), dk = keyed(dm), rk = keyed(rm)
        let order = try field(bm.map { $0["id"] as! String }, dm.map { $0["id"] as! String }, rm.map { $0["id"] as! String }) as! [String]
        var metrics: [[String: Any]] = []
        for id in order {
            if let old = bk[id], let local = dk[id], let remote = rk[id] {
                var result: [String: Any] = ["id": id]
                for key in ["label", "unit", "type", "archived"] { result[key] = try field(old[key], local[key], remote[key]) }
                metrics.append(result)
            } else if let value = try field(bk[id], dk[id], rk[id]) as? [String: Any] { metrics.append(value) }
        }
        let bd = b["days"] as! [String: [String: Any]], dd = d["days"] as! [String: [String: Any]], rd = r["days"] as! [String: [String: Any]]
        var days: [String: [String: Any]] = [:]
        for date in Set(bd.keys).union(dd.keys).union(rd.keys) {
            var values: [String: Any] = [:]
            for id in Set(bd[date, default: [:]].keys).union(dd[date, default: [:]].keys).union(rd[date, default: [:]].keys) {
                values[id] = try field(bd[date]?[id], dd[date]?[id], rd[date]?[id])
            }
            if !values.isEmpty { days[date] = values }
        }
        let bytes = try rawJSON(["format": "daily-tracker-v1", "metrics": metrics, "days": days])
        try TrackerDocument.validate(bytes, previous: remote); return bytes
    }
}

extension TowerAPI {
    func dailyRowsRequest(workspace: String, app: String, action: String, body: [String: Any]) async throws -> [String: Any] {
        guard NostrKeys.isValidNpub(app) else { throw FileNappletError.invalid }
        let path = try Self.base(workspace) + "/apps/" + app + "/rows-v1/" + DailyMetricsRows.collection + "/" + action
        return try object(try await client.request(method: "POST", path: path, appNpub: app, jsonBody: rawJSON(body)), "daily metrics rows")
    }
    func dailyMetricsRow(workspace: String, app: String, viewer: String, id: String) async throws -> DailyMetricsRow? {
        do {
            let result = try await dailyRowsRequest(workspace: workspace, app: app, action: "read", body: ["version": 1, "row_id": id])
            guard let row = result["row"] as? [String: Any] else { throw FileNappletError.invalid }
            return try DailyMetricsRows.decode(row, id: id, owner: viewer)
        } catch TowerError.http(let status, let code, let stage) where status == 404 {
            // Missing policy/app/route must never be mistaken for an empty tracker.
            guard code == "row_not_found" else { throw TowerError.http(status: status, code: code, stage: stage) }
            return nil
        }
    }
}

/// One mounted tracker serializes writes. Pending receipt bodies are sealed in the existing SQLite snapshot store
/// before transmission, so reopening can replay the identical actor/body/operation after an uncertain response.
public actor DailyMetricsSession {
    struct Pending: Codable, Sendable { let body: Data; let draft: Data; let base: DailyMetricsRow?; let request: Data; let requestToken: String? }
    let api: TowerAPI
    let workspace: String
    let app: String
    let viewer: String
    let id: String
    let codeFile: String
    let dataFile: String
    let original: @Sendable () async throws -> FileNappletData
    let cacheRead: @Sendable () async throws -> Data?
    let cacheSave: @Sendable (Data) async throws -> Void
    let cacheRemove: @Sendable () async -> Void
    let confirmedRead: @Sendable () async throws -> Data?
    let confirmedSave: @Sendable (Data) async throws -> Void
    struct Confirmed: Codable { let row: DailyMetricsRow; let source: FileNappletData }
    private var restored = false
    private var current: DailyMetricsRow?
    private var pending: Pending?
    private var active = false
    private var lastSource: FileNappletData?
    init(api: TowerAPI, workspace: String, app: String, viewer: String, id: String, codeFile: String, dataFile: String,
         original: @escaping @Sendable () async throws -> FileNappletData,
         cacheRead: @escaping @Sendable () async throws -> Data?, cacheSave: @escaping @Sendable (Data) async throws -> Void,
         cacheRemove: @escaping @Sendable () async -> Void,
         confirmedRead: @escaping @Sendable () async throws -> Data? = { nil }, confirmedSave: @escaping @Sendable (Data) async throws -> Void = { _ in }) {
        self.api = api; self.workspace = workspace; self.app = app; self.viewer = viewer; self.id = id
        self.codeFile = codeFile; self.dataFile = dataFile; self.original = original
        self.cacheRead = cacheRead; self.cacheSave = cacheSave; self.cacheRemove = cacheRemove
        self.confirmedRead = confirmedRead; self.confirmedSave = confirmedSave
    }
    private func metadata(token: String, source: FileNappletData) -> [String: Any] {
        ["format": "daily-tracker-v1", "content_version": token, "source_file_id": dataFile,
         "source_code_file_id": codeFile, "source_version_id": current?.sourceVersion ?? source.versionId, "source_sha256": current?.sourceHash ?? SHA256Hex.of(source.bytes)]
    }
    private func authorize(_ row: DailyMetricsRow, source: FileNappletData) throws {
        guard row.sourceFile == dataFile, row.sourceCode == codeFile else { throw FileNappletError.invalid }
        guard row.sourceHash == SHA256Hex.of(source.bytes) else { throw FileNappletError.conflict }
    }
    private func remember(_ row: DailyMetricsRow, source: FileNappletData) async throws {
        try await confirmedSave(JSONEncoder().encode(Confirmed(row: row, source: source)))
    }
    private func result(_ row: DailyMetricsRow, source: FileNappletData) -> FileNappletData {
        FileNappletData(bytes: row.bytes, versionId: row.token, canWrite: source.canWrite, channelId: source.channelId)
    }
    private func put(_ row: String, revision: String, bytes: Data, metadata: [String: Any]) throws -> [String: Any] {
        ["kind": "put", "row_id": row, "expected_revision": revision,
         "data": try JSONSerialization.jsonObject(with: bytes), "metadata": metadata]
    }
    private func stage(_ operations: [[String: Any]], draft: Data, request: Data? = nil, requestToken: String? = nil) async throws {
        let p = Pending(body: try rawJSON(["version": 1, "owner_npub": viewer, "operation_id": UUID().uuidString.lowercased(), "operations": operations]), draft: draft, base: current, request: request ?? draft, requestToken: requestToken ?? current?.token)
        guard p.body.count <= 1_000_000 else { throw FileNappletError.invalid }
        try await cacheSave(JSONEncoder().encode(p)); pending = p
    }
    private func commit() async throws -> DailyMetricsRow {
        guard let pending else { throw FileNappletError.invalid }
        let body = try JSONSerialization.jsonObject(with: pending.body) as! [String: Any]
        let response = try await api.dailyRowsRequest(workspace: workspace, app: app, action: "mutate", body: body)
        guard TrackerDocument.number(response["version"]) == 1, response["operation_id"] as? String == body["operation_id"] as? String,
              let operations = body["operations"] as? [[String: Any]], let results = response["results"] as? [[String: Any]],
              results.count == operations.count, Set(results.compactMap { $0["row_id"] as? String }) == Set(operations.compactMap { $0["row_id"] as? String }) else { throw FileNappletError.invalid }
        for operation in operations {
            let rowID = operation["row_id"] as! String
            guard let raw = results.first(where: { $0["row_id"] as? String == rowID }),
                  let meta = raw["metadata"] as? [String: Any], let expected = operation["metadata"] as? [String: Any],
                  NSDictionary(dictionary: meta).isEqual(to: expected),
                  let expectedRevision = operation["expected_revision"] as? String else { throw FileNappletError.invalid }
            let row = try DailyMetricsRows.decode(raw, id: rowID, owner: viewer)
            var digits = Array(expectedRevision.utf8), carry: UInt8 = 1
            for i in digits.indices.reversed() { let next = digits[i] - 48 + carry; digits[i] = 48 + next % 10; carry = next / 10 }
            if carry > 0 { digits.insert(49, at: 0) }
            guard row.revision == String(decoding: digits, as: UTF8.self), row.bytes == (try rawJSON(operation["data"] as! [String: Any])) else { throw FileNappletError.invalid }
        }
        let acknowledged = try DailyMetricsRows.decode(results.first(where: { $0["row_id"] as? String == id })!, id: id, owner: viewer)
        current = acknowledged
        if let source = lastSource { try await remember(acknowledged, source: source) }
        self.pending = nil; await cacheRemove(); return acknowledged
    }
    public func read(discardDraft: Bool = false) async throws -> FileNappletData {
        guard !active else { throw FileNappletError.conflict }; active = true; defer { active = false }
        if !restored && !discardDraft {
            restored = true
            if let bytes = try await confirmedRead() {
                let saved = try JSONDecoder().decode(Confirmed.self, from: bytes)
                try TrackerDocument.validate(saved.row.bytes); try authorize(saved.row, source: saved.source)
                current = saved.row; lastSource = saved.source
                if let bytes = try await cacheRead() { pending = try JSONDecoder().decode(Pending.self, from: bytes) }
                var value = result(saved.row, source: saved.source)
                if let pending, pending.base != nil {
                    try TrackerDocument.validate(pending.request, previous: saved.row.bytes)
                    value = FileNappletData(bytes: pending.request, versionId: pending.requestToken ?? saved.row.token, canWrite: saved.source.canWrite, channelId: saved.source.channelId)
                    value.needsRetry = true
                }
                value.restoredLocal = true
                return value
            }
        }
        restored = true
        let source = try await original() // Fresh code, File and self-DM ACL check on every operation.
        lastSource = source
        if discardDraft {
            if let remote = try await api.dailyMetricsRow(workspace: workspace, app: app, viewer: viewer, id: id) {
                try authorize(remote, source: source)
                pending = nil; await cacheRemove(); current = remote; try await remember(remote, source: source); return result(remote, source: source)
            }
            pending = nil; await cacheRemove()
        }
        if pending == nil, let bytes = try await cacheRead() { pending = try JSONDecoder().decode(Pending.self, from: bytes) }
        if let pending {
            let body = try JSONSerialization.jsonObject(with: pending.body) as! [String: Any]
            guard let operations = body["operations"] as? [[String: Any]], let head = operations.first(where: { $0["row_id"] as? String == id }),
                  let meta = head["metadata"] as? [String: Any], meta["source_file_id"] as? String == dataFile,
                  meta["source_code_file_id"] as? String == codeFile, meta["source_sha256"] as? String == SHA256Hex.of(source.bytes) else { throw FileNappletError.conflict }
            guard source.canWrite else { throw FileNappletError.forbidden }
            do { _ = try await commit() }
            catch TowerError.http(let status, _, _) where status == 409 {
                // Never discard an uncommitted durable draft. Explicit conflict review is required.
                throw FileNappletError.conflict
            }
        }
        if let row = try await api.dailyMetricsRow(workspace: workspace, app: app, viewer: viewer, id: id) {
            try authorize(row, source: source); current = row; try await remember(row, source: source); return result(row, source: source)
        }
        guard source.canWrite else { throw FileNappletError.forbidden }
        let token = UUID().uuidString.lowercased(), meta = metadata(token: UUID().uuidString.lowercased(), source: source)
        try await stage([
            put(id, revision: "0", bytes: source.bytes, metadata: metadata(token: token, source: source)),
            put(id + ".import", revision: "0", bytes: source.bytes, metadata: meta)
        ], draft: source.bytes)
        do { return result(try await commit(), source: source) }
        catch TowerError.http(let status, _, _) where status == 409 {
            // Two devices opening the same File: only adopt a valid committed head, never overwrite it.
            guard let winner = try await api.dailyMetricsRow(workspace: workspace, app: app, viewer: viewer, id: id) else { throw FileNappletError.conflict }
            try authorize(winner, source: source); self.pending = nil; await cacheRemove(); current = winner; try await remember(winner, source: source); return result(winner, source: source)
        }
    }
    private func reconcile(source: FileNappletData) async throws -> FileNappletData {
        guard let pending, let base = pending.base,
              let remote = try await api.dailyMetricsRow(workspace: workspace, app: app, viewer: viewer, id: id) else { throw FileNappletError.conflict }
        try authorize(remote, source: source)
        let merged = try DailyMetricsRows.merge(base: base.bytes, draft: pending.draft, remote: remote.bytes)
        current = remote
        let token = UUID().uuidString.lowercased(), meta = metadata(token: UUID().uuidString.lowercased(), source: source)
        try await stage([put(id, revision: remote.revision, bytes: merged, metadata: metadata(token: token, source: source)),
                         put(id + ".revision." + token, revision: "0", bytes: merged, metadata: meta)], draft: merged, request: pending.request, requestToken: pending.requestToken)
        do { return result(try await commit(), source: source) }
        catch TowerError.http(let status, _, _) where status == 409 { throw FileNappletError.conflict }
    }
    public func authorizeOnly() async throws -> FileNappletData {
        let source = try await original()
        guard let row = try await api.dailyMetricsRow(workspace: workspace, app: app, viewer: viewer, id: id) else { throw FileNappletError.conflict }
        try authorize(row, source: source)
        return result(row, source: source)
    }
    public func save(base: String, bytes: Data) async throws -> FileNappletData {
        guard !active else { throw FileNappletError.conflict }; active = true; defer { active = false }
        guard let current, (current.token == base || pending?.requestToken == base), let cachedSource = lastSource, cachedSource.canWrite else { throw FileNappletError.conflict }
        try TrackerDocument.validate(bytes, previous: current.bytes)
        if pending == nil {
            let token = UUID().uuidString.lowercased(), meta = metadata(token: UUID().uuidString.lowercased(), source: cachedSource)
            try await stage([put(id, revision: current.revision, bytes: bytes, metadata: metadata(token: token, source: cachedSource)),
                             put(id + ".revision." + token, revision: "0", bytes: bytes, metadata: meta)], draft: bytes)
        }
        let source = try await original()
        guard source.canWrite else { throw FileNappletError.forbidden }
        try authorize(current, source: source)
        if let pending {
            guard pending.request == bytes else { throw FileNappletError.conflict }
            do { return result(try await commit(), source: source) }
            catch TowerError.http(let status, _, _) where status == 409 { return try await reconcile(source: source) }
        }
        throw FileNappletError.invalid
    }
}

extension WorkspaceSync {
    public func dailyMetricsSession(_ c: ConnectionRecord, _ w: WorkspaceRecord, fileId: String, code: FileNappletCode) throws -> DailyMetricsSession {
        guard let binding = code.binding else { throw FileNappletError.invalid }
        let cache = LocalContentSnapshot(store: store, identity: identity, boundary: try WorkspaceBoundary(connection: c, workspace: w))
        let slot = "daily-metrics-pending:" + binding.dataFileId
        let confirmed = "daily-metrics-confirmed:" + binding.dataFileId
        let api = try api(origin: TowerOrigin(c.origin))
        let source = DailyMetricsSource(api: api, workspace: w.id, app: w.appNpub, viewer: c.signerNpub, codeFile: fileId, code: code)
        return DailyMetricsSession(api: api, workspace: w.id, app: w.appNpub, viewer: c.signerNpub,
            id: try DailyMetricsRows.rowID(viewer: c.signerNpub, dataFile: binding.dataFileId), codeFile: fileId, dataFile: binding.dataFileId,
            original: { try await self.identity.requireReader(npub: c.signerNpub); return try await source.read() },
            cacheRead: { try await cache.read(slot) }, cacheSave: { bytes in try await cache.save(slot, bytes) }, cacheRemove: { await cache.remove(slot) },
            confirmedRead: { try await cache.read(confirmed) }, confirmedSave: { bytes in try await cache.save(confirmed, bytes, dependencies: [fileId, binding.dataFileId] + code.channelIds) })
    }
}

public enum DailyMetricsRecording {
    /// Reviewed built-in only: customized Files never silently acquire a different persistence contract.
    public static func recognizes(_ code: FileNappletCode) -> Bool {
        code.binding != nil && code.sha256 == "48f231388cb7b944348551c7a811ab33e8e2cd5acd8a201c3b6f9b764c96c679"
    }
}

extension WorkspaceSync {
    public func readDailyMetrics(_ session: DailyMetricsSession, workspace: String, fileId: String, discard: Bool = false) async throws -> FileNappletData {
        try await engine.perform("daily-metrics:" + workspace + ":" + fileId, priority: .visible) { try await session.read(discardDraft: discard) }
    }
    public func saveDailyMetrics(_ session: DailyMetricsSession, workspace: String, fileId: String, base: String, bytes: Data) async throws -> FileNappletData {
        try await engine.perform("daily-metrics:" + workspace + ":" + fileId, priority: .user) { try await session.save(base: base, bytes: bytes) }
    }
}

extension WorkspaceSync {
    public func authorizeDailyMetrics(_ session: DailyMetricsSession, workspace: String, fileId: String) async throws -> FileNappletData {
        try await engine.perform("daily-metrics:" + workspace + ":" + fileId, priority: .visible) { try await session.authorizeOnly() }
    }
}
