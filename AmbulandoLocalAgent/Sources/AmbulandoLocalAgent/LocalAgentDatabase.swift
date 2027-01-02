import Foundation
import SQLite3

/// Durable SQLite WAL authority for the local agent host.
/// Startup recovery transitions any `running` job to `interrupted` and any `sending` outbox/side-effect row to `uncertain`
/// so nothing is silently replayed after a crash or reboot.
public final class LocalAgentDatabase: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock() // Settings access can nest inside transaction.
    // Process-local only. A permit cannot survive a stop/quarantine followed by
    // re-enable, even when the durable settings have returned to identical values.
    private var repairGeneration = UUID()

    func repairPermit() -> UUID { lock.withLock { repairGeneration } }

    func invalidateRepairPermits() {
        lock.withLock { repairGeneration = UUID() }
    }

    func admitRepair<T>(_ generation: UUID, binding: WorkspaceEnrollmentBinding,
                        provider: ProviderConfiguration, folders: [FolderGrant],
                        internet: InternetPermissionGrant, spawn: () throws -> T) throws -> T {
        // The same recursive lock guards the revocation writes below. Only
        // synchronous local checks and process creation run inside this section.
        try withLock {
            guard generation == repairGeneration, try desiredState() == .enabled,
                  try getSetting("control_plane_quarantine") != "1",
                  try getSetting("control_plane_revoked") != "1",
                  try providerConfig() == provider, try folderGrants() == folders,
                  try internetGrant() == internet,
                  try listBindings().contains(where: { $0.enabled && $0.sameAuthority(as: binding) })
            else { throw RoutineError.unsupportedAuthority }
            try Task.checkCancellation()
            return try spawn()
        }
    }

    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    public let path: String

    public init(path: String) throws {
        self.path = path
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw LocalAgentError.message("Cannot open local agent SQLite database at \(path).")
        }
        try migrateAndRecover()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func migrateAndRecover() throws {
        try withLock {
            try executeUnlocked("PRAGMA journal_mode=WAL")
            try executeUnlocked("PRAGMA synchronous=FULL")
            try executeUnlocked("PRAGMA busy_timeout=5000")
            try executeUnlocked("BEGIN IMMEDIATE")
            var committed = false
            defer { if !committed { try? executeUnlocked("ROLLBACK") } }
            try executeUnlocked("CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS bindings(
                    id TEXT PRIMARY KEY,
                    origin TEXT NOT NULL,
                    workspace_id TEXT NOT NULL,
                    app_npub TEXT,
                    agent_npub TEXT NOT NULL,
                    consumer_id TEXT NOT NULL,
                    subscription_id TEXT NOT NULL DEFAULT '',
                    trusted_authors TEXT NOT NULL DEFAULT '[]',
                    allowed_apps_json TEXT NOT NULL DEFAULT '["*"]',
                    cursor TEXT NOT NULL DEFAULT '',
                    cursor_gap TEXT NOT NULL DEFAULT '',
                    enabled INTEGER NOT NULL DEFAULT 1,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """)
            // Recover old non-atomic builds interrupted between DROP and RENAME.
            if !(try rowsUnlocked("PRAGMA table_info(bindings_v2)")).isEmpty,
               try rowsUnlocked("SELECT 1 FROM bindings LIMIT 1").isEmpty {
                try executeUnlocked("DROP TABLE bindings")
                try executeUnlocked("ALTER TABLE bindings_v2 RENAME TO bindings")
            }
            try migrateBindingsSchemaUnlocked()
            try executeUnlocked("CREATE UNIQUE INDEX IF NOT EXISTS idx_bindings_origin_workspace_agent ON bindings(origin, workspace_id, agent_npub)")
            try executeUnlocked("COMMIT")
            committed = true
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS jobs(
                    id TEXT PRIMARY KEY,
                    binding_id TEXT NOT NULL DEFAULT '',
                    kind TEXT NOT NULL DEFAULT 'local',
                    trigger_json TEXT NOT NULL DEFAULT '',
                    prompt TEXT NOT NULL,
                    status TEXT NOT NULL,
                    result TEXT NOT NULL DEFAULT '',
                    transcript TEXT NOT NULL DEFAULT '',
                    error_code TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """)
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS agent_inbox(
                    binding_id TEXT NOT NULL,
                    notification_id TEXT NOT NULL,
                    instruction_digest TEXT NOT NULL,
                    job_id TEXT NOT NULL,
                    ack_state TEXT NOT NULL DEFAULT 'pending',
                    created_at REAL NOT NULL,
                    PRIMARY KEY(binding_id, notification_id)
                )
                """)
            try executeUnlocked("CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_inbox_digest ON agent_inbox(binding_id, instruction_digest)")
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS side_effect_journal(
                    id TEXT PRIMARY KEY,
                    job_id TEXT NOT NULL,
                    binding_id TEXT NOT NULL,
                    operation_key TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    status TEXT NOT NULL,
                    result TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """)
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS outbox(
                    id TEXT PRIMARY KEY,
                    binding_id TEXT NOT NULL,
                    job_id TEXT NOT NULL,
                    target_kind TEXT NOT NULL,
                    channel_id TEXT NOT NULL DEFAULT '',
                    thread_id TEXT NOT NULL DEFAULT '',
                    task_id TEXT NOT NULL DEFAULT '',
                    origin_notification_id TEXT NOT NULL DEFAULT '',
                    body TEXT NOT NULL,
                    status TEXT NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """)
            // Tower agent-activity v2 lifecycle per chat job: durable desired state, delivered with a monotonic sequence.
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS agent_activities(
                    job_id TEXT PRIMARY KEY,
                    binding_id TEXT NOT NULL,
                    activity_id TEXT NOT NULL UNIQUE,
                    turn_id TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    channel_id TEXT NOT NULL,
                    thread_id TEXT NOT NULL,
                    trigger_message_id TEXT NOT NULL,
                    desired_state TEXT NOT NULL,
                    desired_summary TEXT NOT NULL DEFAULT '',
                    desired_sequence INTEGER NOT NULL,
                    published_sequence INTEGER NOT NULL DEFAULT 0,
                    lease_epoch INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL,
                    last_error TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """)
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS logs(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    level TEXT NOT NULL,
                    category TEXT NOT NULL,
                    message TEXT NOT NULL,
                    created_at REAL NOT NULL
                )
                """)

            let now = String(Date().timeIntervalSince1970)
            // Crash recovery: never silently replay an interrupted run or possibly-transmitted side effect.
            try executeUnlocked(
                "UPDATE jobs SET status='interrupted', result='Host stopped during execution. Reconcile local effects before retrying.', updated_at=? WHERE status='running'",
                [now]
            )
            try executeUnlocked(
                "UPDATE side_effect_journal SET status='uncertain', updated_at=? WHERE status='sending'",
                [now]
            )
            try executeUnlocked(
                "UPDATE outbox SET status='uncertain', updated_at=? WHERE status='sending'",
                [now]
            )
            // A turn that was live when the host stopped is reported as stopped (failed), never as completed or still working.
            try executeUnlocked(
                "UPDATE agent_activities SET desired_state='failed', desired_summary=?, desired_sequence=desired_sequence+1, status='pending', updated_at=? WHERE desired_state IN ('working','waiting') AND status != 'abandoned'",
                [AgentActivityState.hostRestartSummary, now]
            )
        }
    }

    /// Migrates legacy `bindings` tables where `app_npub` was `NOT NULL` or `allowed_apps_json` was absent,
    /// deduplicating by `(origin, workspace_id, agent_npub)` (keeping the enabled / newest row).
    private func migrateBindingsSchemaUnlocked() throws {
        let info = try rowsUnlocked("PRAGMA table_info(bindings)")
        let hasAllowedApps = info.contains { $0["name"] == "allowed_apps_json" }
        let appNpubNotNull = info.first(where: { $0["name"] == "app_npub" })?["notnull"] == "1"
        guard !hasAllowedApps || appNpubNotNull else { return }

        let allowedExpr = hasAllowedApps ? "COALESCE(allowed_apps_json, '[]')" : "'[\"*\"]'"
        try executeUnlocked("DROP TABLE IF EXISTS bindings_v2")
        try executeUnlocked("""
            CREATE TABLE bindings_v2(
                id TEXT PRIMARY KEY,
                origin TEXT NOT NULL,
                workspace_id TEXT NOT NULL,
                app_npub TEXT,
                agent_npub TEXT NOT NULL,
                consumer_id TEXT NOT NULL,
                subscription_id TEXT NOT NULL DEFAULT '',
                trusted_authors TEXT NOT NULL DEFAULT '[]',
                allowed_apps_json TEXT NOT NULL DEFAULT '["*"]',
                cursor TEXT NOT NULL DEFAULT '',
                cursor_gap TEXT NOT NULL DEFAULT '',
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
            """)
        try executeUnlocked("""
            INSERT INTO bindings_v2(id, origin, workspace_id, app_npub, agent_npub, consumer_id, subscription_id, trusted_authors, allowed_apps_json, cursor, cursor_gap, enabled, created_at, updated_at)
            SELECT b.id, b.origin, b.workspace_id, NULLIF(b.app_npub, ''), b.agent_npub, b.consumer_id, b.subscription_id, b.trusted_authors, \(allowedExpr), b.cursor, b.cursor_gap, b.enabled, b.created_at, b.updated_at
            FROM bindings b
            WHERE b.rowid = (
                SELECT b2.rowid FROM bindings b2
                WHERE b2.origin = b.origin AND b2.workspace_id = b.workspace_id AND b2.agent_npub = b.agent_npub
                ORDER BY b2.enabled DESC, b2.updated_at DESC, b2.rowid DESC
                LIMIT 1
            )
            """)
        try executeUnlocked("DROP TABLE bindings")
        try executeUnlocked("ALTER TABLE bindings_v2 RENAME TO bindings")
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func prepareUnlocked(_ sql: String, _ args: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "prepare failed"
            throw LocalAgentError.message("SQLite prepare failed: \(msg)")
        }
        for (idx, arg) in args.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), arg, -1, transient)
        }
        return stmt
    }

    private func executeUnlocked(_ sql: String, _ args: [String] = []) throws {
        let stmt = try prepareUnlocked(sql, args)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "step failed"
            throw LocalAgentError.message("SQLite write failed (\(rc)): \(msg)")
        }
    }

    private func rowsUnlocked(_ sql: String, _ args: [String] = []) throws -> [[String: String]] {
        let stmt = try prepareUnlocked(sql, args)
        defer { sqlite3_finalize(stmt) }
        var out: [[String: String]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else {
                let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "read failed"
                throw LocalAgentError.message("SQLite read failed (\(rc)): \(msg)")
            }
            var row: [String: String] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                if let val = sqlite3_column_text(stmt, i) {
                    row[String(cString: sqlite3_column_name(stmt, i))] = String(cString: val)
                }
            }
            out.append(row)
        }
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try withLock {
            try executeUnlocked("BEGIN IMMEDIATE")
            do {
                let result = try body()
                try executeUnlocked("COMMIT")
                return result
            } catch {
                try? executeUnlocked("ROLLBACK")
                throw error
            }
        }
    }

    // MARK: - Settings & Codable Preferences

    func pendingRoutineDeliveries() throws -> [RoutinePendingDelivery] {
        try withLock {
            try rowsUnlocked("SELECT value FROM settings WHERE key GLOB 'routine_delivery:*'", []).compactMap { row in
                guard let value = row["value"], let data = Data(base64Encoded: value) else { return nil }
                return try? JSONDecoder().decode(RoutinePendingDelivery.self, from: data)
            }
        }
    }

    func removeRoutinePendingDelivery(_ key: String) throws {
        try withLock { try executeUnlocked("DELETE FROM settings WHERE key = ? AND key GLOB 'routine_delivery:*'", [key]) }
    }

    public func getSetting(_ key: String) throws -> String? {
        try withLock {
            try rowsUnlocked("SELECT value FROM settings WHERE key=?", [key]).first?["value"]
        }
    }

    public func setSetting(_ key: String, value: String) throws {
        try withLock {
            if (key == "desired_state" && value == DesiredAgentState.stopped.rawValue) ||
                (value == "1" && (key == "control_plane_quarantine" || key == "control_plane_revoked")) {
                repairGeneration = UUID()
            }
            try executeUnlocked(
                "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                [key, value]
            )
        }
    }

    public func loadJSON<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        guard let raw = try getSetting(key) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(raw.utf8))
    }

    public func saveJSON<T: Encodable>(_ value: T, key: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        try setSetting(key, value: String(decoding: data, as: UTF8.self))
    }

    public func desiredState() throws -> DesiredAgentState {
        guard let raw = try getSetting("desired_state"), let state = DesiredAgentState(rawValue: raw) else {
            return .enabled
        }
        return state
    }

    public func setDesiredState(_ state: DesiredAgentState) throws {
        try setSetting("desired_state", value: state.rawValue)
    }

    public func internetGrant() throws -> InternetPermissionGrant {
        try loadJSON(InternetPermissionGrant.self, key: "internet_grant") ?? InternetPermissionGrant()
    }

    public func setInternetGrant(_ grant: InternetPermissionGrant) throws {
        try saveJSON(grant, key: "internet_grant")
    }

    public func folderGrants() throws -> [FolderGrant] {
        try loadJSON([FolderGrant].self, key: "folder_grants") ?? []
    }

    public func setFolderGrants(_ grants: [FolderGrant]) throws {
        try saveJSON(grants, key: "folder_grants")
    }

    public func providerConfig() throws -> ProviderConfiguration {
        try loadJSON(ProviderConfiguration.self, key: "provider_config") ?? .managedDefault
    }

    func preserveLegacyOpenRouterDefault() throws {
        if try getSetting("provider_config") == nil { try setProviderConfig(ProviderConfiguration()) }
    }

    public func setProviderConfig(_ config: ProviderConfiguration) throws {
        if config.mode == .byoCLISDK, let path = config.cliExecutablePath,
           CLIExecutablePath.validated(path) != path {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try saveJSON(config, key: "provider_config")
    }

    // MARK: - Workspace Bindings

    public func saveBinding(_ binding: WorkspaceEnrollmentBinding) throws {
        let now = String(Date().timeIntervalSince1970)
        let authorsData = try JSONEncoder().encode(binding.trustedAuthors)
        let authorsJSON = String(decoding: authorsData, as: UTF8.self)
        let allowedAppsData = try JSONEncoder().encode(binding.allowedApps)
        let allowedAppsJSON = String(decoding: allowedAppsData, as: UTF8.self)
        try withLock {
            // Uniqueness key is (origin, workspace_id, agent_npub). If an older row exists for the same
            // triple under a different id, remove it first inside the lock so upsert is idempotent.
            try executeUnlocked(
                "DELETE FROM bindings WHERE origin=? AND workspace_id=? AND agent_npub=? AND id != ?",
                [binding.origin, binding.workspaceId, binding.agentNpub, binding.id]
            )
            let sql = """
                INSERT INTO bindings(id, origin, workspace_id, app_npub, agent_npub, consumer_id, subscription_id, trusted_authors, allowed_apps_json, cursor, cursor_gap, enabled, created_at, updated_at)
                VALUES(?, ?, ?, NULLIF(?, ''), ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    origin=excluded.origin,
                    workspace_id=excluded.workspace_id,
                    app_npub=excluded.app_npub,
                    agent_npub=excluded.agent_npub,
                    consumer_id=excluded.consumer_id,
                    subscription_id=excluded.subscription_id,
                    trusted_authors=excluded.trusted_authors,
                    allowed_apps_json=excluded.allowed_apps_json,
                    cursor=excluded.cursor,
                    cursor_gap=excluded.cursor_gap,
                    enabled=excluded.enabled,
                    updated_at=excluded.updated_at
                """
            try executeUnlocked(sql, [
                binding.id, binding.origin, binding.workspaceId, binding.appNpub, binding.agentNpub,
                binding.consumerId, binding.subscriptionId ?? "", authorsJSON, allowedAppsJSON,
                binding.cursor ?? "", binding.cursorGap ?? "", binding.enabled ? "1" : "0", now, now,
            ])
        }
    }

    public func listBindings() throws -> [WorkspaceEnrollmentBinding] {
        try withLock {
            let rawRows = try rowsUnlocked("SELECT * FROM bindings ORDER BY created_at ASC")
            return rawRows.map { row in
                let authors = (row["trusted_authors"].flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) }) ?? []
                let allowedApps = (row["allowed_apps_json"].flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) }) ?? []
                let sub = row["subscription_id"] ?? ""
                let cursor = row["cursor"] ?? ""
                let gap = row["cursor_gap"] ?? ""
                return WorkspaceEnrollmentBinding(
                    id: row["id"] ?? "",
                    origin: row["origin"] ?? "",
                    workspaceId: row["workspace_id"] ?? "",
                    appNpub: row["app_npub"] ?? "",
                    agentNpub: row["agent_npub"] ?? "",
                    consumerId: row["consumer_id"] ?? "",
                    subscriptionId: sub.isEmpty ? nil : sub,
                    trustedAuthors: authors,
                    allowedApps: allowedApps,
                    cursor: cursor.isEmpty ? nil : cursor,
                    cursorGap: gap.isEmpty ? nil : gap,
                    enabled: (row["enabled"] ?? "1") == "1"
                )
            }
        }
    }

    public func updateBindingCursor(id: String, cursor: String, gap: String? = nil) throws {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            try executeUnlocked(
                "UPDATE bindings SET cursor=?, cursor_gap=?, updated_at=? WHERE id=?",
                [cursor, gap ?? "", now, id]
            )
        }
    }

    public func removeBinding(id: String) throws {
        try withLock {
            try executeUnlocked("DELETE FROM bindings WHERE id=?", [id])
        }
    }

    // MARK: - Durable Notification Intake & Deduplication (Persist Before Ack)

    /// Atomically persists the inbox dedupe row and job record BEFORE acknowledging the NStack notification.
    /// Returns the created job ID, or nil if this notification OR instruction digest was already admitted.
    @discardableResult
    public func admitNotification(
        bindingId: String,
        notificationId: String,
        instructionDigest: String,
        kind: String,
        triggerJSON: String,
        prompt: String
    ) throws -> String? {
        try withLock {
            try executeUnlocked("BEGIN IMMEDIATE")
            do {
                let dupNotif = try rowsUnlocked(
                    "SELECT job_id FROM agent_inbox WHERE binding_id=? AND notification_id=?",
                    [bindingId, notificationId]
                )
                if !dupNotif.isEmpty {
                    try executeUnlocked("COMMIT")
                    return nil
                }
                let dupDigest = try rowsUnlocked(
                    "SELECT job_id FROM agent_inbox WHERE binding_id=? AND instruction_digest=?",
                    [bindingId, instructionDigest]
                )
                if !dupDigest.isEmpty {
                    try executeUnlocked("COMMIT")
                    return nil
                }
                let jobId = "notif:\(bindingId):\(notificationId)"
                let now = String(Date().timeIntervalSince1970)
                try executeUnlocked(
                    "INSERT INTO jobs(id, binding_id, kind, trigger_json, prompt, status, created_at, updated_at) VALUES(?, ?, ?, ?, ?, 'queued', ?, ?)",
                    [jobId, bindingId, kind, triggerJSON, prompt, now, now]
                )
                try executeUnlocked(
                    "INSERT INTO agent_inbox(binding_id, notification_id, instruction_digest, job_id, ack_state, created_at) VALUES(?, ?, ?, ?, 'pending', ?)",
                    [bindingId, notificationId, instructionDigest, jobId, now]
                )
                try executeUnlocked("COMMIT")
                return jobId
            } catch {
                try? executeUnlocked("ROLLBACK")
                throw error
            }
        }
    }

    public func markInboxAcked(bindingId: String, notificationId: String, state: String) throws {
        try withLock {
            try executeUnlocked(
                "UPDATE agent_inbox SET ack_state=? WHERE binding_id=? AND notification_id=?",
                [state, bindingId, notificationId]
            )
        }
    }

    public func inboxAckState(bindingId: String, notificationId: String) throws -> String? {
        try withLock {
            try rowsUnlocked(
                "SELECT ack_state FROM agent_inbox WHERE binding_id=? AND notification_id=?",
                [bindingId, notificationId]
            ).first?["ack_state"]
        }
    }

    // MARK: - Jobs & Transcripts

    public func createLocalJob(id: String = UUID().uuidString.lowercased(), prompt: String, kind: String = "local", directory: String = "") throws -> String {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            try executeUnlocked(
                "INSERT INTO jobs(id, binding_id, kind, trigger_json, prompt, status, created_at, updated_at) VALUES(?, '', ?, ?, ?, 'queued', ?, ?)",
                [id, kind, directory, prompt, now, now]
            )
        }
        return id
    }

    public func updateJobStatus(id: String, status: String, result: String? = nil, errorCode: String? = nil) throws {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            if let result {
                try executeUnlocked(
                    "UPDATE jobs SET status=?, result=?, error_code=?, updated_at=? WHERE id=?",
                    [status, result, errorCode ?? "", now, id]
                )
            } else {
                try executeUnlocked(
                    "UPDATE jobs SET status=?, error_code=?, updated_at=? WHERE id=?",
                    [status, errorCode ?? "", now, id]
                )
            }
        }
    }

    public func appendTranscript(jobId: String, chunk: String) throws {
        let safe = SecretRedactor.redact(chunk)
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            try executeUnlocked(
                "UPDATE jobs SET transcript=substr(transcript || ?, -2097152), updated_at=? WHERE id=?",
                [safe, now, jobId]
            )
        }
    }

    func claimQueuedJob(_ id: String) throws -> Bool {
        try withLock {
            try executeUnlocked("UPDATE jobs SET status='running', updated_at=? WHERE id=? AND status='queued'",
                                [String(Date().timeIntervalSince1970), id])
            return sqlite3_changes(db) == 1
        }
    }

    // Preserve the recent history while keeping every outstanding job addressable.
    // Older active rows only need a short label, not multi-megabyte transcripts.
    func jobSnapshot() throws -> [LocalAgentJob] {
        let recent = try listJobs(limit: 10)
        let known = Set(recent.map(\.id))
        return try withLock {
            let outstanding = try rowsUnlocked("""
                SELECT id, binding_id, kind, substr(prompt,1,120) AS prompt, status, created_at, updated_at
                FROM jobs WHERE status IN ('queued','running') ORDER BY created_at, rowid
                """).map(Self.decodeJob)
            return recent + outstanding.filter { !known.contains($0.id) }
        }
    }

    func queuedJobs() throws -> [LocalAgentJob] {
        try withLock {
            try rowsUnlocked("SELECT * FROM jobs WHERE status='queued' ORDER BY created_at, rowid").map(Self.decodeJob)
        }
    }

    public func nextQueuedJob() throws -> LocalAgentJob? {
        try withLock {
            guard let row = try rowsUnlocked("SELECT * FROM jobs WHERE status='queued' ORDER BY created_at ASC LIMIT 1").first else {
                return nil
            }
            return Self.decodeJob(row)
        }
    }

    public func getJob(_ id: String) throws -> LocalAgentJob? {
        try withLock {
            try rowsUnlocked("SELECT * FROM jobs WHERE id=?", [id]).first.map(Self.decodeJob)
        }
    }

    public func getJobTriggerJSON(_ id: String) throws -> String? {
        try withLock {
            let val = try rowsUnlocked("SELECT trigger_json FROM jobs WHERE id=?", [id]).first?["trigger_json"]
            return (val?.isEmpty ?? true) ? nil : val
        }
    }

    public func listJobs(limit: Int = 50) throws -> [LocalAgentJob] {
        try withLock {
            try rowsUnlocked("SELECT * FROM jobs ORDER BY created_at DESC, rowid DESC LIMIT ?", [String(limit)]).map(Self.decodeJob)
        }
    }

    public func countJobs(status: String) throws -> Int {
        try withLock {
            Int(try rowsUnlocked("SELECT COUNT(*) AS c FROM jobs WHERE status=?", [status]).first?["c"] ?? "0") ?? 0
        }
    }

    private static func decodeJob(_ row: [String: String]) -> LocalAgentJob {
        let code = row["error_code"] ?? ""
        return LocalAgentJob(
            id: row["id"] ?? "",
            bindingId: row["binding_id"] ?? "",
            kind: row["kind"] ?? "local",
            prompt: row["prompt"] ?? "",
            status: row["status"] ?? "queued",
            result: row["result"] ?? "",
            transcript: row["transcript"] ?? "",
            errorCode: code.isEmpty ? nil : code,
            createdAt: Double(row["created_at"] ?? "0") ?? 0,
            updatedAt: Double(row["updated_at"] ?? "0") ?? 0
        )
    }

    // MARK: - Side-Effect & Managed Call Journal

    public func recordSideEffectIntent(
        id: String = UUID().uuidString.lowercased(),
        jobId: String,
        bindingId: String,
        operationKey: String,
        digest: String
    ) throws -> String {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            try executeUnlocked(
                "INSERT INTO side_effect_journal(id, job_id, binding_id, operation_key, digest, status, result, created_at, updated_at) VALUES(?, ?, ?, ?, ?, 'sending', '', ?, ?)",
                [id, jobId, bindingId, operationKey, digest, now, now]
            )
        }
        return id
    }

    public func updateSideEffect(id: String, status: String, result: String) throws {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            try executeUnlocked(
                "UPDATE side_effect_journal SET status=?, result=?, updated_at=? WHERE id=?",
                [status, SecretRedactor.redact(result), now, id]
            )
            guard sqlite3_changes(db) == 1 else {
                throw LocalAgentError.message("Could not confirm side effect journal update.")
            }
        }
    }

    public func listSideEffects(status: String? = nil) throws -> [SideEffectJournalEntry] {
        try withLock {
            let rows = try status == nil
                ? rowsUnlocked("SELECT * FROM side_effect_journal ORDER BY created_at DESC LIMIT 200")
                : rowsUnlocked("SELECT * FROM side_effect_journal WHERE status=? ORDER BY created_at ASC", [status!])
            return rows.map {
                SideEffectJournalEntry(
                    id: $0["id"] ?? "",
                    jobId: $0["job_id"] ?? "",
                    bindingId: $0["binding_id"] ?? "",
                    operationKey: $0["operation_key"] ?? "",
                    digest: $0["digest"] ?? "",
                    status: $0["status"] ?? "",
                    result: $0["result"] ?? ""
                )
            }
        }
    }

    // MARK: - Durable Outbox

    /// Atomically marks the job terminal and queues the reply in outbox.
    @discardableResult
    public func finishJobAndEnqueueReply(
        jobId: String,
        status: String,
        result: String,
        bindingId: String,
        targetKind: String,
        channelId: String?,
        threadId: String?,
        taskId: String?,
        originNotificationId: String?,
        replyBody: String,
        errorCode: String? = nil
    ) throws -> String {
        let deliveryId = UUID().uuidString.lowercased()
        let now = String(Date().timeIntervalSince1970)
        let trimmed = String(replyBody.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32_000))
        try withLock {
            try executeUnlocked("BEGIN IMMEDIATE")
            do {
                try executeUnlocked(
                    "UPDATE jobs SET status=?, result=?, error_code=?, updated_at=? WHERE id=?",
                    [status, result, errorCode ?? "", now, jobId]
                )
                try executeUnlocked("""
                    INSERT INTO outbox(id, binding_id, job_id, target_kind, channel_id, thread_id, task_id, origin_notification_id, body, status, attempts, last_error, created_at, updated_at)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', 0, '', ?, ?)
                    """, [
                    deliveryId, bindingId, jobId, targetKind,
                    channelId ?? "", threadId ?? "", taskId ?? "", originNotificationId ?? "",
                    trimmed, now, now,
                ])
                try executeUnlocked("COMMIT")
            } catch {
                try? executeUnlocked("ROLLBACK")
                throw error
            }
        }
        return deliveryId
    }

    public func updateOutboxStatus(id: String, status: String, incrementAttempts: Bool = false, lastError: String? = nil) throws {
        let now = String(Date().timeIntervalSince1970)
        try withLock {
            if incrementAttempts {
                try executeUnlocked(
                    "UPDATE outbox SET status=?, attempts=attempts+1, last_error=?, updated_at=? WHERE id=?",
                    [status, SecretRedactor.redact(lastError ?? ""), now, id]
                )
            } else {
                try executeUnlocked(
                    "UPDATE outbox SET status=?, last_error=?, updated_at=? WHERE id=?",
                    [status, SecretRedactor.redact(lastError ?? ""), now, id]
                )
            }
        }
    }

    public func listOutbox(statuses: [String]) throws -> [LocalAgentOutboxItem] {
        guard !statuses.isEmpty else { return [] }
        let placeholders = statuses.map { _ in "?" }.joined(separator: ",")
        return try withLock {
            let raw = try rowsUnlocked(
                "SELECT * FROM outbox WHERE status IN (\(placeholders)) ORDER BY created_at ASC",
                statuses
            )
            return raw.map { row in
                let ch = row["channel_id"] ?? ""
                let th = row["thread_id"] ?? ""
                let tk = row["task_id"] ?? ""
                let orig = row["origin_notification_id"] ?? ""
                let err = row["last_error"] ?? ""
                return LocalAgentOutboxItem(
                    id: row["id"] ?? "",
                    bindingId: row["binding_id"] ?? "",
                    jobId: row["job_id"] ?? "",
                    targetKind: row["target_kind"] ?? "chat",
                    channelId: ch.isEmpty ? nil : ch,
                    threadId: th.isEmpty ? nil : th,
                    taskId: tk.isEmpty ? nil : tk,
                    originNotificationId: orig.isEmpty ? nil : orig,
                    body: row["body"] ?? "",
                    status: row["status"] ?? "pending",
                    attempts: Int(row["attempts"] ?? "0") ?? 0,
                    lastError: err.isEmpty ? nil : err
                )
            }
        }
    }

    public func countOutbox(status: String) throws -> Int {
        try withLock {
            Int(try rowsUnlocked("SELECT COUNT(*) AS c FROM outbox WHERE status=?", [status]).first?["c"] ?? "0") ?? 0
        }
    }

    // MARK: - Bounded Secret-Redacted Logs

    // MARK: - Agent activity journal (Tower agent-activity v2)

    /// Creates the activity row for a chat job once (stable activity/turn/session identity), or returns the existing row.
    @discardableResult
    public func ensureActivity(jobId: String, bindingId: String, channelId: String, threadId: String, triggerMessageId: String, sessionId: String) throws -> AgentActivityRecord {
        try withLock {
            let now = String(Date().timeIntervalSince1970)
            try executeUnlocked("""
                INSERT OR IGNORE INTO agent_activities(job_id, binding_id, activity_id, turn_id, session_id, channel_id, thread_id, trigger_message_id,
                    desired_state, desired_summary, desired_sequence, published_sequence, lease_epoch, status, created_at, updated_at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, 'unpublished', '', 0, 0, 0, 'pending', ?, ?)
                """, [jobId, bindingId, UUID().uuidString.lowercased(), jobId, sessionId, channelId, threadId, triggerMessageId, now, now])
            guard let row = try rowsUnlocked("SELECT * FROM agent_activities WHERE job_id=?", [jobId]).first else {
                throw LocalAgentError.message("Activity row missing for job \(jobId).")
            }
            return Self.decodeActivity(row)
        }
    }

    /// Records the next desired state with a higher sequence. Terminal states are final: later changes are ignored.
    @discardableResult
    public func setActivityDesired(jobId: String, state: AgentActivityState, summary: String) throws -> AgentActivityRecord? {
        try withLock {
            guard let row = try rowsUnlocked("SELECT * FROM agent_activities WHERE job_id=?", [jobId]).first else { return nil }
            let current = Self.decodeActivity(row)
            if current.desiredState?.isTerminal == true || current.status == "abandoned" { return current }
            if current.desiredState == state && current.desiredSummary == summary { return current }
            try executeUnlocked(
                "UPDATE agent_activities SET desired_state=?, desired_summary=?, desired_sequence=desired_sequence+1, status='pending', updated_at=? WHERE job_id=?",
                [state.rawValue, String(summary.prefix(500)), String(Date().timeIntervalSince1970), jobId]
            )
            return Self.decodeActivity(try rowsUnlocked("SELECT * FROM agent_activities WHERE job_id=?", [jobId]).first ?? row)
        }
    }

    public func activity(jobId: String) throws -> AgentActivityRecord? {
        try withLock { try rowsUnlocked("SELECT * FROM agent_activities WHERE job_id=?", [jobId]).first.map(Self.decodeActivity) }
    }

    public func pendingActivities() throws -> [AgentActivityRecord] {
        try withLock {
            try rowsUnlocked("SELECT * FROM agent_activities WHERE status='pending' AND desired_sequence > 0 ORDER BY created_at ASC LIMIT 100").map(Self.decodeActivity)
        }
    }

    /// Marks `sequence` delivered (and the lease epoch Tower reported). Delivered once published_sequence reaches desired_sequence.
    public func markActivityPublished(jobId: String, sequence: Int, leaseEpoch: Int?) throws {
        try withLock {
            try executeUnlocked("""
                UPDATE agent_activities SET published_sequence=MAX(published_sequence, CAST(?1 AS INTEGER)),
                    lease_epoch=CASE WHEN CAST(?2 AS INTEGER) > 0 THEN CAST(?2 AS INTEGER) ELSE lease_epoch END,
                    status=CASE WHEN MAX(published_sequence, CAST(?1 AS INTEGER)) >= desired_sequence THEN 'published' ELSE 'pending' END, last_error='', updated_at=?3 WHERE job_id=?4
                """, [String(sequence), String(leaseEpoch ?? 0), String(Date().timeIntervalSince1970), jobId])
        }
    }

    /// After a stale-sequence answer, the next write must exceed Tower's current sequence.
    public func raiseActivitySequence(jobId: String, above current: Int) throws {
        try withLock {
            try executeUnlocked(
                "UPDATE agent_activities SET desired_sequence=MAX(desired_sequence, CAST(? AS INTEGER)), status='pending', updated_at=? WHERE job_id=?",
                [String(current + 1), String(Date().timeIntervalSince1970), jobId]
            )
        }
    }

    public func setActivityLeaseEpoch(jobId: String, epoch: Int) throws {
        try withLock {
            try executeUnlocked("UPDATE agent_activities SET lease_epoch=MAX(lease_epoch, CAST(? AS INTEGER)), updated_at=? WHERE job_id=?", [String(epoch), String(Date().timeIntervalSince1970), jobId])
        }
    }

    /// Stops delivery attempts for a lifecycle Tower refuses permanently (removed thread, identity conflict, access revoked).
    public func abandonActivity(jobId: String, error: String) throws {
        try withLock {
            try executeUnlocked("UPDATE agent_activities SET status='abandoned', last_error=?, updated_at=? WHERE job_id=?", [String(error.prefix(300)), String(Date().timeIntervalSince1970), jobId])
        }
    }

    private static func decodeActivity(_ row: [String: String]) -> AgentActivityRecord {
        AgentActivityRecord(
            jobId: row["job_id"] ?? "", bindingId: row["binding_id"] ?? "", activityId: row["activity_id"] ?? "", turnId: row["turn_id"] ?? "",
            sessionId: row["session_id"] ?? "", channelId: row["channel_id"] ?? "", threadId: row["thread_id"] ?? "", triggerMessageId: row["trigger_message_id"] ?? "",
            desiredState: AgentActivityState(rawValue: row["desired_state"] ?? ""), desiredSummary: row["desired_summary"] ?? "",
            desiredSequence: Int(row["desired_sequence"] ?? "") ?? 0, publishedSequence: Int(row["published_sequence"] ?? "") ?? 0,
            leaseEpoch: Int(row["lease_epoch"] ?? "") ?? 0, status: row["status"] ?? "", lastError: row["last_error"] ?? ""
        )
    }

    public func log(_ level: String, category: String, _ message: String, extraSecrets: [String] = []) {
        let safe = SecretRedactor.redact(message, extraSecrets: extraSecrets)
        let now = String(Date().timeIntervalSince1970)
        try? withLock {
            try executeUnlocked(
                "INSERT INTO logs(level, category, message, created_at) VALUES(?, ?, ?, ?)",
                [level, category, String(safe.prefix(2000)), now]
            )
            try executeUnlocked(
                "DELETE FROM logs WHERE id NOT IN (SELECT id FROM logs ORDER BY id DESC LIMIT 2000)"
            )
        }
    }

    func runtimeEntries() throws -> [RuntimeDiagnostics.Entry] {
        try withLock {
            try rowsUnlocked("SELECT message, created_at FROM logs WHERE category='runtime.v1' ORDER BY id DESC LIMIT 12")
                .compactMap { row in
                    guard let message = row["message"], let timestamp = Double(row["created_at"] ?? ""),
                          let event = try? JSONDecoder().decode(RuntimeEvent.self, from: Data(message.utf8)) else { return nil }
                    return .init(time: Date(timeIntervalSince1970: timestamp), event: event)
                }
        }
    }

    public func recentLogs(limit: Int = 100) throws -> [LocalAgentLogEntry] {
        try withLock {
            try rowsUnlocked("SELECT * FROM logs ORDER BY id DESC LIMIT ?", [String(limit)]).map { row in
                LocalAgentLogEntry(
                    id: Int64(row["id"] ?? "0") ?? 0,
                    level: row["level"] ?? "info",
                    category: row["category"] ?? "host",
                    message: row["message"] ?? "",
                    createdAt: Double(row["created_at"] ?? "0") ?? 0
                )
            }
        }
    }
}

extension LocalAgentDatabase: LocalRoutineJournal {
    private func routinePartition(_ scope: RoutineAuthority) throws -> String {
        SHA256Hex.of(try routineJSON([scope.origin, scope.service, scope.workspace, scope.app,
                                    scope.owner, scope.executor, scope.channel, scope.routine]))
    }

    private func enqueueHistory(_ partition: String, event: Data) throws {
        if var row = try JSONSerialization.jsonObject(with: event) as? RoutineObject,
           let run = row["run_id"] as? String, let state = row["state"] as? String {
            let step = row["step_key"] as? String ?? ""
            if state == "started" {
                row["inputs"] = nil
                try executeUnlocked("INSERT INTO routine_open VALUES (?,?,?,?,NULL)",
                                    [partition, run, step, try routineJSON(row)])
            } else {
                try executeUnlocked("DELETE FROM routine_open WHERE boundary=? AND run=? AND step=?",
                                    [partition, run, step])
            }
        }
        for payload in try Self.historyPayloads(event) {
            try executeUnlocked("""
                INSERT INTO local_routine_history (id, boundary, payload, pending) VALUES (?,?,?,1)
                """, [UUID().uuidString.lowercased(), partition, payload])
        }
    }

    static func historyPayloads(_ event: Data) throws -> [String] {
        let payload = String(decoding: event, as: UTF8.self)
        if try routineJSON(payload).utf8.count <= 65_536 { return [payload] }
        let id = UUID().uuidString.lowercased()
        let digest = SHA256Hex.of(event)
        let stride = 45_000
        let count = (event.count + stride - 1) / stride
        guard count <= 128 else { throw RoutineError.invalidResult }
        return try (0..<count).map { i in
            let bytes = event[(i * stride)..<min(event.count, (i + 1) * stride)]
            return try routineJSON(["type": "ambulando.routine.chunk.v1", "event_id": id,
                "index": i, "count": count, "sha256": digest, "data_base64": bytes.base64EncodedString()] as RoutineObject)
        }
    }

    func reserve(_ scope: RoutineAuthority, occurrence: String, slot: Date?, start: Data) throws {
        let partition = try routinePartition(scope)
        try transaction {
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS local_routine_history (
                  id TEXT PRIMARY KEY, boundary TEXT NOT NULL, payload TEXT NOT NULL, pending INTEGER NOT NULL)
                """)
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS local_routine_runs (
                  boundary TEXT NOT NULL, occurrence TEXT NOT NULL, version TEXT NOT NULL,
                  slot INTEGER, PRIMARY KEY(boundary, occurrence), UNIQUE(boundary, slot))
                """)
            try executeUnlocked("""
                CREATE TABLE IF NOT EXISTS routine_open (
                  boundary TEXT, run TEXT, step TEXT, summary TEXT, delivery TEXT,
                  PRIMARY KEY(boundary,run,step))
                """)
            if let slot {
                let stamp = Int64(slot.timeIntervalSince1970)
                if try !rowsUnlocked("""
                    SELECT 1 FROM local_routine_runs WHERE boundary=? AND slot=? AND occurrence=? LIMIT 1
                    """, [partition, String(stamp), occurrence]).isEmpty { throw ScheduleRecovery.alreadyStarted }
                guard try rowsUnlocked("""
                    SELECT 1 FROM local_routine_runs WHERE boundary=? AND slot>=? LIMIT 1
                    """, [partition, String(stamp)]).isEmpty else { throw RoutineError.staleVersion }
                try executeUnlocked("INSERT INTO local_routine_runs VALUES (?,?,?,?)",
                                    [partition, occurrence, scope.edition, String(stamp)])
            } else {
                try executeUnlocked("INSERT INTO local_routine_runs VALUES (?,?,?,NULL)",
                                    [partition, occurrence, scope.edition])
            }
            try enqueueHistory(partition, event: start)
        }
    }

    func append(_ scope: RoutineAuthority, event: Data) throws {
        try transaction { try enqueueHistory(routinePartition(scope), event: event) }
    }

    func pendingRoutineHistory(_ scope: RoutineAuthority) throws -> [(id: String, payload: String)] {
        try withLock {
            try rowsUnlocked("""
                SELECT id, payload FROM local_routine_history WHERE boundary=? AND pending=1 ORDER BY rowid LIMIT 32
                """, [routinePartition(scope)]).map {
                    guard let id = $0["id"], let payload = $0["payload"] else { throw RoutineError.invalidResult }
                    return (id, payload)
                }
        }
    }

    func confirmRoutineHistory(_ scope: RoutineAuthority, id: String) throws {
        try withLock {
            try executeUnlocked("UPDATE local_routine_history SET pending=0 WHERE boundary=? AND id=?",
                                [routinePartition(scope), id])
        }
    }
}


struct PendingRoutinePost: Codable {
    let scope: RoutineAuthority
    let author: String
    let payload: Data
    let completion: Data
}

extension LocalAgentDatabase {
    func stagePost(_ item: PendingRoutinePost, run: String) throws {
        try transaction {
            let keys = [try routinePartition(item.scope), run]
            guard try !rowsUnlocked("SELECT 1 FROM routine_open WHERE boundary=? AND run=? AND step='' AND delivery IS NULL", keys).isEmpty
            else { throw RoutineError.staleVersion }
            try executeUnlocked("UPDATE routine_open SET delivery=? WHERE boundary=? AND run=? AND step=''",
                                [try JSONEncoder().encode(item).base64EncodedString()] + keys)
        }
    }

    // Called between slots only. Close interrupted work without ever rerunning agents.
    func recoverRoutine(_ scope: RoutineAuthority) throws -> [PendingRoutinePost] {
        var pending = [PendingRoutinePost]()
        let partition = try routinePartition(scope)
        try transaction {
            guard try !rowsUnlocked("SELECT 1 FROM sqlite_master WHERE name='routine_open'").isEmpty else { return }
            for row in try rowsUnlocked("SELECT summary,delivery FROM routine_open WHERE boundary=? ORDER BY step DESC", [partition]) {
                if let value = row["delivery"], !value.isEmpty {
                    let post = try JSONDecoder().decode(PendingRoutinePost.self, from: Data(base64Encoded: value) ?? Data())
                    guard post.scope == scope else { throw RoutineError.staleVersion }
                    pending.append(post)
                    continue
                }
                guard let raw = row["summary"],
                      var event = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? RoutineObject
                else { throw RoutineError.invalidResult }
                event["state"] = "interrupted"
                event["error"] = "Host interrupted before completion."
                event["timestamp_ms"] = Int64(Date().timeIntervalSince1970 * 1000)
                try enqueueHistory(partition, event: Data(routineJSON(event).utf8))
            }
        }
        return pending
    }
}

extension LocalAgentDatabase {
    func hasPendingPost(_ scope: RoutineAuthority, run: String) throws -> Bool {
        try withLock {
            try !rowsUnlocked("SELECT 1 FROM routine_open WHERE boundary=? AND run=? AND step='' AND delivery IS NOT NULL",
                              [routinePartition(scope), run]).isEmpty
        }
    }
}
