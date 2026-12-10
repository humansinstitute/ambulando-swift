import Foundation

/// Why the topic index tables cannot be shown right now. The topic index is read ONLY from the tables: these are the visible states
/// that replace it (never a Files fallback). Every state offers a Retry.
public enum CohortIndexUnavailable: Sendable, Equatable {
    /// Ambulando App Data (or this build's reviewed Chief of Staff tables) is not installed on this workspace.
    case notInstalled
    /// The owner has not approved the topic index update yet (Manage Workspace → NStack Schema).
    case needsApproval
    /// An installed manifest this build has no reviewed extension for.
    case unsupported
    /// The tables are installed but this cohort's `cos_job_status` row says `storage_phase` is not `active` (the cutover has not run).
    case notActive(phase: String)
    /// The server, network or approval could not be confirmed; retry. Carries a short machine code.
    case unavailable(String)

    public var title: String {
        switch self {
        case .notInstalled: "Topic index tables are not installed"
        case .needsApproval: "Topic index update needs approval"
        case .unsupported: "Topic index tables are not supported by this app version"
        case .notActive: "Topic index is not on NStack tables yet"
        case .unavailable: "Topic index is unavailable"
        }
    }

    public var message: String {
        switch self {
        case .notInstalled: "This workspace has not installed the Chief of Staff topic index tables. The workspace owner can add them in Manage Workspace → NStack Schema."
        case .needsApproval: "The workspace owner must approve the topic index update in Manage Workspace → NStack Schema before topics can be shown."
        case .unsupported: "This workspace has a newer or unreviewed topic index schema. Update Ambulando, then try again."
        case .notActive(let phase): "The topic index has not been switched to NStack tables for this Chief of Staff yet (state: \(phase.isEmpty ? "unknown" : phase))."
        case .unavailable: "The topic index tables could not be reached or verified right now. Nothing is shown from older copies."
        }
    }

    /// The short code shown beside the message so a failure can be diagnosed.
    public var reasonCode: String {
        switch self {
        case .notInstalled: "not_installed"
        case .needsApproval: "needs_approval"
        case .unsupported: "unsupported_manifest"
        case .notActive(let phase): "storage_phase_\(phase.isEmpty ? "missing" : phase)"
        case .unavailable(let code): code
        }
    }
}

/// The Chief of Staff topic index as NStack App Data tables, read by keyset query (docs/chief-of-staff-tables.md).
///
/// The tables are the ONLY source of the index. When they are not installed, not approved, not active or cannot be confirmed, the read
/// says so (`CohortIndexUnavailable`); it never falls back to the frozen Files. The rows are assembled into the same documents the
/// parser, correction replay and UI already use. This mirrors Android's `ChiefOfStaffTables` and reads the same cross-language fixture.
enum ChiefOfStaffTables {
    static let pageSize = 200
    static let maxPages = 400
    static let names = ["cos_topics", "cos_evidence", "cos_corrections", "cos_job_status", "cos_coverage"]

    enum Read {
        /// The tables cannot be shown (not installed, not approved, not active, or unconfirmable): a visible state, never the Files.
        case unavailable(CohortIndexUnavailable)
        /// The tables are installed and approved but this cohort has no status row yet: the index has not published.
        case notPublished
        case active(Active)
    }

    struct Active {
        let profileVersion: Int64
        let jobStatus: [String: Any]
        let jobStatusVersion: String
        let ontology: [String: Any]
        let ontologyVersion: String
        let corrections: [String: Any]
        let correctionsVersion: String
        /// The rows these documents were built from (persisted as the local copy) and whether this read changed any of them.
        let rows: ChiefOfStaffRowSet
        let changed: Bool
    }

    /// `<first 10 hex of sha256(cohort id)>.<logical id>`: row ids are global per table, so they carry the cohort.
    static func rowId(cohortId: String, logicalId: String) -> String { String(SHA256Hex.of(cohortId).prefix(10)) + "." + logicalId }

    private static func base(_ workspaceId: String, _ appNpub: String) -> String { "/api/v5/workspaces/\(workspaceId.lowercased())/apps/\(appNpub)" }

