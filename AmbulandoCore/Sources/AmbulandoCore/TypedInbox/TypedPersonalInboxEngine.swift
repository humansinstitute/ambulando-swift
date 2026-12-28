import Foundation

/// Personal Inbox for a typed workspace: the private Inbox channel and its grants (`TypedInboxSpace`), the Inbox tables as typed
/// App Data (`TypedInboxTables`) and ordinary typed messages. Same local store, same outbox and same cards as the core engine.
///
/// A selection is claimed before it has any effect: one atomic batch inserts the immutable selection (unique per capture and
/// generation) and a pending handoff; only then is the destination message sent (idempotent by the operation id, re-using the
/// signature stored in the claim), and a second batch confirms the handoff and processes the capture. Every step replays safely
/// from the same operation id, so a crash or a lost reply at any boundary resumes forward rather than duplicating.
public final class TypedPersonalInboxEngine: PersonalInboxEngine, @unchecked Sendable {
    public let boundary: WorkspaceBoundary
    public let store: LocalStore
    let space: TypedInboxSpace
    let installation: TypedInboxInstallation
    let messages: TypedInboxMessages
    let members: @Sendable () async throws -> [MemberRecord]
    let signer: EventSigner
    let boundaryCheck: @Sendable () async throws -> Void
    let bindingId: String
    /// The local store keys the Inbox by a stable per-owner channel id so queued captures survive before the real channel is known
    /// and the screen is identical for core and typed workspaces. Rows from Tower name the real channel; they are re-keyed on the way in.
    let localChannelId: String
    let state = ChannelState()
    let gate = DrainGate()

    public var keys: PersonalInboxKeys { get throws { try PersonalInboxKeys(boundary: boundary) } }

    actor ChannelState {
        var realChannelId: String?
        func set(_ id: String?) { realChannelId = id }
    }

