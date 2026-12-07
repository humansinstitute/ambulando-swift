import Foundation

extension Schema {
    static let v15PersonalInboxServerTables = [
        "personal_inbox_bindings",
        "personal_inbox_preparations",
        "personal_inbox_proposals",
        "personal_inbox_options",
        "personal_inbox_selections",
        "personal_inbox_handoffs",
    ]

    static func migrateV15(_ db: SQLiteConnection) throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS personal_inbox_bindings(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, channel_id TEXT NOT NULL,
          owner_actor_id TEXT NOT NULL, owner_npub TEXT NOT NULL, inbox_scope_id TEXT,
          assigned_cos_actor_id TEXT, assigned_cos_npub TEXT, assigned_cos_display_name TEXT,
          assignment_revision INTEGER NOT NULL DEFAULT 0, runtime_kind TEXT,
          skill_version TEXT NOT NULL DEFAULT 'processing-inbox.v1', contract_version INTEGER NOT NULL DEFAULT 1,
          provisioning_state TEXT NOT NULL DEFAULT 'active', row_version INTEGER NOT NULL DEFAULT 1,
          deleted INTEGER NOT NULL DEFAULT 0, raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE TABLE IF NOT EXISTS personal_inbox_captures(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, channel_id TEXT NOT NULL,
          source_message_id TEXT NOT NULL, source_thread_id TEXT NOT NULL,
          source_row_version INTEGER NOT NULL DEFAULT 1, captured_at TEXT NOT NULL,
          processing_generation INTEGER NOT NULL DEFAULT 1, disposition TEXT NOT NULL DEFAULT 'active',
          active_proposal_id TEXT, active_selection_id TEXT, active_handoff_id TEXT,
          processed_at TEXT, row_version INTEGER NOT NULL DEFAULT 0,
          local_body TEXT, local_attachments_json TEXT NOT NULL DEFAULT '[]',
          is_pending_local INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0,
          raw TEXT NOT NULL DEFAULT '{}',
          PRIMARY KEY(workspace_id, id));
        CREATE INDEX IF NOT EXISTS personal_inbox_captures_fifo ON personal_inbox_captures(workspace_id, disposition, captured_at ASC, id ASC);
        CREATE UNIQUE INDEX IF NOT EXISTS personal_inbox_captures_source_msg ON personal_inbox_captures(workspace_id, source_message_id);
        CREATE TABLE IF NOT EXISTS personal_inbox_preparations(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, capture_item_id TEXT NOT NULL,
          processing_generation INTEGER NOT NULL, source_row_version INTEGER NOT NULL,
          assignment_revision INTEGER NOT NULL, created_by_actor_id TEXT NOT NULL,
          assigned_producer_actor_id TEXT NOT NULL, assigned_producer_npub TEXT NOT NULL,
          runtime_kind TEXT NOT NULL, status TEXT NOT NULL, attempt_operation_id TEXT NOT NULL,
          lease_expires_at TEXT NOT NULL, proposal_id TEXT, error_code TEXT, error_message TEXT,
          coverage_json TEXT NOT NULL DEFAULT '{}', row_version INTEGER NOT NULL DEFAULT 1,
          deleted INTEGER NOT NULL DEFAULT 0, raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE INDEX IF NOT EXISTS personal_inbox_preps_item ON personal_inbox_preparations(workspace_id, capture_item_id, processing_generation);
        CREATE TABLE IF NOT EXISTS personal_inbox_proposals(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, capture_item_id TEXT NOT NULL,
          processing_generation INTEGER NOT NULL, source_message_id TEXT NOT NULL,
          source_row_version INTEGER NOT NULL, assignment_revision INTEGER NOT NULL,
          created_by_actor_id TEXT NOT NULL, preparing_actor_npub TEXT NOT NULL,
          contract_version INTEGER NOT NULL, skill_version TEXT NOT NULL,
          interpretation TEXT NOT NULL, commentary_message_id TEXT,
          topics_evidence_json TEXT NOT NULL DEFAULT '[]', coverage_gaps_json TEXT NOT NULL DEFAULT '[]',
          content_sha256 TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE INDEX IF NOT EXISTS personal_inbox_proposals_item ON personal_inbox_proposals(workspace_id, capture_item_id, processing_generation);
        CREATE TABLE IF NOT EXISTS personal_inbox_options(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, proposal_id TEXT NOT NULL,
          option_key TEXT NOT NULL, presentation_order INTEGER NOT NULL,
          is_recommendation INTEGER NOT NULL DEFAULT 0, is_chat_handoff INTEGER NOT NULL DEFAULT 0,
          label TEXT NOT NULL, rationale TEXT, action_kind TEXT NOT NULL,
          payload_version INTEGER NOT NULL DEFAULT 1, destination_scope_id TEXT,
          destination_channel_id TEXT, destination_thread_id TEXT, destination_label TEXT NOT NULL,
          prepared_body TEXT NOT NULL, prepared_mentions_json TEXT NOT NULL DEFAULT '[]',
          action_payload_json TEXT NOT NULL DEFAULT '{}', referenced_sources_json TEXT NOT NULL DEFAULT '[]',
          preconditions_json TEXT NOT NULL DEFAULT '{}', deleted INTEGER NOT NULL DEFAULT 0,
          raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE INDEX IF NOT EXISTS personal_inbox_options_proposal ON personal_inbox_options(workspace_id, proposal_id, presentation_order ASC);
        CREATE TABLE IF NOT EXISTS personal_inbox_selections(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, capture_item_id TEXT NOT NULL,
          processing_generation INTEGER NOT NULL, proposal_id TEXT, proposal_content_sha256 TEXT,
          option_id TEXT, option_key TEXT NOT NULL, selection_kind TEXT NOT NULL,
          operation_id TEXT NOT NULL, destination_channel_id TEXT, destination_thread_id TEXT,
          destination_message_id TEXT, selected_outgoing_body TEXT,
          selected_mentions_json TEXT NOT NULL DEFAULT '[]', signed_instruction_event_json TEXT,
          outgoing_body_sha256 TEXT, signed_event_id TEXT, selected_at TEXT NOT NULL,
          deleted INTEGER NOT NULL DEFAULT 0, raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE UNIQUE INDEX IF NOT EXISTS personal_inbox_selections_gen ON personal_inbox_selections(workspace_id, capture_item_id, processing_generation);
        CREATE TABLE IF NOT EXISTS personal_inbox_handoffs(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, capture_item_id TEXT NOT NULL,
          selection_id TEXT NOT NULL, operation_id TEXT NOT NULL, action_kind TEXT NOT NULL,
          status TEXT NOT NULL, destination_scope_id TEXT, destination_channel_id TEXT,
          destination_thread_id TEXT, destination_message_id TEXT, destination_record_type TEXT,
          destination_record_id TEXT, destination_label TEXT NOT NULL, signed_event_id TEXT,
          error_code TEXT, error_message TEXT, completed_at TEXT, row_version INTEGER NOT NULL DEFAULT 1,
          deleted INTEGER NOT NULL DEFAULT 0, raw TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE INDEX IF NOT EXISTS personal_inbox_handoffs_item ON personal_inbox_handoffs(workspace_id, capture_item_id);
        CREATE TABLE IF NOT EXISTS personal_inbox_outbox(
          workspace_id TEXT NOT NULL, id TEXT NOT NULL, kind TEXT NOT NULL,
          capture_item_id TEXT NOT NULL, processing_generation INTEGER NOT NULL DEFAULT 1,
          operation_id TEXT NOT NULL, payload_json TEXT NOT NULL,
          state TEXT NOT NULL DEFAULT 'queued', error_code TEXT, error_message TEXT,
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
          PRIMARY KEY(workspace_id, id));
        CREATE UNIQUE INDEX IF NOT EXISTS personal_inbox_outbox_op ON personal_inbox_outbox(workspace_id, operation_id);
        """)
    }
}

private func personalInboxNowISO() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: Date())
}

private func personalInboxParseISO(_ value: String) -> Date? {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = fractional.date(from: value) { return d }
    return ISO8601DateFormatter().date(from: value)
}

enum PersonalInboxDirectory {
    static func key(_ workspaceId: String) -> String { "ambulando.personal-inbox.directory.v1:" + workspaceId }
}

extension StoreWriter {
    /// Keeps the server authority's actor -> npub directory from the latest core catch-up, so proposal provenance is
    /// checked against current authority even before the separate members refresh has run.
    public func savePersonalInboxDirectory(workspaceId: String, authority: CoreJSON) async throws {
        var directory: [String: CoreJSON] = [:]
        for member in authority["members"]?.values ?? [] {
            guard let actor = member["actor_id"]?.text, let npub = member["npub"]?.text else { continue }
            directory[actor] = .string(npub)
        }
        let encoded = String(decoding: try CoreJSON.object(directory).canonicalData(), as: UTF8.self)
        let key = PersonalInboxDirectory.key(workspaceId)
        let current = try db.prepare("SELECT value FROM app_state WHERE key = ?")
        try current.bind([.text(key)])
        if try current.step(), current.text(0) == encoded { return }
        try db.prepare("INSERT INTO app_state(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value").run([.text(key), .text(encoded)])
        await emit([ChangeKey(.personalInbox, workspaceId)])
    }

    public func upsertPersonalInboxRow(workspaceId: String, table: String, row: CoreJSON) async throws {
        guard let id = row["id"]?.text else { return }
        let deleted: Int64 = (row["deleted_at"]?.text != nil || row["record_state"]?.text == "deleted") ? 1 : 0
        let version = PersonalInboxProtocol.flexibleInt64(row["row_version"]) ?? 1
        let raw = String(decoding: try row.canonicalData(), as: UTF8.self)
        let nowStamp = personalInboxNowISO()

        try db.transaction {
            switch table {
            case "inbox_bindings":
                try db.prepare("""
                INSERT INTO personal_inbox_bindings(
                  workspace_id, id, channel_id, owner_actor_id, owner_npub, inbox_scope_id,
                  assigned_cos_actor_id, assigned_cos_npub, assigned_cos_display_name,
                  assignment_revision, runtime_kind, skill_version, contract_version,
                  provisioning_state, row_version, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET
                  channel_id=excluded.channel_id, inbox_scope_id=excluded.inbox_scope_id,
                  assigned_cos_actor_id=excluded.assigned_cos_actor_id, assigned_cos_npub=excluded.assigned_cos_npub,
                  assigned_cos_display_name=excluded.assigned_cos_display_name, assignment_revision=excluded.assignment_revision,
                  runtime_kind=excluded.runtime_kind, skill_version=excluded.skill_version,
                  contract_version=excluded.contract_version, provisioning_state=excluded.provisioning_state,
                  row_version=excluded.row_version, deleted=excluded.deleted, raw=excluded.raw
                WHERE excluded.row_version >= personal_inbox_bindings.row_version
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["container_id"]?.text ?? row["channel_id"]?.text ?? ""),
                    .text(row["owner_actor_id"]?.text ?? ""),
                    .text(row["owner_npub"]?.text ?? ""),
                    row["inbox_scope_id"]?.text.sql ?? .null,
                    row["assigned_cos_actor_id"]?.text.sql ?? .null,
                    row["assigned_cos_npub"]?.text.sql ?? .null,
                    row["assigned_cos_display_name"]?.text.sql ?? .null,
                    .int(PersonalInboxProtocol.flexibleInt64(row["assignment_revision"]) ?? 0),
                    row["runtime_kind"]?.text.sql ?? .null,
                    .text(row["skill_version"]?.text ?? personalInboxSkillVersion),
                    .int(PersonalInboxProtocol.flexibleInt64(row["contract_version"]) ?? 1),
                    .text(row["provisioning_state"]?.text ?? "active"),
                    .int(version), .int(deleted), .text(raw),
                ])

            case "capture_items":
                try db.prepare("""
                INSERT INTO personal_inbox_captures(
                  workspace_id, id, channel_id, source_message_id, source_thread_id,
                  source_row_version, captured_at, processing_generation, disposition,
                  active_proposal_id, active_selection_id, active_handoff_id, processed_at,
                  row_version, is_pending_local, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,0,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET
                  channel_id=excluded.channel_id,
                  source_message_id=CASE WHEN excluded.source_message_id != '' THEN excluded.source_message_id ELSE personal_inbox_captures.source_message_id END,
                  source_thread_id=CASE WHEN excluded.source_thread_id != '' THEN excluded.source_thread_id ELSE personal_inbox_captures.source_thread_id END,
                  source_row_version=excluded.source_row_version,
                  processing_generation=excluded.processing_generation, disposition=excluded.disposition,
                  active_proposal_id=excluded.active_proposal_id, active_selection_id=excluded.active_selection_id,
                  active_handoff_id=excluded.active_handoff_id, processed_at=excluded.processed_at,
                  row_version=excluded.row_version, is_pending_local=0, deleted=excluded.deleted, raw=excluded.raw
                WHERE excluded.row_version >= personal_inbox_captures.row_version
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["container_id"]?.text ?? row["channel_id"]?.text ?? ""),
                    .text(row["source_message_id"]?.text ?? ""),
                    .text(row["source_thread_id"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["source_row_version"]) ?? 1),
                    .text(row["captured_at"]?.text ?? nowStamp),
                    .int(PersonalInboxProtocol.flexibleInt64(row["processing_generation"]) ?? 1),
                    .text(row["disposition"]?.text ?? "active"),
                    row["active_proposal_id"]?.text.sql ?? .null,
                    row["active_selection_id"]?.text.sql ?? .null,
                    row["active_handoff_id"]?.text.sql ?? .null,
                    row["processed_at"]?.text.sql ?? .null,
                    .int(version), .int(deleted), .text(raw),
                ])

            case "capture_preparations":
                try db.prepare("""
                INSERT INTO personal_inbox_preparations(
                  workspace_id, id, capture_item_id, processing_generation, source_row_version,
                  assignment_revision, created_by_actor_id, assigned_producer_actor_id, assigned_producer_npub,
                  runtime_kind, status, attempt_operation_id, lease_expires_at, proposal_id,
                  error_code, error_message, coverage_json, row_version, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET
                  source_row_version=excluded.source_row_version, status=excluded.status,
                  attempt_operation_id=excluded.attempt_operation_id, lease_expires_at=excluded.lease_expires_at,
                  proposal_id=excluded.proposal_id, error_code=excluded.error_code,
                  error_message=excluded.error_message, coverage_json=excluded.coverage_json,
                  row_version=excluded.row_version, deleted=excluded.deleted, raw=excluded.raw
                WHERE excluded.row_version >= personal_inbox_preparations.row_version
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["capture_item_id"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["processing_generation"]) ?? 1),
                    .int(PersonalInboxProtocol.flexibleInt64(row["source_row_version"]) ?? 1),
                    .int(PersonalInboxProtocol.flexibleInt64(row["assignment_revision"]) ?? 0),
                    .text(row["created_by_actor_id"]?.text ?? ""),
                    .text(row["assigned_producer_actor_id"]?.text ?? ""),
                    .text(row["assigned_producer_npub"]?.text ?? ""),
                    .text(row["runtime_kind"]?.text ?? "autopilot"),
                    .text(row["status"]?.text ?? "claimed"),
                    .text(row["attempt_operation_id"]?.text ?? ""),
                    .text(row["lease_expires_at"]?.text ?? ""),
                    row["proposal_id"]?.text.sql ?? .null,
                    row["error_code"]?.text.sql ?? .null,
                    row["error_message"]?.text.sql ?? .null,
                    .text(row["coverage_json"]?.text ?? "{}"),
                    .int(version), .int(deleted), .text(raw),
                ])

            case "capture_proposals":
                try db.prepare("""
                INSERT INTO personal_inbox_proposals(
                  workspace_id, id, capture_item_id, processing_generation, source_message_id,
                  source_row_version, assignment_revision, created_by_actor_id, preparing_actor_npub,
                  contract_version, skill_version, interpretation, commentary_message_id,
                  topics_evidence_json, coverage_gaps_json, content_sha256, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET deleted=excluded.deleted, raw=excluded.raw
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["capture_item_id"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["processing_generation"]) ?? 1),
                    .text(row["source_message_id"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["source_row_version"]) ?? 1),
                    .int(PersonalInboxProtocol.flexibleInt64(row["assignment_revision"]) ?? 0),
                    .text(row["created_by_actor_id"]?.text ?? ""),
                    .text(row["preparing_actor_npub"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["contract_version"]) ?? 1),
                    .text(row["skill_version"]?.text ?? personalInboxSkillVersion),
                    .text(row["interpretation"]?.text ?? ""),
                    row["commentary_message_id"]?.text.sql ?? .null,
                    .text(row["topics_evidence_json"]?.text ?? "[]"),
                    .text(row["coverage_gaps_json"]?.text ?? "[]"),
                    .text(row["content_sha256"]?.text ?? ""),
                    .int(deleted), .text(raw),
                ])

            case "proposal_options":
                try db.prepare("""
                INSERT INTO personal_inbox_options(
                  workspace_id, id, proposal_id, option_key, presentation_order,
                  is_recommendation, is_chat_handoff, label, rationale, action_kind,
                  payload_version, destination_scope_id, destination_channel_id, destination_thread_id,
                  destination_label, prepared_body, prepared_mentions_json, action_payload_json,
                  referenced_sources_json, preconditions_json, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET deleted=excluded.deleted, raw=excluded.raw
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["proposal_id"]?.text ?? ""),
                    .text(row["option_key"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["presentation_order"]) ?? 1),
                    .int(row["is_recommendation"]?.flag == true ? 1 : 0),
                    .int(row["is_chat_handoff"]?.flag == true ? 1 : 0),
                    .text(row["label"]?.text ?? ""),
                    row["rationale"]?.text.sql ?? .null,
                    .text(row["action_kind"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["payload_version"]) ?? 1),
                    row["destination_scope_id"]?.text.sql ?? .null,
                    row["destination_channel_id"]?.text.sql ?? .null,
                    row["destination_thread_id"]?.text.sql ?? .null,
                    .text(row["destination_label"]?.text ?? ""),
                    .text(row["prepared_body"]?.text ?? ""),
                    .text(row["prepared_mentions_json"]?.text ?? "[]"),
                    .text(row["action_payload_json"]?.text ?? "{}"),
                    .text(row["referenced_sources_json"]?.text ?? "[]"),
                    .text(row["preconditions_json"]?.text ?? "{}"),
                    .int(deleted), .text(raw),
                ])

            case "capture_selections":
                try db.prepare("""
                INSERT INTO personal_inbox_selections(
                  workspace_id, id, capture_item_id, processing_generation, proposal_id,
                  proposal_content_sha256, option_id, option_key, selection_kind, operation_id,
                  destination_channel_id, destination_thread_id, destination_message_id,
                  selected_outgoing_body, selected_mentions_json, signed_instruction_event_json,
                  outgoing_body_sha256, signed_event_id, selected_at, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET deleted=excluded.deleted, raw=excluded.raw
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["capture_item_id"]?.text ?? ""),
                    .int(PersonalInboxProtocol.flexibleInt64(row["processing_generation"]) ?? 1),
                    row["proposal_id"]?.text.sql ?? .null,
                    row["proposal_content_sha256"]?.text.sql ?? .null,
                    row["option_id"]?.text.sql ?? .null,
                    .text(row["option_key"]?.text ?? ""),
                    .text(row["selection_kind"]?.text ?? "proposal_option"),
                    .text(row["operation_id"]?.text ?? ""),
                    row["destination_channel_id"]?.text.sql ?? .null,
                    row["destination_thread_id"]?.text.sql ?? .null,
                    row["destination_message_id"]?.text.sql ?? .null,
                    row["selected_outgoing_body"]?.text.sql ?? .null,
                    .text(row["selected_mentions_json"]?.text ?? "[]"),
                    row["signed_instruction_event_json"]?.text.sql ?? .null,
                    row["outgoing_body_sha256"]?.text.sql ?? .null,
                    row["signed_event_id"]?.text.sql ?? .null,
                    .text(row["selected_at"]?.text ?? nowStamp),
                    .int(deleted), .text(raw),
                ])

            case "capture_handoffs":
                try db.prepare("""
                INSERT INTO personal_inbox_handoffs(
                  workspace_id, id, capture_item_id, selection_id, operation_id, action_kind,
                  status, destination_scope_id, destination_channel_id, destination_thread_id,
                  destination_message_id, destination_record_type, destination_record_id,
                  destination_label, signed_event_id, error_code, error_message, completed_at,
                  row_version, deleted, raw)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(workspace_id, id) DO UPDATE SET
                  status=excluded.status, destination_channel_id=excluded.destination_channel_id,
                  destination_thread_id=excluded.destination_thread_id, destination_message_id=excluded.destination_message_id,
                  destination_record_type=excluded.destination_record_type, destination_record_id=excluded.destination_record_id,
                  destination_label=excluded.destination_label, signed_event_id=excluded.signed_event_id,
                  error_code=excluded.error_code, error_message=excluded.error_message,
                  completed_at=excluded.completed_at, row_version=excluded.row_version,
                  deleted=excluded.deleted, raw=excluded.raw
                WHERE excluded.row_version >= personal_inbox_handoffs.row_version
                """).run([
                    .text(workspaceId), .text(id),
                    .text(row["capture_item_id"]?.text ?? ""),
                    .text(row["selection_id"]?.text ?? ""),
                    .text(row["operation_id"]?.text ?? ""),
                    .text(row["action_kind"]?.text ?? ""),
                    .text(row["status"]?.text ?? "pending"),
                    row["destination_scope_id"]?.text.sql ?? .null,
                    row["destination_channel_id"]?.text.sql ?? .null,
                    row["destination_thread_id"]?.text.sql ?? .null,
                    row["destination_message_id"]?.text.sql ?? .null,
                    row["destination_record_type"]?.text.sql ?? .null,
                    row["destination_record_id"]?.text.sql ?? .null,
                    .text(row["destination_label"]?.text ?? ""),
                    row["signed_event_id"]?.text.sql ?? .null,
                    row["error_code"]?.text.sql ?? .null,
                    row["error_message"]?.text.sql ?? .null,
                    row["completed_at"]?.text.sql ?? .null,
                    .int(version), .int(deleted), .text(raw),
                ])

            default:
                return
            }
        }
        await emit([ChangeKey(.personalInbox, workspaceId)])
    }

    /// Durably saves an offline/online capture locally + enqueues its sync outbox item in ONE SQLite transaction.
    /// Appears immediately at the bottom of the FIFO active stack and survives process death. Returns only after the
    /// commit; any conflict throws and rolls back both rows, so the caller can keep the user's text.
    public func enqueuePersonalInboxCapture(
        workspaceId: String,
        channelId: String,
        captureId: String,
        messageId: String,
        threadId: String,
        operationId: String,
        body: String,
        attachmentsJson: String = "[]",
        payloadJson: String,
        capturedAt: String? = nil
    ) async throws {
        let stamp = capturedAt ?? personalInboxNowISO()
        try db.transaction {
            try db.prepare("""
            INSERT INTO personal_inbox_captures(
              workspace_id, id, channel_id, source_message_id, source_thread_id,
              source_row_version, captured_at, processing_generation, disposition,
              row_version, local_body, local_attachments_json, is_pending_local, deleted, raw)
            VALUES(?,?,?,?,?,1,?,1,'active',0,?,?,1,0,'{}')
            """).run([
                .text(workspaceId), .text(captureId), .text(channelId),
                .text(messageId), .text(threadId), .text(stamp),
                .text(body), .text(attachmentsJson),
            ])
            try db.prepare("""
            INSERT INTO personal_inbox_outbox(
              workspace_id, id, kind, capture_item_id, processing_generation, operation_id,
              payload_json, state, created_at, updated_at)
            VALUES(?,?,'capture',?,1,?,?,'queued',?,?)
            """).run([
                .text(workspaceId), .text(operationId), .text(captureId),
                .text(operationId), .text(payloadJson), .text(stamp), .text(stamp),
            ])
        }
        await emit([ChangeKey(.personalInbox, workspaceId)])
    }

    /// Durably fences a human selection locally before submission.
    /// Returns false if a selection or active outbox already exists for `(captureItemId, processingGeneration)`.
    public func enqueuePersonalInboxSelection(
        workspaceId: String,
        captureItemId: String,
        processingGeneration: Int64,
        operationId: String,
        payloadJson: String,
        now: String? = nil
    ) async throws -> Bool {
        let stamp = now ?? personalInboxNowISO()
        let inserted: Bool = try db.transaction {
            let sel = try db.prepare(
                "SELECT id FROM personal_inbox_selections WHERE workspace_id=? AND capture_item_id=? AND processing_generation=? AND deleted=0 LIMIT 1"
            )
            try sel.bind([.text(workspaceId), .text(captureItemId), .int(processingGeneration)])
            if try sel.step() { return false }

            let out = try db.prepare(
                "SELECT id FROM personal_inbox_outbox WHERE workspace_id=? AND kind='selection' AND capture_item_id=? AND processing_generation=? AND state IN ('queued','submitting','uncertain') LIMIT 1"
            )
            try out.bind([.text(workspaceId), .text(captureItemId), .int(processingGeneration)])
            if try out.step() { return false }

            try db.prepare("""
            INSERT OR IGNORE INTO personal_inbox_outbox(
              workspace_id, id, kind, capture_item_id, processing_generation, operation_id,
              payload_json, state, created_at, updated_at)
            VALUES(?,?,'selection',?,?,?,?,'queued',?,?)
            """).run([
                .text(workspaceId), .text(operationId), .text(captureItemId),
                .int(processingGeneration), .text(operationId), .text(payloadJson),
                .text(stamp), .text(stamp),
            ])
            return db.changes > 0
        }
        if inserted {
            await emit([ChangeKey(.personalInbox, workspaceId)])
        }
        return inserted
    }

    /// Durably records one owner request to prepare `(captureItemId, processingGeneration)` again after its preparation
    /// failed or expired. Returns false, recording nothing, when the capture is pending locally or not active, still has a
    /// local capture or selection operation (those are reconciled with their own operation, never re-prepared), has a
    /// selection for the generation, or a re-preparation for it is already recorded.
    public func enqueuePersonalInboxRetry(
        workspaceId: String,
        captureItemId: String,
        processingGeneration: Int64,
        operationId: String,
        payloadJson: String,
        now: String? = nil
    ) async throws -> Bool {
        let stamp = now ?? personalInboxNowISO()
        let inserted: Bool = try db.transaction {
            let local = try db.prepare("SELECT id FROM personal_inbox_captures WHERE workspace_id=? AND id=? AND (is_pending_local=1 OR disposition<>'active')")
            try local.bind([.text(workspaceId), .text(captureItemId)])
            if try local.step() { return false }
            let blocking = try db.prepare("""
            SELECT id FROM personal_inbox_outbox WHERE workspace_id=? AND capture_item_id=? AND (
              (kind IN ('capture','selection') AND state IN ('queued','submitting','uncertain','failed')) OR
              (kind='retry' AND processing_generation=? AND state IN ('queued','submitting','uncertain')))
            """)
            try blocking.bind([.text(workspaceId), .text(captureItemId), .int(processingGeneration)])
            if try blocking.step() { return false }
            let selected = try db.prepare("SELECT id FROM personal_inbox_selections WHERE workspace_id=? AND capture_item_id=? AND processing_generation=? AND deleted=0")
            try selected.bind([.text(workspaceId), .text(captureItemId), .int(processingGeneration)])
            if try selected.step() { return false }
            try db.prepare("""
            INSERT OR IGNORE INTO personal_inbox_outbox(
              workspace_id, id, kind, capture_item_id, processing_generation, operation_id,
              payload_json, state, created_at, updated_at)
            VALUES(?,?,'retry',?,?,?,?,'queued',?,?)
            """).run([.text(workspaceId), .text(operationId), .text(captureItemId), .int(processingGeneration),
                      .text(operationId), .text(payloadJson), .text(stamp), .text(stamp)])
            return db.changes > 0
        }
        if inserted { await emit([ChangeKey(.personalInbox, workspaceId)]) }
        return inserted
    }

    public func updatePersonalInboxOutboxState(
        workspaceId: String,
        operationId: String,
        state: String,
        errorCode: String? = nil,
        errorMessage: String? = nil
    ) async throws {
        let stamp = personalInboxNowISO()
        try db.transaction {
            try db.prepare(
                "UPDATE personal_inbox_outbox SET state=?, error_code=?, error_message=?, updated_at=? WHERE workspace_id=? AND operation_id=?"
            ).run([
                .text(state), errorCode.sql, errorMessage.sql,
                .text(stamp), .text(workspaceId), .text(operationId),
            ])
        }
        await emit([ChangeKey(.personalInbox, workspaceId)])
    }

    /// Updates the local fallback display body for a capture whose canonical message row arrived via targeted Inbox sync.
    public func upsertPersonalInboxSourceMessage(workspaceId: String, messageId: String, body: String) async throws {
        let changed: Int = try db.transaction {
            try db.prepare(
                "UPDATE personal_inbox_captures SET local_body=? WHERE workspace_id=? AND source_message_id=? AND (local_body IS NULL OR local_body != ?)"
            ).run([.text(body), .text(workspaceId), .text(messageId), .text(body)])
            return db.changes
        }
        if changed > 0 {
            await emit([ChangeKey(.personalInbox, workspaceId)])
        }
    }

    public func completePersonalInboxOutbox(workspaceId: String, operationId: String) async throws {
        try db.transaction {
            try db.prepare("DELETE FROM personal_inbox_outbox WHERE workspace_id=? AND operation_id=?")
                .run([.text(workspaceId), .text(operationId)])
        }
        await emit([ChangeKey(.personalInbox, workspaceId)])
    }

    /// On relaunch/reconnect, convert interrupted in-flight submissions to `uncertain` so frozen IDs reconcile before any retry.
    public func resetInterruptedPersonalInboxOutbox() async throws {
        let stamp = personalInboxNowISO()
        let workspaces: [String] = try db.transaction {
            let q = try db.prepare("SELECT DISTINCT workspace_id FROM personal_inbox_outbox WHERE state='submitting'")
            var ids: [String] = []
            while try q.step() { if let w = q.text(0) { ids.append(w) } }
            if !ids.isEmpty {
                try db.prepare("UPDATE personal_inbox_outbox SET state='uncertain', updated_at=? WHERE state='submitting'")
                    .run([.text(stamp)])
            }
            return ids
        }
        if !workspaces.isEmpty {
            await emit(Set(workspaces.map { ChangeKey(.personalInbox, $0) }))
        }
    }
}

extension StoreReader {
    /// Only the viewer's canonical binding in its canonical channel.
    public func personalInboxBinding(_ keys: PersonalInboxKeys) throws -> PersonalInboxBinding? {
        try loadBinding(keys)
    }

    public func pendingPersonalInboxOutbox(workspaceId: String) throws -> [PersonalInboxOutboxItem] {
        try retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: false, captureItemId: nil)
    }

    public func retryablePersonalInboxOutbox(
        workspaceId: String,
        includeFailed: Bool = false,
        captureItemId: String? = nil
    ) throws -> [PersonalInboxOutboxItem] {
        let statesSql = includeFailed ? "('queued','submitting','uncertain','failed')" : "('queued','submitting','uncertain')"
        let sql: String
        var bindings: [SQLValue] = [.text(workspaceId)]
        if let captureItemId {
            sql = """
            SELECT id, workspace_id, kind, capture_item_id, processing_generation, operation_id,
                   payload_json, state, error_code, error_message, created_at, updated_at
            FROM personal_inbox_outbox
            WHERE workspace_id=? AND capture_item_id=? AND state IN \(statesSql)
            ORDER BY created_at ASC, id ASC
            """
            bindings.append(.text(captureItemId))
        } else {
            sql = """
            SELECT id, workspace_id, kind, capture_item_id, processing_generation, operation_id,
                   payload_json, state, error_code, error_message, created_at, updated_at
            FROM personal_inbox_outbox
            WHERE workspace_id=? AND state IN \(statesSql)
            ORDER BY created_at ASC, id ASC
            """
        }
        let s = try db.prepare(sql)
        try s.bind(bindings)
        var items: [PersonalInboxOutboxItem] = []
        while try s.step() {
            items.append(PersonalInboxOutboxItem(
                id: s.text(0) ?? "",
                workspaceId: s.text(1) ?? "",
                kind: s.text(2) ?? "",
                captureItemId: s.text(3) ?? "",
                processingGeneration: s.int(4),
                operationId: s.text(5) ?? "",
                payloadJson: s.text(6) ?? "{}",
                state: s.text(7) ?? "queued",
                errorCode: s.text(8),
                errorMessage: s.text(9),
                createdAt: s.text(10) ?? "",
                updatedAt: s.text(11) ?? ""
            ))
        }
        return items
    }

    /// The latest server authority directory merged over `members`; the authority snapshot wins on conflict.
    public func personalInboxDirectory(workspaceId: String, members: [String: String] = [:]) throws -> [String: String] {
        guard let saved = try state(PersonalInboxDirectory.key(workspaceId)), let fields = try? CoreJSON.parse(Data(saved.utf8)).fields else { return members }
        var merged = members
        for (actor, npub) in fields { if let npub = npub.text { merged[actor] = npub } }
        return merged
    }

    public func personalInboxActiveCards(
        _ keys: PersonalInboxKeys,
        memberNpubsByActorId: [String: String],
        now: Date = Date()
    ) throws -> [PersonalInboxCard] {
        let directory = try personalInboxDirectory(workspaceId: keys.workspaceId, members: memberNpubsByActorId)
        let cards = try loadCards(keys, disposition: "active", memberNpubsByActorId: directory, now: now)
        return PersonalInboxProtocol.sortActiveCardsFIFO(cards)
    }

    public func personalInboxProcessedCards(
        _ keys: PersonalInboxKeys,
        memberNpubsByActorId: [String: String],
        queryText: String = "",
        now: Date = Date()
    ) throws -> [PersonalInboxCard] {
        let directory = try personalInboxDirectory(workspaceId: keys.workspaceId, members: memberNpubsByActorId)
        let all = try loadCards(keys, disposition: "processed", memberNpubsByActorId: directory, now: now)
            .sorted { a, b in
                let ta = a.capture.processedAt ?? a.capture.capturedAt
                let tb = b.capture.processedAt ?? b.capture.capturedAt
                if ta != tb { return ta > tb }
                return a.capture.id > b.capture.id
            }
        let needle = queryText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return all }
        return all.filter { card in
            card.sourceBody.lowercased().contains(needle) ||
                (card.proposal?.interpretation.lowercased().contains(needle) == true) ||
                (card.selection?.selectedOutgoingBody?.lowercased().contains(needle) == true) ||
                (card.handoff?.destinationLabel.lowercased().contains(needle) == true) ||
                (card.selection?.optionKey.lowercased().contains(needle) == true)
        }
    }

    public func memberNpubsByActorId(workspaceId: String) throws -> [String: String] {
        let s = try db.prepare("SELECT actor_id, npub FROM members WHERE workspace_id = ?")
        try s.bind([.text(workspaceId)])
        var map: [String: String] = [:]
        while try s.step() {
            if let actorId = s.text(0), let npub = s.text(1), !actorId.isEmpty {
                map[actorId] = npub
            }
        }
        return map
    }

    private func loadBinding(_ keys: PersonalInboxKeys) throws -> PersonalInboxBinding? {
        let s = try db.prepare("""
        SELECT id, workspace_id, channel_id, owner_actor_id, owner_npub, inbox_scope_id,
               assigned_cos_actor_id, assigned_cos_npub, assigned_cos_display_name,
               assignment_revision, runtime_kind, skill_version, contract_version,
               provisioning_state, row_version
        FROM personal_inbox_bindings
        WHERE workspace_id=? AND id=? AND channel_id=? AND deleted=0
        """)
        try s.bind([.text(keys.workspaceId), .text(keys.bindingId), .text(keys.channelId)])
        guard try s.step() else { return nil }
        return PersonalInboxBinding(
            id: s.text(0) ?? "",
            workspaceId: s.text(1) ?? "",
            channelId: s.text(2) ?? "",
            ownerActorId: s.text(3) ?? "",
            ownerNpub: s.text(4) ?? "",
            inboxScopeId: s.text(5),
            assignedCosActorId: s.text(6),
            assignedCosNpub: s.text(7),
            assignedCosDisplayName: s.text(8),
            assignmentRevision: s.int(9),
            runtimeKind: s.text(10),
            skillVersion: s.text(11) ?? personalInboxSkillVersion,
            contractVersion: Int(s.int(12)),
            provisioningState: s.text(13) ?? "active",
            rowVersion: s.int(14)
        )
    }

    private func loadOptionsForProposal(workspaceId: String, proposalId: String) throws -> [PersonalInboxOption] {
        let s = try db.prepare("""
        SELECT id, proposal_id, option_key, presentation_order, is_recommendation, is_chat_handoff,
               label, rationale, action_kind, payload_version, destination_scope_id,
               destination_channel_id, destination_thread_id, destination_label, prepared_body,
               prepared_mentions_json, action_payload_json, referenced_sources_json, preconditions_json
        FROM personal_inbox_options
        WHERE workspace_id=? AND proposal_id=? AND deleted=0
        ORDER BY presentation_order ASC
        """)
        try s.bind([.text(workspaceId), .text(proposalId)])
        var options: [PersonalInboxOption] = []
        while try s.step() {
            options.append(PersonalInboxOption(
                id: s.text(0) ?? "",
                proposalId: s.text(1) ?? "",
                optionKey: s.text(2) ?? "",
                presentationOrder: Int(s.int(3)),
                isRecommendation: s.int(4) != 0,
                isChatHandoff: s.int(5) != 0,
                label: s.text(6) ?? "",
                rationale: s.text(7),
                actionKind: s.text(8) ?? "",
                payloadVersion: Int(s.int(9)),
                destinationScopeId: s.text(10),
                destinationChannelId: s.text(11),
                destinationThreadId: s.text(12),
                destinationLabel: s.text(13) ?? "",
                preparedBody: s.text(14) ?? "",
                preparedMentions: PersonalInboxProtocol.parseMentionsJSON(s.text(15) ?? "[]"),
                actionPayloadJson: s.text(16) ?? "{}",
                referencedSourcesJson: s.text(17) ?? "[]",
                preconditionsJson: s.text(18) ?? "{}"
            ))
        }
        return options
    }

    private func loadCards(
        _ keys: PersonalInboxKeys,
        disposition: String,
        memberNpubsByActorId: [String: String],
        now: Date
    ) throws -> [PersonalInboxCard] {
        let workspaceId = keys.workspaceId
        let binding = try loadBinding(keys)
        let capQuery = try db.prepare("""
        SELECT id, workspace_id, channel_id, source_message_id, source_thread_id,
               source_row_version, captured_at, processing_generation, disposition,
               active_proposal_id, active_selection_id, active_handoff_id, processed_at,
               row_version, local_body, local_attachments_json, is_pending_local
        FROM personal_inbox_captures
        WHERE workspace_id=? AND channel_id=? AND (disposition=? OR (?='processed' AND disposition='archived')) AND deleted=0
        ORDER BY captured_at ASC, id ASC
        """)
        // Processed history also keeps archived captures: archiving is a decision, not deletion.
        try capQuery.bind([.text(workspaceId), .text(keys.channelId), .text(disposition), .text(disposition)])
        var captures: [PersonalInboxCapture] = []
        while try capQuery.step() {
            captures.append(PersonalInboxCapture(
                id: capQuery.text(0) ?? "",
                workspaceId: capQuery.text(1) ?? "",
                channelId: capQuery.text(2) ?? "",
                sourceMessageId: capQuery.text(3) ?? "",
                sourceThreadId: capQuery.text(4) ?? "",
                sourceRowVersion: capQuery.int(5),
                capturedAt: capQuery.text(6) ?? "",
                processingGeneration: capQuery.int(7),
                disposition: capQuery.text(8) ?? "active",
                activeProposalId: capQuery.text(9),
                activeSelectionId: capQuery.text(10),
                activeHandoffId: capQuery.text(11),
                processedAt: capQuery.text(12),
                rowVersion: capQuery.int(13),
                localBody: capQuery.text(14),
                localAttachmentsJson: capQuery.text(15) ?? "[]",
                isPendingLocal: capQuery.int(16) != 0
            ))
        }

        var cards: [PersonalInboxCard] = []
        cards.reserveCapacity(captures.count)
        for cap in captures {
            let msgStmt = try db.prepare("SELECT body FROM messages WHERE workspace_id=? AND id=? AND deleted=0 LIMIT 1")
            try msgStmt.bind([.text(workspaceId), .text(cap.sourceMessageId)])
            let canonicalBody = try msgStmt.step() ? msgStmt.text(0) : nil
            let rawBody = canonicalBody ?? cap.localBody ?? ""
            let displayBody = PersonalInboxProtocol.displayCaptureBody(rawBody, cosNpub: binding?.assignedCosNpub)

            let attachments: [String]
            if let parsed = try? CoreJSON.parse(Data(cap.localAttachmentsJson.utf8)), let arr = parsed.values {
                attachments = arr.compactMap { el in
                    el["filename"]?.text ?? el["kind"]?.text ?? el.text
                }
            } else {
                attachments = []
            }

            let outboxStmt = try db.prepare("""
            SELECT state, error_message FROM personal_inbox_outbox
            WHERE workspace_id=? AND kind='selection' AND capture_item_id=? AND processing_generation=?
            ORDER BY updated_at DESC LIMIT 1
            """)
            try outboxStmt.bind([.text(workspaceId), .text(cap.id), .int(cap.processingGeneration)])
            let selectionOutbox: (state: String, error: String?)? = try outboxStmt.step()
                ? (outboxStmt.text(0) ?? "", outboxStmt.text(1))
                : nil

            let prepStmt = try db.prepare("""
            SELECT id, workspace_id, capture_item_id, processing_generation, source_row_version,
                   assignment_revision, created_by_actor_id, assigned_producer_actor_id, assigned_producer_npub,
                   runtime_kind, status, attempt_operation_id, lease_expires_at, proposal_id,
                   error_code, error_message, coverage_json, row_version
            FROM personal_inbox_preparations
            WHERE workspace_id=? AND capture_item_id=? AND processing_generation=? AND deleted=0
            ORDER BY row_version DESC
            """)
            try prepStmt.bind([.text(workspaceId), .text(cap.id), .int(cap.processingGeneration)])
            var prep: PersonalInboxPreparation?
            while try prepStmt.step() {
                let candidate = PersonalInboxPreparation(
                    id: prepStmt.text(0) ?? "",
                    workspaceId: prepStmt.text(1) ?? "",
                    captureItemId: prepStmt.text(2) ?? "",
                    processingGeneration: prepStmt.int(3),
                    sourceRowVersion: prepStmt.int(4),
                    assignmentRevision: prepStmt.int(5),
                    createdByActorId: prepStmt.text(6) ?? "",
                    assignedProducerActorId: prepStmt.text(7) ?? "",
                    assignedProducerNpub: prepStmt.text(8) ?? "",
                    runtimeKind: prepStmt.text(9) ?? "autopilot",
                    status: prepStmt.text(10) ?? "claimed",
                    attemptOperationId: prepStmt.text(11) ?? "",
                    leaseExpiresAt: prepStmt.text(12) ?? "",
                    proposalId: prepStmt.text(13),
                    errorCode: prepStmt.text(14),
                    errorMessage: prepStmt.text(15),
                    coverageJson: prepStmt.text(16) ?? "{}",
                    rowVersion: prepStmt.int(17)
                )
                if let assignedActorId = binding?.assignedCosActorId,
                   candidate.createdByActorId == assignedActorId,
                   candidate.assignmentRevision == binding?.assignmentRevision {
                    prep = candidate
                    break
                }
            }

            let propStmt = try db.prepare("""
            SELECT id, workspace_id, capture_item_id, processing_generation, source_message_id,
                   source_row_version, assignment_revision, created_by_actor_id, preparing_actor_npub,
                   contract_version, skill_version, interpretation, commentary_message_id,
                   topics_evidence_json, coverage_gaps_json, content_sha256
            FROM personal_inbox_proposals
            WHERE workspace_id=? AND capture_item_id=? AND processing_generation=? AND deleted=0
            """)
            try propStmt.bind([.text(workspaceId), .text(cap.id), .int(cap.processingGeneration)])
            var candidateProposals: [PersonalInboxProposal] = []
            while try propStmt.step() {
                let pid = propStmt.text(0) ?? ""
                let options = try loadOptionsForProposal(workspaceId: workspaceId, proposalId: pid)
                candidateProposals.append(PersonalInboxProposal(
                    id: pid,
                    workspaceId: propStmt.text(1) ?? "",
                    captureItemId: propStmt.text(2) ?? "",
                    processingGeneration: propStmt.int(3),
                    sourceMessageId: propStmt.text(4) ?? "",
                    sourceRowVersion: propStmt.int(5),
                    assignmentRevision: propStmt.int(6),
                    createdByActorId: propStmt.text(7) ?? "",
                    preparingActorNpub: propStmt.text(8) ?? "",
                    contractVersion: Int(propStmt.int(9)),
                    skillVersion: propStmt.text(10) ?? personalInboxSkillVersion,
                    interpretation: propStmt.text(11) ?? "",
                    commentaryMessageId: propStmt.text(12),
                    topicsEvidenceJson: propStmt.text(13) ?? "[]",
                    coverageGapsJson: propStmt.text(14) ?? "[]",
                    contentSha256: propStmt.text(15) ?? "",
                    options: options
                ))
            }

            let trustedProposal: PersonalInboxProposal?
            if disposition == "processed" {
                if let target = cap.activeProposalId, let match = candidateProposals.first(where: { $0.id == target }) {
                    trustedProposal = match
                } else {
                    trustedProposal = candidateProposals.first
                }
            } else {
                let preferred = prep?.proposalId.flatMap { target in candidateProposals.first { $0.id == target } }
                let ordered = (preferred.map { [$0] } ?? []) + candidateProposals.filter { $0.id != preferred?.id }
                trustedProposal = ordered.first {
                    PersonalInboxProtocol.isTrustedProposal($0, binding: binding, capture: cap, memberNpubsByActorId: memberNpubsByActorId)
                }
            }

            let selStmt = try db.prepare("""
            SELECT id, workspace_id, capture_item_id, processing_generation, proposal_id,
                   proposal_content_sha256, option_id, option_key, selection_kind, operation_id,
                   destination_channel_id, destination_thread_id, destination_message_id,
                   selected_outgoing_body, selected_mentions_json, signed_instruction_event_json,
                   outgoing_body_sha256, signed_event_id, selected_at
            FROM personal_inbox_selections
            WHERE workspace_id=? AND capture_item_id=? AND processing_generation=? AND deleted=0 LIMIT 1
            """)
            try selStmt.bind([.text(workspaceId), .text(cap.id), .int(cap.processingGeneration)])
            let selection: PersonalInboxSelection? = try selStmt.step() ? PersonalInboxSelection(
                id: selStmt.text(0) ?? "",
                workspaceId: selStmt.text(1) ?? "",
                captureItemId: selStmt.text(2) ?? "",
                processingGeneration: selStmt.int(3),
                proposalId: selStmt.text(4),
                proposalContentSha256: selStmt.text(5),
                optionId: selStmt.text(6),
                optionKey: selStmt.text(7) ?? "",
                selectionKind: selStmt.text(8) ?? "proposal_option",
                operationId: selStmt.text(9) ?? "",
                destinationChannelId: selStmt.text(10),
                destinationThreadId: selStmt.text(11),
                destinationMessageId: selStmt.text(12),
                selectedOutgoingBody: selStmt.text(13),
                selectedMentionsJson: selStmt.text(14) ?? "[]",
                signedInstructionEventJson: selStmt.text(15),
                outgoingBodySha256: selStmt.text(16),
                signedEventId: selStmt.text(17),
                selectedAt: selStmt.text(18) ?? ""
            ) : nil

            let handoffStmt = try db.prepare("""
            SELECT id, workspace_id, capture_item_id, selection_id, operation_id, action_kind,
                   status, destination_scope_id, destination_channel_id, destination_thread_id,
                   destination_message_id, destination_record_type, destination_record_id,
                   destination_label, signed_event_id, error_code, error_message, completed_at, row_version
            FROM personal_inbox_handoffs
            WHERE workspace_id=? AND capture_item_id=? AND deleted=0
            ORDER BY row_version DESC LIMIT 1
            """)
            try handoffStmt.bind([.text(workspaceId), .text(cap.id)])
            let handoff: PersonalInboxHandoff? = try handoffStmt.step() ? PersonalInboxHandoff(
                id: handoffStmt.text(0) ?? "",
                workspaceId: handoffStmt.text(1) ?? "",
                captureItemId: handoffStmt.text(2) ?? "",
                selectionId: handoffStmt.text(3) ?? "",
                operationId: handoffStmt.text(4) ?? "",
                actionKind: handoffStmt.text(5) ?? "",
                status: handoffStmt.text(6) ?? "pending",
                destinationScopeId: handoffStmt.text(7),
                destinationChannelId: handoffStmt.text(8),
                destinationThreadId: handoffStmt.text(9),
                destinationMessageId: handoffStmt.text(10),
                destinationRecordType: handoffStmt.text(11),
                destinationRecordId: handoffStmt.text(12),
                destinationLabel: handoffStmt.text(13) ?? "",
                signedEventId: handoffStmt.text(14),
                errorCode: handoffStmt.text(15),
                errorMessage: handoffStmt.text(16),
                completedAt: handoffStmt.text(17),
                rowVersion: handoffStmt.int(18)
            ) : nil

            let displayState: PreparationDisplayState
            if let so = selectionOutbox, ["queued", "submitting", "uncertain"].contains(so.state) {
                displayState = .submitting
            } else if let so = selectionOutbox, so.state == "failed" {
                displayState = .failed
            } else if trustedProposal != nil {
                displayState = .ready
            } else if binding == nil || binding?.assignedCosActorId == nil {
                displayState = .unassigned
            } else if let prep {
                switch prep.status {
                case "failed": displayState = .failed
                case "expired": displayState = .expired
                case "claimed", "preparing":
                    if let lease = personalInboxParseISO(prep.leaseExpiresAt), lease < now {
                        displayState = .expired
                    } else {
                        displayState = .preparing
                    }
                default:
                    displayState = .awaiting
                }
            } else {
                displayState = .awaiting
            }

            let errorText = selectionOutbox?.error ?? prep?.errorMessage
            let gaps: [String]
            if let rawGaps = trustedProposal?.coverageGapsJson,
               let parsed = try? CoreJSON.parse(Data(rawGaps.utf8)),
               let arr = parsed.values {
                gaps = arr.compactMap { el in
                    el["reason"]?.text ?? el["kind"]?.text ?? el.text
                }
            } else {
                gaps = []
            }

            cards.append(PersonalInboxCard(
                capture: cap,
                sourceBody: displayBody,
                attachmentsSummary: attachments,
                preparationState: displayState,
                preparationError: errorText,
                proposal: trustedProposal,
                selection: selection,
                handoff: handoff,
                isPendingOffline: cap.isPendingLocal,
                coverageGaps: gaps
            ))
        }
        return cards
    }
}