    private static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    /// Reads the index. With `previous` (the persisted copy for this cohort channel and profile) only rows changed since its cursors are fetched
    /// and merged; without it, or when it is older than `fullSyncInterval`, every row is read. The four tables are read concurrently.
    /// `progress` receives the rows so far: with `publish` true once topics, corrections and coverage are complete (a first load shows topics
    /// while evidence continues); with `publish` false every few pages, to persist a partial read that the next read resumes from.
    static func read(client: TowerClient, workspaceId: String, appNpub: String, ownerNpub: String, agentNpub: String, assignmentEpoch: Int,
                     channelId: String, channelRaw: Data, verifiedAt: Date, package: TypedChiefOfStaffPackage, previous: ChiefOfStaffRowSet?, now: Date = Date(),
                     progress: (@Sendable (ChiefOfStaffRowSet, _ publish: Bool) -> Void)? = nil) async throws -> Read {
        let state: TypedChiefOfStaffState
        do { state = try await TypedChiefOfStaffInstaller(client: client, workspaceId: workspaceId, appNpub: appNpub, package: package).state() }
        catch is CancellationError { throw CancellationError() }
        catch { return .unavailable(.unavailable("network")) }
        let profileVersion: Int64
        switch state {
        case .ready(let version): profileVersion = version
        case .unavailable(let code): return .unavailable(.unavailable(code))
        case .notInstalled: return .unavailable(.notInstalled)
        case .needsApproval: return .unavailable(.needsApproval)
        case .unsupported: return .unavailable(.unsupported)
        }
        let header = String(profileVersion)
        let cohortId = ChiefOfStaffContract.cohortId(ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: assignmentEpoch)
        let statusPath = "\(base(workspaceId, appNpub))/tables/cos_job_status/rows/\(rowId(cohortId: cohortId, logicalId: "current"))"
        let first = try await client.exchange(method: "GET", path: statusPath, appNpub: nil, jsonBody: nil, appDataManifestVersion: header)
        if first.status == 404 { return .notPublished }
        guard (200...299).contains(first.status) else { return .unavailable(.unavailable("http_\(first.status)")) }
        guard let status = object(first.body)?["row"] as? [String: Any] else { return .unavailable(.unavailable("malformed_status_row")) }
        if status.text("container_id") != channelId || status.text("deleted_at") != nil { return .notPublished }
        if status.text("storage_phase") != "active" { return .unavailable(.notActive(phase: status.text("storage_phase") ?? "")) }

        // A copy for another profile, or one that cannot be trusted to show deletions any longer, is read again in full; it stays on screen until then.
        let usable = previous.flatMap { $0.channelId == channelId && $0.profileVersion == profileVersion ? $0 : nil }
        let full = usable == nil || now.timeIntervalSince(usable!.fullSyncAt) > ChiefOfStaffRowSet.fullSyncInterval
        let progressive = usable == nil
        var seed = ChiefOfStaffRowSet(channelId: channelId, channelRaw: channelRaw, profileVersion: profileVersion, verifiedAt: verifiedAt, fullSyncAt: usable?.fullSyncAt ?? now)
        if let usable, !full { seed = usable; seed.verifiedAt = verifiedAt }
        let topicsSince = full ? nil : seed.cursors["cos_topics"], evidenceSince = full ? nil : seed.cursors["cos_evidence"]
        let acc = ChiefOfStaffRowAccumulator(seed)
        acc.setStatus(status)
        let published = PublishedOnce()
        func settled() {
            // Topics, corrections and coverage are complete: a first load can show them while evidence is still arriving.
            let snap = acc.snapshot()
            if progressive, snap.complete.isSuperset(of: ["cos_topics", "cos_corrections", "cos_coverage"]), published.claim() { progress?(snap, true) }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await fetchTable(client, workspaceId, appNpub, header, "cos_topics", channelId, order: "changed_at", since: topicsSince, acc: acc) { _ in }
                settled()
            }
            group.addTask {
                try await fetchTable(client, workspaceId, appNpub, header, "cos_evidence", channelId, order: "changed_at", since: evidenceSince, acc: acc) { pages in
                    if !full || progressive, pages % 4 == 0 { progress?(acc.snapshot(), false) }
                }
            }
            group.addTask {
                try await fetchTable(client, workspaceId, appNpub, header, "cos_corrections", channelId, order: "authored_at", since: nil, acc: acc, replace: true) { _ in }
                settled()
            }
            group.addTask {
                try await fetchTable(client, workspaceId, appNpub, header, "cos_coverage", channelId, order: "section", since: nil, acc: acc, replace: true) { _ in }
                settled()
            }
            try await group.waitForAll()
        }
        // The status row is read first and again last: a cutover rolled back mid-read must not mix storages.
        let after = try await client.exchange(method: "GET", path: statusPath, appNpub: nil, jsonBody: nil, appDataManifestVersion: header)
        guard (200...299).contains(after.status), (object(after.body)?["row"] as? [String: Any])?.text("storage_phase") == "active" else {
            return .unavailable(.unavailable("storage_changed_during_read"))
        }
        acc.setStatus(object(after.body)?["row"] as? [String: Any] ?? status)
        let rows = acc.finish(profileVersion: profileVersion, fullSyncAt: full ? now : nil)
        return .active(assemble(rows, workspaceId: workspaceId, appNpub: appNpub, ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: assignmentEpoch,
                                changed: acc.changed || previous == nil))
    }

    /// Assembles the documents the parser, correction replay and UI use from a row set (no request: this is also how the local copy is shown).
    static func assemble(_ rows: ChiefOfStaffRowSet, workspaceId: String, appNpub: String, ownerNpub: String, agentNpub: String, assignmentEpoch: Int, changed: Bool) -> Active {
        let cohortId = ChiefOfStaffContract.cohortId(ownerNpub: ownerNpub, agentNpub: agentNpub, assignmentEpoch: assignmentEpoch)
        let status = rows.status ?? [:]
        let topics = rows.list("cos_topics"), evidence = rows.list("cos_evidence"), corrections = rows.list("cos_corrections"), coverage = rows.list("cos_coverage")
        let coverageDoc = coverageDocument(coverage)
        let jobStatus = jobStatusDocument(status, coverage: coverageDoc, workspaceId: workspaceId, ownerNpub: ownerNpub, appNpub: appNpub, cohortId: cohortId)
        let ontology = ontologyDocument(topics, evidence, status: status, coverage: coverageDoc, workspaceId: workspaceId, ownerNpub: ownerNpub, appNpub: appNpub,
                                        agentNpub: agentNpub, cohortId: cohortId, assignmentEpoch: assignmentEpoch, jobStatus: jobStatus)
        let correctionDoc = correctionsDocument(corrections, workspaceId: workspaceId, ownerNpub: ownerNpub, appNpub: appNpub, cohortId: cohortId, assignmentEpoch: assignmentEpoch)
        return Active(profileVersion: rows.profileVersion, jobStatus: jobStatus, jobStatusVersion: "row:\(status.text("row_version") ?? "")",
                      ontology: ontology, ontologyVersion: token(topics + evidence), corrections: correctionDoc, correctionsVersion: token(corrections),
                      rows: rows, changed: changed)
    }

    /// Hands out one claim, so the first load publishes its topics once however the concurrent reads finish.
    final class PublishedOnce: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
    }

    private static func token(_ rows: [[String: Any]]) -> String {
        String(SHA256Hex.of(rows.map { "\($0.text("id") ?? "")@\($0.text("row_version") ?? "")" }.sorted().joined(separator: "\n")).prefix(32))
    }

    /// The rows of `table` in this cohort channel, by keyset pages of 200 (not snapshot sync, which caps at 10,000 rows), merged into `acc`. With `since`
    /// only rows whose `changed_at` is at or after it are read (the `container_id, changed_at` index serves the filter and the order). Tables whose
    /// read is complete replace the accumulated rows when `replace` is set. `pageDone` receives the number of pages read so far.
    static func fetchTable(_ client: TowerClient, _ workspaceId: String, _ appNpub: String, _ header: String, _ table: String, _ channelId: String,
                           order: String, since: String?, acc: ChiefOfStaffRowAccumulator, replace: Bool = false, pageDone: (Int) -> Void) async throws {
        var after: String?
        var seen = Set<String>()
        var collected: [[String: Any]] = []
        var newest: String?
        for page in 1...maxPages {
            var filters: [CoreJSON] = [.object(["column": .string("container_id"), "op": .string("eq"), "value": .string(channelId)])]
            if let since { filters.append(.object(["column": .string("changed_at"), "op": .string("gte"), "value": .string(since)])) }
            var body: [String: CoreJSON] = [
                "where": .array(filters),
                "order": .array([.object(["column": .string(order), "direction": .string("asc")])]),
                "limit": .integer(Int64(pageSize)),
            ]
            if let after { body["after"] = .string(after) }
            let r = try await client.exchange(method: "POST", path: "\(base(workspaceId, appNpub))/tables/\(table)/query", appNpub: nil,
                                              jsonBody: try CoreJSON.object(body).canonicalData(), appDataManifestVersion: header)
            guard (200...299).contains(r.status), let o = object(r.body) else { throw ChiefOfStaffError.offline("Topic index table \(table) could not be read (HTTP \(r.status)).") }
            guard let rows = o["rows"] as? [[String: Any]] else { throw ChiefOfStaffError.integrity("Topic index table \(table) returned no rows list.") }
            let visible = rows.filter { $0.text("deleted_at") == nil && $0.text("container_id") == channelId }
            if let last = rows.last?.text("changed_at") { newest = last }
            let more = o["has_more"] as? Bool == true
            if replace { collected += visible } else {
                acc.merge(table: table, rows: visible, cursor: newest.map(ChiefOfStaffRowSet.cursor(after:)) ?? since, complete: !more)
            }
            pageDone(page)
            if !more {
                if replace { acc.merge(table: table, rows: collected, cursor: nil, complete: true, replace: true) }
                return
            }
            guard let next = o["after"] as? String, !next.isEmpty, seen.insert(next).inserted, !rows.isEmpty else {
                throw ChiefOfStaffError.integrity("Topic index table \(table) has an invalid or repeating cursor.")
            }
            after = next
        }
        throw ChiefOfStaffError.integrity("Topic index table \(table) is larger than this build reads.")
    }

    // MARK: Rows to documents (the inverse of scripts/chief-of-staff/tables.mjs)

    private static func parseObject(_ text: String?) -> [String: Any] {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }
        return object(Data(text.utf8)) ?? [:]
    }

    private static func parseArray(_ text: String?) -> [Any] {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any] ?? []
    }

    /// A record's columns over its body, minus the fields the record never had (`_absent`), so nothing is added on the way back.
    private static func restore(_ record: [String: Any], _ body: [String: Any]) -> [String: Any] {
        let absent = Set((body["_absent"] as? [Any])?.compactMap { $0 as? String } ?? [])
        var merged: [String: Any] = [:]
        for (k, v) in body where k != "_absent" && k != "_orig" { merged[k] = v }
        for (k, v) in record { merged[k] = v }
        // NStack normalises timestamps it stores; the exact text the document had travels in the body.
        for (k, v) in (body["_orig"] as? [String: Any]) ?? [:] { merged[k] = v }
        for k in absent { merged.removeValue(forKey: k) }
        return merged
    }

    static func topic(from row: [String: Any]) -> [String: Any] {
        var record: [String: Any] = [
            "id": row.text("topic_key") ?? "", "name": row.text("name") ?? "", "kind": row.text("kind") ?? "",
            "aliases": parseArray(row.text("aliases_json")), "description": row.text("description") ?? "",
            "archived": row.flag("archived"), "source_origin": row.text("source_origin") ?? "discovered",
        ]
        if let updated = row.text("topic_updated_at") { record["updated_at"] = updated }
        // Version 5 columns; a version 4 row has none, and its body_json may still carry them. The column wins over the body.
        if let keywords = row.text("keywords_json"), case let list = parseArray(keywords), !list.isEmpty { record["keywords"] = list }
        if let active = row.text("last_human_activity_at") { record["last_human_activity_at"] = active }
        return restore(record, parseObject(row.text("body_json")))
    }

    static func evidence(from row: [String: Any]) -> [String: Any] {
        var record: [String: Any] = [
            "id": row.text("evidence_key") ?? "", "topic_id": row.text("topic_key") ?? "", "source_type": row.text("source_type") ?? "",
            "record_id": row.text("record_id") ?? "", "channel_id": row.text("channel_id").map { $0 as Any } ?? NSNull(),
            "thread_id": row.text("thread_id").map { $0 as Any } ?? NSNull(), "source_title": row.text("source_title") ?? "",
            "explanation": row.text("explanation") ?? "", "score": (row.double("score_bp") ?? 0) / 10000.0,
            "status": row.text("status") ?? "active", "pinned": row.flag("pinned"),
        ]
        if let name = row.text("channel_name") { record["channel_name"] = name }
        if let updated = row.text("evidence_updated_at") { record["updated_at"] = updated }
        return restore(record, parseObject(row.text("body_json")))
    }

    private static func coverageDocument(_ rows: [[String: Any]]) -> [String: Any] {
        var doc = rows.first { $0.text("section") == "summary" }.map { parseObject($0.text("payload_json")) } ?? [:]
        let unsupported = rows.filter { $0.text("section") == "unsupported" }
            .sorted { ($0.int("seq") ?? 0) < ($1.int("seq") ?? 0) }
            .flatMap { parseArray($0.text("payload_json")) }
        doc["unsupported_inputs"] = unsupported
        return doc
    }

    private static func jobStatusDocument(_ row: [String: Any], coverage: [String: Any], workspaceId: String, ownerNpub: String, appNpub: String, cohortId: String) -> [String: Any] {
        let body = parseObject(row.text("body_json"))
        func nullable(_ key: String) -> Any { row.text(key).map { $0 as Any } ?? NSNull() }
        return [
            "schema": ChiefOfStaffContract.schemaJobStatus, "schema_version": 1, "workspace_id": workspaceId.lowercased(),
            "workspace_owner_npub": ownerNpub, "app_npub": appNpub, "cohort_id": cohortId, "assignment_epoch": row.int("epoch") ?? 1,
            "bound_agent_npub": row.text("bound_agent_npub") ?? "", "assignment_revision_seen": row.int("assignment_revision_seen") ?? 0,
            "schedule_state": row.text("schedule_state") ?? "", "autopilot_job_id": nullable("autopilot_job_id"),
            "pipeline_definition_id": nullable("pipeline_definition_id"), "cron_expression": nullable("cron_expression"), "timezone": nullable("timezone"),
            "last_run_at": nullable("last_run_at"), "last_success_at": nullable("last_success_at"), "last_error": nullable("last_error"),
            "topic_count": row.int("topic_count") ?? 0, "evidence_count": row.int("evidence_count") ?? 0, "cursor_summary": nullable("cursor_summary"),
            "coverage": coverage, "updated_at": body.text("updated_at") ?? row.text("changed_at") ?? "",
        ]
    }

    private static func ontologyDocument(_ topicRows: [[String: Any]], _ evidenceRows: [[String: Any]], status: [String: Any], coverage: [String: Any],
                                         workspaceId: String, ownerNpub: String, appNpub: String, agentNpub: String, cohortId: String, assignmentEpoch: Int,
                                         jobStatus: [String: Any]) -> [String: Any] {
        var redirects: [String: Any] = [:]
        var topics: [[String: Any]] = [], replayTopics: [Any] = []
        for row in topicRows {
            if let into = row.text("merged_into") { redirects[row.text("topic_key") ?? ""] = into }
            if row.flag("visible") { topics.append(topic(from: row)) }
            if let raw = row.text("raw_json") { replayTopics.append(parseObject(raw)) }
        }
        var evidence: [[String: Any]] = [], replayEvidence: [Any] = []
        for row in evidenceRows {
            if row.flag("visible") { evidence.append(Self.evidence(from: row)) }
            if let raw = row.text("raw_json") { replayEvidence.append(parseObject(raw)) }
        }
        return [
            "schema": ChiefOfStaffContract.schemaOntology, "schema_version": 1, "workspace_id": workspaceId.lowercased(), "workspace_owner_npub": ownerNpub,
            "app_npub": appNpub, "cohort_id": cohortId, "assignment_epoch": assignmentEpoch, "cohort_kind": "owner_agent_private", "agent_npub": agentNpub,
            "organisation_rules_version": 3, "snapshot_revision": min(status.int("snapshot_revision") ?? 0, Int(Int32.max)),
            "assignment_revision_seen": (jobStatus["assignment_revision_seen"] as? Int) ?? 0,
            "generated_at": jobStatus.text("last_success_at") ?? jobStatus.text("updated_at") ?? "", "coverage": coverage,
            "topics": topics, "evidence": evidence, "topic_redirects": redirects,
            "correction_replay": ["schema_version": 1, "topics": replayTopics, "evidence": replayEvidence] as [String: Any],
        ]
    }

    private static func correctionsDocument(_ rows: [[String: Any]], workspaceId: String, ownerNpub: String, appNpub: String, cohortId: String, assignmentEpoch: Int) -> [String: Any] {
        let corrections: [[String: Any]] = rows.map { row in
            var payload = parseObject(row.text("payload_json"))
            let originalCreatedAt = (payload["_orig"] as? [String: Any])?.text("created_at")
            payload.removeValue(forKey: "_orig")
            var m: [String: Any] = ["id": row.text("correction_key") ?? "", "kind": row.text("kind") ?? ""]
            if let topic = row.text("topic_key") { m["topic_id"] = topic }
            for (k, v) in payload { m[k] = v }
            m["created_by_npub"] = row.text("author_npub") ?? ""
            m["created_at"] = originalCreatedAt ?? row.text("authored_at") ?? ""
            return m
        }
        return [
            "schema": ChiefOfStaffContract.schemaCorrections, "schema_version": 1, "workspace_id": workspaceId.lowercased(), "workspace_owner_npub": ownerNpub,
            "app_npub": appNpub, "cohort_id": cohortId, "assignment_epoch": assignmentEpoch, "corrections": corrections,
            "updated_at": rows.compactMap { $0.text("authored_at") }.max() ?? "1970-01-01T00:00:00Z",
        ]
    }

    /// The row an owner or the agent appends for one correction (insert-only, idempotent by its id).
    static func correctionOp(cohortId: String, epoch: Int, correction: ChiefOfStaffCorrection, channelId: String) throws -> TypedRowOp {
        var payload = correction.toJSONObject()
        for key in ["id", "kind", "topic_id", "created_by_npub", "created_at"] { payload.removeValue(forKey: key) }
        payload["_orig"] = ["created_at": correction.createdAt]
        let payloadText = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        guard payloadText.count <= 24576 else { throw ChiefOfStaffError.invalid("This correction is too large to save.") }
        var data: [String: CoreJSON] = [
            "cohort_id": .string(cohortId), "epoch": .integer(Int64(epoch)), "correction_key": .string(correction.id), "kind": .string(correction.kind),
            "payload_json": .string(payloadText), "author_npub": .string(correction.createdByNpub), "authored_at": .string(correction.createdAt),
        ]
        if let topic = correction.topicId { data["topic_key"] = .string(topic) }
        return TypedRowOp("cos_corrections", rowId(cohortId: cohortId, logicalId: correction.id), "insert", "0", .object(data), container: channelId)
    }
}

extension Dictionary where Key == String, Value == Any {
    /// A string column; the empty/absent distinction is the caller's (a JSON null is absent).
    func text(_ key: String) -> String? { self[key] as? String }
    func flag(_ key: String) -> Bool { (self[key] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false }
    /// A numeric column the server may send as a JSON number or a decimal string.
    func double(_ key: String) -> Double? {
        if let n = self[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        return (self[key] as? String).flatMap(Double.init)
    }
    func int(_ key: String) -> Int? {
        if let n = self[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        return (self[key] as? String).flatMap { Int($0) ?? Double($0).map(Int.init) }
    }
}