    /// Serialises passes of one engine; an overlapping pass waits for the running one instead of racing it.
    actor DrainGate {
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func enter() async {
            if !busy { busy = true; return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func leave() {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
    }

    public init(boundary: WorkspaceBoundary, space: TypedInboxSpace, installation: TypedInboxInstallation, messages: TypedInboxMessages,
                members: @escaping @Sendable () async throws -> [MemberRecord], signer: EventSigner, store: LocalStore,
                boundaryCheck: @escaping @Sendable () async throws -> Void = {}) throws {
        self.boundary = boundary; self.space = space; self.installation = installation; self.messages = messages
        self.members = members; self.signer = signer; self.store = store; self.boundaryCheck = boundaryCheck
        let keys = try PersonalInboxKeys(boundary: boundary)
        bindingId = keys.bindingId; localChannelId = keys.channelId
    }

    public func requireBoundary() async throws { try await boundaryCheck() }

    // MARK: Helpers

    private func stable(_ kind: String, _ key: String) -> String { PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: kind, key: key) }

    private func nowISO() -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    private func channelStateKey() -> String { "personal-inbox:typed-channel:\(boundary.workspaceId):\(boundary.signerNpub)" }

    private func opt(_ value: String?) -> CoreJSON { value.map(CoreJSON.string) ?? .null }
    private func int64(_ value: CoreJSON?) -> Int64? { PersonalInboxProtocol.flexibleInt64(value) }
    private func version(_ row: CoreJSON) -> String { int64(row["row_version"]).map(String.init) ?? "1" }
    private func http(_ status: Int, _ code: String?) -> FreshCoreError { FreshCoreError(code ?? "http_\(status)", status: status) }

    /// Tables for the remembered approved profile; nil while the Inbox update has not been approved on this workspace.
    private func approvedTables() async -> TypedInboxTables? { await installation.tables() }

    private func requireTables() async throws -> TypedInboxTables {
        guard let tables = await approvedTables() else {
            throw PersonalInboxValidationError("typed_inbox_not_approved", message: PersonalInboxAvailability.typedNeedsApprovalNotice)
        }
        return tables
    }

    private func readyChannel(_ cosNpub: String?) async throws -> ChannelRecord {
        switch try await space.ensure(cosNpub: cosNpub) {
        case .ready(let channel, _): return channel
        case .unsafe(let reason): throw PersonalInboxValidationError("inbox_channel_unexpected_grants", message: reason)
        case .needsProvision: throw PersonalInboxValidationError("inbox_channel_unverified")
        }
    }

    private func project(_ rows: [TypedRow]) async throws {
        for r in rows { try await project(r.row, r.table) }
    }

    private func project(_ row: CoreJSON, _ table: String) async throws {
        var row = row
        if let real = await state.realChannelId, row["container_id"]?.text == real, var fields = row.fields {
            fields["container_id"] = .string(localChannelId); row = .object(fields)
        }
        try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: table, row: row)
    }

    /// The viewer's verified private channel; never creates or repairs one (provisioning does that first).
    private func verifiedChannel() async throws -> String {
        guard case .ready(let channel, _) = try await space.resolve() else { throw PersonalInboxValidationError("inbox_channel_unverified") }
        await state.set(channel.id)
        return channel.id
    }

    private func committed(_ write: TypedWrite) throws -> [TypedRow] {
        switch write {
        case .committed(let rows, _): return rows
        case .conflict(let code, _): throw http(409, code ?? "row_conflict")
        case .failed(let status, let code): throw http(status, code)
        }
    }

    // MARK: Provision

    private func bindingData(me: MemberRecord, scopeId: String, cos: MemberRecord?, name: String?, runtimeKind: String?, revision: Int64) -> [String: CoreJSON] {
        [
            "owner_actor_id": .string(me.actorId), "owner_npub": .string(boundary.signerNpub), "inbox_scope_id": .string(scopeId),
            "assigned_cos_actor_id": opt(cos?.actorId), "assigned_cos_npub": opt(cos?.npub), "assigned_cos_display_name": opt(name ?? cos?.npub),
            "assignment_revision": .string(String(revision)), "runtime_kind": cos != nil ? opt(runtimeKind) : .null,
            "contract_version": .integer(Int64(personalInboxContractVersion)), "skill_version": .string(personalInboxSkillVersion),
            "provisioning_state": .string(cos == nil ? "unassigned" : "active"),
        ]
    }

    @discardableResult
    public func ensureProvisioned(assignedCosNpub: String? = nil, assignedCosDisplayName: String? = nil, runtimeKind: String? = nil,
                                  reconcileUnassigned: Bool = false) async throws -> PersonalInboxBinding {
        let tables = try await requireTables()
        try await requireBoundary()
        let existing = try await tables.read("inbox_bindings", bindingId).flatMap { $0["deleted_at"]?.text == nil ? $0 : nil }
        let currentCos = existing?["assigned_cos_npub"]?.text
        // An absent assignment never unassigns on its own; only an explicit reconcile does.
        let wantedCos = assignedCosNpub ?? (reconcileUnassigned ? nil : currentCos)
        let channel = try await readyChannel(wantedCos)
        let directory = try await members()
        let mine = directory.filter { $0.npub == boundary.signerNpub }
        guard mine.count == 1, let me = mine.first else { throw FreshCoreError("fresh_actor_unavailable", status: 403) }
        var cos: MemberRecord?
        if let wantedCos {
            let agents = directory.filter { $0.npub == wantedCos && $0.kind == "agent" }
            guard agents.count == 1 else { throw FreshCoreError("fresh_cos_unavailable", status: 422) }
            cos = agents.first
        }
        await state.set(channel.id)
        if let existing {
            guard existing["container_id"]?.text == channel.id, existing["owner_npub"]?.text == boundary.signerNpub else {
                throw PersonalInboxValidationError("inbox_binding_foreign")
            }
            let revision = int64(existing["assignment_revision"]) ?? 0
            let desiredRuntime = runtimeKind ?? (currentCos == wantedCos ? existing["runtime_kind"]?.text : nil)
            let changed = existing["assigned_cos_npub"]?.text != cos?.npub || (cos != nil && existing["runtime_kind"]?.text != desiredRuntime)
            if changed {
                var data = bindingData(me: me, scopeId: channel.scopeId, cos: cos, name: assignedCosDisplayName, runtimeKind: desiredRuntime, revision: revision + 1)
                for key in ["owner_actor_id", "owner_npub", "inbox_scope_id", "contract_version", "skill_version"] { data[key] = nil }
                let written = try await tables.write(TypedRowOp("inbox_bindings", bindingId, "update", version(existing), .object(data)), mutationId: "inbox-assign:\(bindingId):\(revision + 1)")
                try await project(try committed(written))
            } else {
                try await project(existing, "inbox_bindings")
            }
        } else {
            let data = bindingData(me: me, scopeId: channel.scopeId, cos: cos, name: assignedCosDisplayName, runtimeKind: runtimeKind, revision: cos != nil ? 1 : 0)
            let written = try await tables.write(TypedRowOp("inbox_bindings", bindingId, "insert", "0", .object(data), container: channel.id), mutationId: "inbox-bind:\(bindingId)")
            try await project(try committed(written))
        }
        try await store.writer.setState(channelStateKey(), channel.id)
        guard let binding = try await store.reader.personalInboxBinding(try keys) else { throw TowerError.malformed("personal inbox binding missing after provision") }
        return binding
    }

    /// Typed Connect only records the runtime on the existing binding for the agent Settings assigned; it never picks an agent.
    @discardableResult
    public func assignChiefOfStaff(agentNpub: String?, displayName: String?, runtimeKind: String?) async throws -> PersonalInboxBinding {
        try await ensureProvisioned(assignedCosNpub: agentNpub, assignedCosDisplayName: displayName, runtimeKind: agentNpub != nil ? runtimeKind : nil,
                                    reconcileUnassigned: agentNpub == nil)
    }

    // MARK: Capture

    /// The capture is a typed chat message in the Inbox channel, then its `capture_items` row; both are idempotent by the operation id.
    /// A capture sent before a Chief of Staff is assigned keeps its exact body: a later assignment writes nothing.
    private func submitCapture(rawText: String, operationId: String, capturedAt: String, binding: PersonalInboxBinding?) async throws {
        let tables = try await requireTables()
        let channelId = try await verifiedChannel()
        let (body, mentions) = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: rawText, cosNpub: binding?.assignedCosNpub, cosDisplayName: binding?.assignedCosDisplayName)
        guard !body.isEmpty else { throw PersonalInboxValidationError("empty_capture_body") }
        let signature = try await sign(body: body, channelId: channelId, threadId: nil)
        let sent = try await messages.send(channelId: channelId, body: body, threadId: nil, requestId: operationId, signature: signature,
                                           mentions: mentions.map(Self.mentionJSON))
        let captureId = stable("capture-item", operationId)
        let written = try await tables.write(TypedRowOp("capture_items", captureId, "insert", "0", .object([
            "source_message_id": .string(sent.messageId), "source_thread_id": .string(sent.threadId), "source_row_version": .string("1"),
            "captured_at": .string(capturedAt), "processing_generation": .string("1"), "disposition": .string("active"),
        ]), container: channelId), mutationId: "inbox-capture:\(operationId)")
        try await project(try committed(written))
        try await store.writer.upsertPersonalInboxSourceMessage(workspaceId: boundary.workspaceId, messageId: sent.messageId, body: body)
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
    }

    /// The mention list as text in the order Android writes it (`type`, `npub`, `label`), so both clients store the same bytes.
    static func mentionsText(_ mentions: [PersonalInboxMention]) -> String {
        "[" + mentions.map { "{\"type\":\(NostrSerialization.quote($0.type)),\"npub\":\(NostrSerialization.quote($0.npub)),\"label\":\(NostrSerialization.quote($0.label))}" }.joined(separator: ",") + "]"
    }

    static func mentionJSON(_ m: PersonalInboxMention) -> CoreJSON { .object(["type": .string(m.type), "npub": .string(m.npub), "label": .string(m.label)]) }

    /// The `message_signature` request object for one outgoing message, signed by the human (never by an agent).
    func sign(body: String, channelId: String, threadId: String?) async throws -> CoreJSON {
        try await requireBoundary()
        let signed = try await MessageInstructionSignature.sign(body: body, workspaceId: boundary.workspaceId, channelId: channelId, threadId: threadId, signer: signer)
        guard signed.signerNpub == boundary.signerNpub else { throw FreshCoreError("identity_changed") }
        return try CoreJSON.parse(JSONSerialization.data(withJSONObject: signed.requestObject, options: [.sortedKeys]))
    }

    // MARK: Selection

    private func liveBinding(tables: TypedInboxTables, channelId: String) async throws -> PersonalInboxBinding {
        guard let row = try await tables.read("inbox_bindings", bindingId), row["deleted_at"]?.text == nil, row["container_id"]?.text == channelId,
              row["owner_npub"]?.text == boundary.signerNpub, let owner = row["owner_actor_id"]?.text else { throw PersonalInboxValidationError("inbox_binding_invalid") }
        return PersonalInboxBinding(
            id: bindingId, workspaceId: boundary.workspaceId, channelId: channelId, ownerActorId: owner, ownerNpub: boundary.signerNpub,
            inboxScopeId: row["inbox_scope_id"]?.text, assignedCosActorId: row["assigned_cos_actor_id"]?.text, assignedCosNpub: row["assigned_cos_npub"]?.text,
            assignedCosDisplayName: row["assigned_cos_display_name"]?.text, assignmentRevision: int64(row["assignment_revision"]) ?? 0,
            runtimeKind: row["runtime_kind"]?.text, skillVersion: row["skill_version"]?.text ?? personalInboxSkillVersion,
            contractVersion: Int(int64(row["contract_version"]) ?? Int64(personalInboxContractVersion)), provisioningState: row["provisioning_state"]?.text ?? "active",
            rowVersion: int64(row["row_version"]) ?? 1)
    }

    private func readLiveProposal(tables: TypedInboxTables, channelId: String, proposalId: String, directory: [MemberRecord], binding: PersonalInboxBinding,
                                  capture: PersonalInboxCapture) async throws -> (PersonalInboxProposal, [PersonalInboxOption]) {
        guard let row = try await tables.read("capture_proposals", proposalId), row["deleted_at"]?.text == nil, row["container_id"]?.text == channelId else {
            throw PersonalInboxValidationError("proposal_unavailable")
        }
        let optionRows = try await tables.rows("proposal_options").filter { $0["proposal_id"]?.text == proposalId && $0["container_id"]?.text == channelId }
        guard !optionRows.isEmpty else { throw PersonalInboxValidationError("proposal_options_missing") }
        guard let creator = row["created_by_actor_id"]?.text else { throw PersonalInboxValidationError("proposal_creator_missing") }
        guard optionRows.allSatisfy({ $0["created_by_actor_id"]?.text == creator }) else { throw PersonalInboxValidationError("proposal_option_creator_mismatch") }
        var options: [PersonalInboxOption] = []
        for o in optionRows {
            guard let rawMentions = (try? CoreJSON.parse(Data((o["prepared_mentions_json"]?.text ?? "[]").utf8)))?.values else { throw PersonalInboxValidationError("invalid_proposal_mentions") }
            guard let prepared = o["prepared_body"]?.text else { throw PersonalInboxValidationError("invalid_prepared_body") }
            guard let id = o["id"]?.text else { throw PersonalInboxValidationError("invalid_option_id") }
            guard let key = o["option_key"]?.text else { throw PersonalInboxValidationError("invalid_option_key") }
            guard let order = int64(o["presentation_order"]) else { throw PersonalInboxValidationError("invalid_presentation_order") }
            guard let label = o["label"]?.text else { throw PersonalInboxValidationError("invalid_option_label") }
            guard let kind = o["action_kind"]?.text else { throw PersonalInboxValidationError("unsupported_action_kind") }
            options.append(PersonalInboxOption(
                id: id, proposalId: proposalId, optionKey: key, presentationOrder: Int(order), isRecommendation: o["is_recommendation"]?.flag == true,
                isChatHandoff: o["is_chat_handoff"]?.flag == true, label: label, rationale: o["rationale"]?.text, actionKind: kind,
                payloadVersion: Int(int64(o["payload_version"]) ?? 1), destinationScopeId: o["destination_scope_id"]?.text,
                destinationChannelId: o["destination_channel_id"]?.text, destinationThreadId: o["destination_thread_id"]?.text,
                destinationLabel: o["destination_label"]?.text ?? "", preparedBody: prepared,
                preparedMentions: try PersonalInboxProtocol.parseAndValidateMentions(body: prepared, raw: rawMentions),
                actionPayloadJson: o["action_payload_json"]?.text ?? "{}", referencedSourcesJson: o["referenced_sources_json"]?.text ?? "[]",
                preconditionsJson: o["preconditions_json"]?.text ?? "{}"))
        }
        options.sort { $0.presentationOrder < $1.presentationOrder }
        let proposal = PersonalInboxProposal(
            id: proposalId, workspaceId: boundary.workspaceId, captureItemId: row["capture_item_id"]?.text ?? "", processingGeneration: int64(row["processing_generation"]) ?? -1,
            sourceMessageId: row["source_message_id"]?.text ?? "", sourceRowVersion: int64(row["source_row_version"]) ?? -1, assignmentRevision: int64(row["assignment_revision"]) ?? -1,
            createdByActorId: creator, preparingActorNpub: row["preparing_actor_npub"]?.text ?? "", contractVersion: Int(int64(row["contract_version"]) ?? 0),
            skillVersion: row["skill_version"]?.text ?? "", interpretation: row["interpretation"]?.text ?? "", commentaryMessageId: row["commentary_message_id"]?.text,
            topicsEvidenceJson: row["topics_evidence_json"]?.text ?? "[]", coverageGapsJson: row["coverage_gaps_json"]?.text ?? "[]",
            contentSha256: row["content_sha256"]?.text ?? "", options: options)
        let npubs = Dictionary(directory.map { ($0.actorId, $0.npub) }, uniquingKeysWith: { a, _ in a })
        guard proposal.captureItemId == capture.id, proposal.sourceMessageId == capture.sourceMessageId,
              PersonalInboxProtocol.isTrustedProposal(proposal, binding: binding, capture: capture, memberNpubsByActorId: npubs) else {
            throw PersonalInboxValidationError("proposal_untrusted_or_stale")
        }
        return (proposal, options)
    }

    func executeOptionSelection(capture: PersonalInboxCapture, proposal: PersonalInboxProposal?, option: PersonalInboxOption, operationId: String) async throws {
        guard option.isSupportedPayload else {
            throw PersonalInboxValidationError(option.payloadVersion != 1 ? "unsupported_payload_version" : "unsupported_action_kind")
        }
        let tables = try await requireTables()
        let channelId = try await verifiedChannel()
        guard capture.channelId == localChannelId else { throw PersonalInboxValidationError("capture_channel_mismatch") }
        let directory = try await members()
        let selectionId = stable("selection", operationId), handoffId = stable("handoff", operationId)

        // A replay of the same operation resumes from the claim already recorded; nothing is re-signed or re-chosen.
        let claimed = try await tables.read("capture_selections", selectionId).flatMap { $0["operation_id"]?.text == operationId ? $0 : nil }
        var verifiedOption = option
        var requestSignature: CoreJSON?
        var destChannelId: String?, destThreadId: String?
        let nowIso = nowISO()
        let live = try await liveBinding(tables: tables, channelId: channelId)
        guard let liveCaptureRow = try await tables.read("capture_items", capture.id), liveCaptureRow["deleted_at"]?.text == nil,
              liveCaptureRow["container_id"]?.text == channelId else { throw http(409, "capture_unavailable") }

        if claimed == nil {
            guard liveCaptureRow["disposition"]?.text == "active", int64(liveCaptureRow["processing_generation"]) == capture.processingGeneration else {
                throw http(409, "capture_already_processed")
            }
            guard let sourceId = liveCaptureRow["source_message_id"]?.text else { throw PersonalInboxValidationError("capture_source_missing") }
            guard sourceId == capture.sourceMessageId else { throw PersonalInboxValidationError("capture_source_mismatch") }
            guard let sourceVersion = int64(liveCaptureRow["source_row_version"]) else { throw PersonalInboxValidationError("capture_source_version_missing") }
            guard let source = try await messages.message(channelId: channelId, messageId: sourceId) else { throw http(409, "capture_source_unavailable") }
            guard source.rowVersion == sourceVersion else { throw http(409, "capture_source_edited_stale") }
            let liveCapture = PersonalInboxCapture(
                id: capture.id, workspaceId: capture.workspaceId, channelId: capture.channelId, sourceMessageId: capture.sourceMessageId,
                sourceThreadId: capture.sourceThreadId, sourceRowVersion: sourceVersion, capturedAt: capture.capturedAt,
                processingGeneration: capture.processingGeneration, disposition: "active", activeProposalId: capture.activeProposalId,
                activeSelectionId: capture.activeSelectionId, activeHandoffId: capture.activeHandoffId, processedAt: nil,
                rowVersion: int64(liveCaptureRow["row_version"]) ?? capture.rowVersion)
            if let proposal {
                let (_, liveOptions) = try await readLiveProposal(tables: tables, channelId: channelId, proposalId: proposal.id, directory: directory, binding: live, capture: liveCapture)
                let matches = liveOptions.filter { $0.id == option.id && $0.optionKey == option.optionKey }
                guard matches.count == 1, let matched = matches.first else { throw PersonalInboxValidationError("proposal_option_not_found") }
                guard matched.isSupportedPayload, matched.actionKind == option.actionKind, matched.payloadVersion == option.payloadVersion,
                      matched.destinationChannelId == option.destinationChannelId, matched.destinationThreadId == option.destinationThreadId,
                      matched.preparedBody == option.preparedBody, matched.preparedMentions == option.preparedMentions else {
                    throw PersonalInboxValidationError("proposal_option_mismatch")
                }
                verifiedOption = matched
            } else {
                let directChat = option.actionKind == "send_cos_dm_thread" && option.optionKey == "chat_cos_dm" && option.isChatHandoff
                let archive = option.actionKind == "archive_capture" && option.optionKey == "archive_capture"
                guard directChat || archive else { throw PersonalInboxValidationError("proposal_required_for_option") }
                if directChat {
                    guard let cos = live.assignedCosNpub else { throw http(422, "inbox_cos_unassigned") }
                    guard !option.preparedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PersonalInboxValidationError("invalid_prepared_body") }
                    let parsed = try PersonalInboxProtocol.parseAndValidateMentions(body: option.preparedBody, raw: option.preparedMentions.map(Self.mentionJSON))
                    guard parsed.contains(where: { $0.type == "agent" && $0.npub == cos }) else { throw PersonalInboxValidationError("direct_chat_cos_mention_required") }
                }
            }
            switch verifiedOption.actionKind {
            case "archive_capture": destChannelId = nil
            case "send_cos_dm_thread":
                guard let cos = live.assignedCosNpub else { throw http(422, "inbox_cos_unassigned") }
                guard verifiedOption.preparedMentions.filter({ $0.type == "agent" }).map({ $0.npub }) == [cos] else { throw PersonalInboxValidationError("personal_chief_changed") }
                destChannelId = try await messages.chiefOfStaffChannel(cosNpub: cos)
            case "send_channel_message":
                guard let dest = verifiedOption.destinationChannelId else { throw PersonalInboxValidationError("destination_channel_required") }
                destChannelId = dest
            default: throw PersonalInboxValidationError("unsupported_action_kind")
            }
            destThreadId = destChannelId != nil ? verifiedOption.destinationThreadId : nil
            if let destChannelId { requestSignature = try await sign(body: verifiedOption.preparedBody, channelId: destChannelId, threadId: destThreadId) }
            let kind: String
            switch verifiedOption.actionKind { case "send_cos_dm_thread": kind = "chat_handoff"; case "archive_capture": kind = "archive"; default: kind = "proposal_option" }
            let signedEventId = requestSignature?["nostr_event"]?["id"]?.text
            let claim = try await tables.batch(mutationId: "inbox-claim:\(operationId)", [
                TypedRowOp("capture_selections", selectionId, "insert", "0", .object([
                    "capture_item_id": .string(liveCapture.id), "processing_generation": .string(String(liveCapture.processingGeneration)),
                    "proposal_id": opt(proposal?.id), "proposal_content_sha256": opt(proposal?.contentSha256),
                    "option_id": proposal != nil ? .string(verifiedOption.id) : .null, "option_key": .string(verifiedOption.optionKey),
                    "selection_kind": .string(kind), "operation_id": .string(operationId),
                    "destination_channel_id": opt(destChannelId), "destination_thread_id": opt(destThreadId),
                    "selected_outgoing_body": kind == "archive" ? .null : .string(verifiedOption.preparedBody),
                    "selected_mentions_json": .string(Self.mentionsText(verifiedOption.preparedMentions)),
                    "signed_instruction_event_json": try requestSignature.map { .string(String(decoding: try $0.canonicalData(), as: UTF8.self)) } ?? .null,
                    "outgoing_body_sha256": kind == "archive" ? .null : .string(SHA256Hex.of(verifiedOption.preparedBody)),
                    "signed_event_id": opt(signedEventId), "selected_at": .string(nowIso),
                ]), container: channelId),
                TypedRowOp("capture_handoffs", handoffId, "insert", "0", .object([
                    "capture_item_id": .string(liveCapture.id), "selection_id": .string(selectionId), "operation_id": .string(operationId),
                    "action_kind": .string(verifiedOption.actionKind), "status": .string("pending"),
                    "destination_scope_id": opt(verifiedOption.destinationScopeId), "destination_channel_id": opt(destChannelId),
                    "destination_thread_id": opt(destThreadId), "destination_label": .string(verifiedOption.destinationLabel), "signed_event_id": opt(signedEventId),
                ]), container: channelId),
            ])
            switch claim {
            case .committed(let rows, _): try await project(rows)
            case .conflict: throw http(409, "capture_already_processed")   // another operation already claimed this capture generation
            case .failed(let status, let code): throw http(status, code)
            }
        } else if let claimed {
            // Resume: the claim row holds the exact chosen body, destination and signature.
            destChannelId = claimed["destination_channel_id"]?.text; destThreadId = claimed["destination_thread_id"]?.text
            requestSignature = try claimed["signed_instruction_event_json"]?.text.map { try CoreJSON.parse(Data($0.utf8)) }
        }

        guard let handoff = try await tables.read("capture_handoffs", handoffId) else { throw http(409, "handoff_unavailable") }
        // Already finished (a lost answer to the finishing batch, or another device finished it): nothing more to send or write.
        if handoff["status"]?.text == "confirmed" {
            try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId); return
        }
        if handoff["status"]?.text == "failed" {
            throw PersonalInboxValidationError("selection_failed_previously", message: "This choice could not be delivered; the capture is being prepared again.")
        }
        var messageId: String?, finalThread = destThreadId
        if let destChannelId {
            let stored = try await tables.read("capture_selections", selectionId)
            let body = stored?["selected_outgoing_body"]?.text ?? verifiedOption.preparedBody
            guard let signature = requestSignature else { throw PersonalInboxValidationError("selection_signature_missing") }
            do {
                let sent = try await messages.send(channelId: destChannelId, body: body, threadId: destThreadId, requestId: operationId, signature: signature,
                                                   mentions: verifiedOption.preparedMentions.map(Self.mentionJSON))
                messageId = sent.messageId; finalThread = sent.threadId
            } catch {
                // A permanent refusal (not a transient one) must not leave the claim blocking the capture for ever: record the failed
                // handoff and start a new preparation generation, so the person can choose again from fresh options.
                if let status = Self.status(of: error), (400...499).contains(status), ![408, 425, 429].contains(status) {
                    try await failClaimedHandoff(tables: tables, handoff: handoff, captureId: capture.id, status: status, code: Self.code(of: error), operationId: operationId)
                }
                throw error
            }
        }
        guard let captureNow = try await tables.read("capture_items", capture.id) else { throw http(409, "capture_unavailable") }
        let finish = try await tables.batch(mutationId: "inbox-finish:\(operationId)", [
            TypedRowOp("capture_handoffs", handoffId, "update", version(handoff), .object([
                "status": .string("confirmed"), "destination_thread_id": opt(finalThread), "destination_message_id": opt(messageId),
                "destination_record_type": messageId != nil ? .string("message") : .null, "destination_record_id": opt(messageId), "completed_at": .string(nowIso),
            ])),
            TypedRowOp("capture_items", capture.id, "update", version(captureNow), .object([
                "disposition": .string(verifiedOption.actionKind == "archive_capture" ? "archived" : "processed"), "active_proposal_id": opt(proposal?.id),
                "active_selection_id": .string(selectionId), "active_handoff_id": .string(handoffId), "processed_at": .string(nowIso),
            ])),
        ])
        try await project(try committed(finish))
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
    }

    private func failClaimedHandoff(tables: TypedInboxTables, handoff: CoreJSON, captureId: String, status: Int, code: String?, operationId: String) async throws {
        guard let live = try await tables.read("capture_items", captureId), let generation = int64(live["processing_generation"]), let handoffId = handoff["id"]?.text else { return }
        let write = try await tables.batch(mutationId: "inbox-fail:\(operationId)", [
            TypedRowOp("capture_handoffs", handoffId, "update", version(handoff), .object([
                "status": .string("failed"), "error_code": .string(String((code ?? "http_\(status)").prefix(128))),
                "error_message": .string(String("Destination refused the message (HTTP \(status)).".prefix(1024))),
            ])),
            TypedRowOp("capture_items", captureId, "update", version(live), .object(["processing_generation": .string(String(generation + 1)), "active_proposal_id": .null])),
        ])
        if case .committed(let rows, _) = write { try await project(rows) }
    }

    // MARK: Retry

    func retryPreparation(captureItemId: String, fromGeneration: Int64, operationId: String) async throws {
        let tables = try await requireTables()
        let channelId = try await verifiedChannel()
        guard let bindingRow = try await tables.read("inbox_bindings", bindingId) else { throw PersonalInboxValidationError("inbox_binding_invalid") }
        guard let live = try await tables.read("capture_items", captureItemId), live["deleted_at"]?.text == nil, live["container_id"]?.text == channelId else {
            throw http(409, "capture_unavailable")
        }
        let generation = int64(live["processing_generation"]) ?? -1
        guard live["disposition"]?.text == "active", live["active_selection_id"]?.text == nil, live["active_handoff_id"]?.text == nil, generation == fromGeneration else {
            throw PersonalInboxValidationError("retry_not_needed")
        }
        let assignment = int64(bindingRow["assignment_revision"])
        let current = try await tables.rows("capture_preparations")
            .filter { $0["capture_item_id"]?.text == captureItemId && int64($0["processing_generation"]) == generation && int64($0["assignment_revision"]) == assignment }
            .max { (int64($0["row_version"]) ?? 0) < (int64($1["row_version"]) ?? 0) }
        let leaseExpired = current?["lease_expires_at"]?.text.flatMap(Self.parseInstant).map { $0 < Date() } == true
        let status = current?["status"]?.text
        let retryable = current != nil && (["failed", "expired"].contains(status ?? "") || (["claimed", "preparing"].contains(status ?? "") && leaseExpired))
        guard retryable else { throw PersonalInboxValidationError("retry_not_needed") }
        let written = try await tables.write(TypedRowOp("capture_items", captureItemId, "update", version(live),
            .object(["processing_generation": .string(String(generation + 1)), "active_proposal_id": .null])), mutationId: "inbox-retry:\(operationId)")
        try await project(try committed(written))
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
    }

    static func parseInstant(_ value: String) -> Date? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: value) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: value)
    }

    // MARK: Sync and drain

    @discardableResult
    public func syncInbox(assignedCosNpub: String? = nil, assignedCosDisplayName: String? = nil, runtimeKind: String? = nil,
                          provisionIfMissing: Bool = false, reconcileUnassigned: Bool = false) async throws -> PersonalInboxSyncResult {
        // Not approved here yet: nothing to read, nothing to write, and nothing queued is touched.
        guard let tables = await approvedTables() else { return PersonalInboxSyncResult(binding: try await store.reader.personalInboxBinding(try keys), captureCount: 0, proposalCount: 0) }
        let channelId: String
        if provisionIfMissing || assignedCosNpub != nil || reconcileUnassigned {
            try await ensureProvisioned(assignedCosNpub: assignedCosNpub, assignedCosDisplayName: assignedCosDisplayName,
                                        runtimeKind: runtimeKind, reconcileUnassigned: reconcileUnassigned)
            guard let verified = await state.realChannelId else { throw PersonalInboxValidationError("inbox_channel_unverified") }
            channelId = verified
        } else {
            switch try await space.resolve() {
            case .ready(let channel, _):
                channelId = channel.id
                await state.set(channel.id)
            case .needsProvision:
                return PersonalInboxSyncResult(binding: nil, captureCount: 0, proposalCount: 0)
            case .unsafe(let reason):
                throw PersonalInboxValidationError("inbox_channel_unexpected_grants", message: reason)
            }
        }
        var captures = 0, proposals = 0
        for table in TypedInboxTables.names {
            for row in try await tables.rows(table) where row["container_id"]?.text == channelId {
                try await project(row, table)
                if table == "capture_items" { captures += 1 }
                if table == "capture_proposals" { proposals += 1 }
            }
        }
        for message in try await messages.messages(channelId: channelId) {
            try await store.writer.upsertPersonalInboxSourceMessage(workspaceId: boundary.workspaceId, messageId: message.id, body: message.body)
        }
        return PersonalInboxSyncResult(binding: try await store.reader.personalInboxBinding(try keys), captureCount: captures, proposalCount: proposals)
    }

    static func status(of error: Error) -> Int? {
        if let e = error as? FreshCoreError { return e.status }
        if let e = error as? TowerError, case .http(let status, _, _) = e { return status }
        if let e = error as? TypedInboxTablesError, e.status > 0 { return e.status }
        return nil
    }

    static func code(of error: Error) -> String? {
        if let e = error as? FreshCoreError { return e.code }
        if let e = error as? TowerError, case .http(_, let code, _) = e { return code }
        if let e = error as? TypedInboxTablesError { return e.code }
        return nil
    }

    @discardableResult
    public func drainOutbox(assignedCosNpub: String? = nil, assignedCosDisplayName: String? = nil, runtimeKind: String? = nil,
                            includeFailed: Bool = false, onlyCaptureItemId: String? = nil, verify: (@Sendable () async throws -> Void)? = nil) async throws -> PersonalInboxDrainResult {
        await gate.enter()
        do {
            let result = try await drainLocked(assignedCosNpub, assignedCosDisplayName, runtimeKind, includeFailed, onlyCaptureItemId, verify)
            await gate.leave(); return result
        } catch { await gate.leave(); throw error }
    }

    private func drainLocked(_ cosNpub: String?, _ cosName: String?, _ runtime: String?, _ includeFailed: Bool, _ only: String?, _ verify: (@Sendable () async throws -> Void)?) async throws -> PersonalInboxDrainResult {
        let workspaceId = boundary.workspaceId
        try await store.writer.resetInterruptedPersonalInboxOutbox()
        let pending = try await store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: includeFailed, captureItemId: only)
        if pending.isEmpty { return PersonalInboxDrainResult(flushedCount: 0, remainingCount: 0, lastError: nil) }
        // Until the manager approves the Inbox update, every capture and choice stays queued exactly as saved.
        guard await approvedTables() != nil else { return PersonalInboxDrainResult(flushedCount: 0, remainingCount: pending.count, lastError: nil) }
        var flushed = 0
        var lastError: String?
        if verify == nil {
            try await ensureProvisioned(assignedCosNpub: cosNpub, assignedCosDisplayName: cosName, runtimeKind: runtime, reconcileUnassigned: false)
        }
        for item in pending {
            let captureBinding: PersonalInboxBinding?
            if let verify {
                try await requireBoundary()
                let tables = try await requireTables()
                let channel = try await verifiedChannel()
                let binding = try await liveBinding(tables: tables, channelId: channel)
                guard binding.assignedCosNpub == cosNpub else {
                    throw PersonalInboxValidationError("personal_chief_changed")
                }
                captureBinding = binding
                try await verify()
            } else {
                captureBinding = try await store.reader.personalInboxBinding(try keys)
            }
            try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: item.operationId, state: "submitting")
            do {
                switch item.kind {
                case "capture":
                    guard let payload = try? CoreJSON.parse(Data(item.payloadJson.utf8)), let raw = payload["raw_text"]?.text,
                          !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PersonalInboxValidationError("invalid_outbox_capture_payload") }
                    try await submitCapture(rawText: raw, operationId: item.operationId, capturedAt: payload["captured_at"]?.text ?? item.createdAt, binding: captureBinding)
                    flushed += 1
                case "selection":
                    guard let envelope = PersonalInboxProtocol.decodeSelectionOutboxPayload(item.payloadJson) else { throw PersonalInboxValidationError("invalid_outbox_selection_payload") }
                    try await executeOptionSelection(capture: envelope.capture, proposal: envelope.proposal, option: envelope.option, operationId: item.operationId)
                    flushed += 1
                case "retry":
                    let payload = try? CoreJSON.parse(Data(item.payloadJson.utf8))
                    try await retryPreparation(captureItemId: payload?["capture_item_id"]?.text ?? item.captureItemId,
                                               fromGeneration: int64(payload?["processing_generation"]) ?? item.processingGeneration, operationId: item.operationId)
                    flushed += 1
                default:
                    try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: item.operationId, state: "failed",
                                                                          errorCode: "unknown_outbox_kind", errorMessage: "Unsupported outbox kind: \(item.kind)")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as PersonalInboxValidationError {
                if item.kind == "retry" && error.code == "retry_not_needed" {
                    await reconcile(cosNpub, cosName, runtime)
                    try await store.writer.completePersonalInboxOutbox(workspaceId: workspaceId, operationId: item.operationId)
                } else {
                    lastError = error.message
                    try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: item.operationId, state: "failed", errorCode: error.code, errorMessage: lastError)
                }
            } catch {
                if let status = Self.status(of: error) {
                    let code = Self.code(of: error)
                    if (item.kind == "retry" && status == 409 && code == "row_conflict") || (item.kind == "selection" && status == 409 && code == "capture_already_processed") {
                        // Settled elsewhere (another device advanced the capture): reconcile server truth and clear the stale local item.
                        await reconcile(cosNpub, cosName, runtime)
                        try await store.writer.completePersonalInboxOutbox(workspaceId: workspaceId, operationId: item.operationId)
                    } else {
                        let transient = status >= 500 || status == 408 || status == 425 || status == 429
                        lastError = error.localizedDescription
                        try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: item.operationId, state: transient ? "uncertain" : "failed",
                                                                              errorCode: code ?? "http_\(status)", errorMessage: lastError)
                        if transient { break }
                    }
                } else {
                    // Network or transport failure: keep the exact operation id as uncertain for automatic retry on reconnect.
                    lastError = error.localizedDescription
                    try await store.writer.updatePersonalInboxOutboxState(workspaceId: workspaceId, operationId: item.operationId, state: "uncertain",
                                                                          errorCode: String(describing: type(of: error)), errorMessage: "Saved locally; will retry automatically when connected.")
                    break
                }
            }
        }
        let remaining = try await store.reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: includeFailed, captureItemId: only).count
        return PersonalInboxDrainResult(flushedCount: flushed, remainingCount: remaining, lastError: lastError)
    }

    /// Refreshes server truth after an operation was settled elsewhere. A failed refresh is not fatal; the next pass reads again.
    private func reconcile(_ cosNpub: String?, _ cosName: String?, _ runtime: String?) async {
        _ = try? await syncInbox(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil, provisionIfMissing: false, reconcileUnassigned: false)
    }
}
