import Foundation

/// Fresh-Core Personal Inbox coordinator built directly over `CoreApplicationClient` and `LocalStore`.
///
/// - Preserves authoritative `Inbox > <canonical user npub>` parent containment (`parent_resource_id = inboxScopeId`,
///   `inherit_permissions = []`) by negotiating the reusable generic `app-member-private-child.v1` capability.
/// - Never creates a parallel database or second networking loop; writes project through `LocalStore` and freeze exact
///   transaction bytes in `CoreApplicationMutations` before dispatch.
/// - Human signs every capture and outgoing selection instruction directly (`kind 33358`); bots never sign as human.
public struct CorePersonalInboxEngine: Sendable {
    public let app: CoreApplicationClient
    public let operations: CoreNativeOperations
    public let store: LocalStore

    public var boundary: WorkspaceBoundary { app.boundary }
    /// The viewer's canonical Inbox identities; local reads never fall back to another readable binding.
    public var keys: PersonalInboxKeys { get throws { try PersonalInboxKeys(boundary: boundary) } }

    public init(app: CoreApplicationClient, store: LocalStore) {
        self.app = app
        self.store = store
        self.operations = CoreNativeOperations(app: app, store: store)
    }

    private func stable(_ kind: String, _ key: String) -> String {
        PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: kind, key: key)
    }

    private func nowISO() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    /// Reads one row and treats ONLY exact HTTP 404 as absent. 403/5xx/network errors always propagate.
    private func rowOrNullOn404(table: String, key: String) async throws -> CoreApplicationRow? {
        do {
            return try await app.read(table: table, key: key)
        } catch let error as FreshCoreError where error.status == 404 {
            return nil
        }
    }

    /// Server-stamped proof that the canonical Inbox is the viewer's own private child before it is adopted, reassigned
    /// or used for a signed capture or selection: the channel resource is owned by this actor, parented by the shared
    /// Inbox scope and inherits nothing; the binding was created by this actor in that channel. Row fields such as
    /// `owner_npub` are never authority on their own. Fails closed; queued local captures stay queued.
    /// `assigning` is the agent an explicit (re)assignment is about to name: agent enrolment may already have given it
    /// the contributor grant, so it is accepted alongside the current CoS (never with manage).
    func requireOwnInbox(bindingRow: CoreJSON?, assigning: String? = nil) async throws {
        let keys = try keys
        guard let me = try await app.authority()["members"]?.values?.filter({ $0["npub"]?.text == boundary.signerNpub }).first,
              let actor = me["actor_id"]?.text else { throw FreshCoreError("fresh_actor_unavailable", status: 403) }
        let resources = try await app.graph()["resources"]?.values ?? []
        let matches = resources.filter { $0["id"]?.text == keys.channelId }
        guard matches.count == 1 else { throw PersonalInboxValidationError("inbox_channel_unverified") }
        let channel = matches[0]
        guard channel["owner_actor_id"]?.text == actor else { throw PersonalInboxValidationError("inbox_channel_foreign_owner") }
        guard channel["parent_resource_id"]?.text == keys.scopeId else { throw PersonalInboxValidationError("inbox_channel_parent_mismatch") }
        guard let inherited = channel["inherit_permissions"]?.values else { throw PersonalInboxValidationError("inbox_channel_unverified") }
        guard inherited.isEmpty else { throw PersonalInboxValidationError("inbox_channel_inherits_permissions") }
        if let scope = resources.first(where: { $0["id"]?.text == keys.scopeId }) {
            guard scope["parent_resource_id"] == nil || scope["parent_resource_id"] == .null,
                  scope["allow_member_private_children"]?.flag == true else { throw PersonalInboxValidationError("inbox_scope_unexpected") }
        }
        guard let row = bindingRow else { return }
        guard row["id"]?.text == keys.bindingId, row["container_id"]?.text == keys.channelId,
              row["created_by_actor_id"]?.text == actor, row["owner_actor_id"]?.text == actor,
              row["owner_npub"]?.text == boundary.signerNpub else { throw PersonalInboxValidationError("inbox_binding_foreign") }
        // The owner can read the channel's direct grants: only the owner and the currently assigned CoS (contributor,
        // never manage) may hold them.
        let cos = row["assigned_cos_actor_id"]?.text
        let grants = try await app.send("GET", "/resources/\(keys.channelId)/grants")["grants"]?.values ?? []
        let unexpected = grants.contains { grant in
            let principal = grant["principal_id"]?.text
            let allowed = principal == cos || (assigning != nil && principal == assigning)
            return grant["principal_type"]?.text != "actor" || (principal != actor && (principal == nil || !allowed || grant["manage"]?.flag == true))
        }
        if unexpected { throw PersonalInboxValidationError("inbox_channel_unexpected_grants") }
    }

    /// Negotiates the generic `app-member-private-child.v1` backend capability required for real
    /// `Inbox > <canonical user npub>` child containment with zero inherited permissions.
    /// Never substitutes root channels + metadata or typed fallbacks.
    public func requireMemberPrivateChildCapability() async throws {
        _ = try await app.backend.capabilities(
            workspaceId: boundary.workspaceId,
            requiring: ["app-member-private-child.v1": 1]
        )
    }

    /// Provisions the shared workspace Inbox scope (`allow_member_private_children = true`, workspace read grant).
    /// Called once by workspace owner/manager; idempotent via deterministic scope ID and frozen intent key.
    public func provisionSharedInboxScope() async throws -> String {
        let scopeId = try CoreCanonicalIds.personalInboxScope(workspace: boundary.workspaceId, app: boundary.appNpub)
        if let existing = try await rowOrNullOn404(table: "scopes", key: scopeId), !existing.deleted {
            return scopeId
        }
        try await requireMemberPrivateChildCapability()
        let meta = CoreJSON.object([
            "system_key": .string("ambulando.inbox.scope"),
            "personal_inbox": .object([
                "schema_version": .integer(1),
                "kind": .string("scope"),
            ]),
        ])
        let metaString = String(decoding: try meta.canonicalData(), as: UTF8.self)
        let result = try await operations.mutations.transact(
            intentId: "inbox-scope:\(scopeId)",
            input: .object(["scope_id": .string(scopeId)])
        ) { [self] in
            [
                .object([
                    "kind": .string("resource_create"),
                    "resource_id": .string(scopeId),
                    "parent_resource_id": .null,
                    "inherit_permissions": .array([]),
                    "allow_member_private_children": .bool(true),
                ]),
                try operations.insert("scopes", id: scopeId, data: [
                    "name": .string("Inbox"),
                    "kind": .string("custom"),
                    "description": .string("Personal capture Inbox scope"),
                    "metadata_json": .string(metaString),
                ], container: scopeId),
                .object([
                    "kind": .string("resource_grants"),
                    "resource_id": .string(scopeId),
                    "expected_revision": .string("1"),
                    "grants": .array([
                        .object([
                            "principal_type": .string("workspace"),
                            "principal_id": .string(boundary.workspaceId),
                            "read": .bool(true),
                            "write": .bool(false),
                            "manage": .bool(false),
                        ]),
                    ]),
                ]),
            ]
        }
        try await projectTransactionRows(result)
        return scopeId
    }

    public typealias SyncResult = PersonalInboxSyncResult
    public typealias DrainResult = PersonalInboxDrainResult

    /// Validates an explicitly chosen runtime kind. Never defaults unknown assignments to `"autopilot"`.
    private static func validatedRuntimeKind(_ raw: String?) throws -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        guard trimmed == "autopilot" || trimmed == "cloud" else {
            throw PersonalInboxValidationError("unsupported_runtime_kind", message: "Unsupported Personal Inbox runtime: \(trimmed)")
        }
        return trimmed
    }

    /// Provisions the viewer's private `Inbox > <canonical user npub>` child channel under the shared Inbox scope
    /// with `inherit_permissions = []`, explicit contributor-only grant for the assigned CoS (no manage), and `inbox_bindings`.
    public func provisionPersonalInbox(
        assignedCosNpub: String? = nil,
        assignedCosDisplayName: String? = nil,
        runtimeKind: String? = nil
    ) async throws -> PersonalInboxBinding {
        let verifiedRuntime = try Self.validatedRuntimeKind(runtimeKind)
        let scopeId = try CoreCanonicalIds.personalInboxScope(workspace: boundary.workspaceId, app: boundary.appNpub)
        let channelId = try CoreCanonicalIds.personalInboxChannel(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        let bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)

        if let existing = try await rowOrNullOn404(table: "inbox_bindings", key: bindingId), !existing.deleted {
            try await requireOwnInbox(bindingRow: existing.row)
            try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: "inbox_bindings", row: existing.row)
            if let loaded = try await store.reader.personalInboxBinding(try keys) {
                return loaded
            }
        }

        try await requireMemberPrivateChildCapability()
        let authority = try await app.authority()
        let members = authority["members"]?.values ?? []
        guard let me = members.first(where: { $0["npub"]?.text == boundary.signerNpub }),
              let meActorId = me["actor_id"]?.text else {
            throw FreshCoreError("fresh_actor_unavailable", status: 403)
        }

        var cosActorId: String?
        if let npub = assignedCosNpub {
            let matches = members.filter { $0["npub"]?.text == npub && $0["kind"]?.text == "agent" }
            guard matches.count == 1, let id = matches[0]["actor_id"]?.text else {
                throw FreshCoreError("fresh_cos_unavailable", status: 422)
            }
            cosActorId = id
        }

        let channelMeta = CoreJSON.object([
            "system_key": .string("ambulando.inbox.channel"),
            "personal_inbox": .object([
                "schema_version": .integer(1),
                "kind": .string("channel"),
                "owner_npub": .string(boundary.signerNpub),
                "inbox_scope_id": .string(scopeId),
            ]),
        ])
        let channelMetaString = String(decoding: try channelMeta.canonicalData(), as: UTF8.self)
        let cosId = cosActorId

        let result = try await operations.mutations.transact(
            intentId: "inbox-channel:\(channelId)",
            input: .object([
                "scope_id": .string(scopeId),
                "channel_id": .string(channelId),
                "cos_npub": assignedCosNpub.map(CoreJSON.string) ?? .null,
            ])
        ) { [self] in
            var ops: [CoreJSON] = [
                .object([
                    "kind": .string("resource_create"),
                    "resource_id": .string(channelId),
                    "parent_resource_id": .string(scopeId),
                    "inherit_permissions": .array([]),
                ]),
                try operations.insert("channels", id: channelId, data: [
                    "name": .string(boundary.signerNpub),
                    "kind": .string("system"),
                    "description": .string("Personal Inbox"),
                    "metadata_json": .string(channelMetaString),
                ], container: channelId),
            ]
            if let cosId {
                ops.append(.object([
                    "kind": .string("resource_grants"),
                    "resource_id": .string(channelId),
                    "expected_revision": .string("1"),
                    "grants": .array([
                        .object([
                            "principal_type": .string("actor"),
                            "principal_id": .string(cosId),
                            "read": .bool(true),
                            "write": .bool(true),
                            "manage": .bool(false),
                        ]),
                    ]),
                ]))
            }
            ops.append(try operations.insert("inbox_bindings", id: bindingId, data: [
                "owner_actor_id": .string(meActorId),
                "owner_npub": .string(boundary.signerNpub),
                "inbox_scope_id": .string(scopeId),
                "assigned_cos_actor_id": cosId.map(CoreJSON.string) ?? .null,
                "assigned_cos_npub": assignedCosNpub.map(CoreJSON.string) ?? .null,
                "assigned_cos_display_name": (assignedCosDisplayName ?? assignedCosNpub).map(CoreJSON.string) ?? .null,
                "assignment_revision": .string(cosId != nil ? "1" : "0"),
                "runtime_kind": cosId != nil ? (verifiedRuntime.map(CoreJSON.string) ?? .null) : .null,
                "contract_version": .integer(Int64(personalInboxContractVersion)),
                "skill_version": .string(personalInboxSkillVersion),
                "provisioning_state": .string(cosId != nil ? "active" : "unassigned"),
            ], container: channelId))
            return ops
        }
        try await projectTransactionRows(result)
        try await requireOwnInbox(bindingRow: nil) // the created child is server-verified before first use
        guard let binding = try await store.reader.personalInboxBinding(try keys) else {
            throw FreshCoreError("personal_inbox_binding_missing")
        }
        return binding
    }

    /// Atomically revokes the previous CoS's channel grant, grants the new CoS `read+write` (no `manage`),
    /// and bumps `inbox_bindings.assignment_revision` to fence out any stale workers.
    public func reassignChiefOfStaff(
        newCosNpub: String?,
        newCosDisplayName: String? = nil,
        runtimeKind: String? = nil
    ) async throws -> PersonalInboxBinding {
        let verifiedRuntime = try Self.validatedRuntimeKind(runtimeKind)
        let bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        let channelId = try CoreCanonicalIds.personalInboxChannel(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        var newCosActorId: String?
        if let npub = newCosNpub {
            let members = try await app.authority()["members"]?.values ?? []
            let matches = members.filter { $0["npub"]?.text == npub && $0["kind"]?.text == "agent" }
            guard matches.count == 1, let id = matches[0]["actor_id"]?.text else {
                throw FreshCoreError("fresh_cos_unavailable", status: 422)
            }
            newCosActorId = id
        }
        let currentBinding = try await app.read(table: "inbox_bindings", key: bindingId)
        try await requireOwnInbox(bindingRow: currentBinding.row, assigning: newCosActorId)
        let currentVersion = currentBinding.row["row_version"]?.text ?? "1"
        let nextAssignmentRev = String((PersonalInboxProtocol.flexibleInt64(currentBinding.row["assignment_revision"]) ?? 0) + 1)
        let graph = try await app.graph()
        guard let channelRes = graph["resources"]?.values?.first(where: { $0["id"]?.text == channelId }) else {
            throw FreshCoreError("inbox_channel_unavailable", status: 404)
        }
        let resourceRev = channelRes["revision"]?.text ?? "1"
        let cosId = newCosActorId

        let result = try await operations.mutations.transact(
            intentId: "inbox-reassign:\(bindingId):\(nextAssignmentRev)",
            input: .object([
                "binding_id": .string(bindingId),
                "assignment_revision": .string(nextAssignmentRev),
                "cos_npub": newCosNpub.map(CoreJSON.string) ?? .null,
            ])
        ) {
            let grants: [CoreJSON] = cosId.map { id in
                [
                    .object([
                        "principal_type": .string("actor"),
                        "principal_id": .string(id),
                        "read": .bool(true),
                        "write": .bool(true),
                        "manage": .bool(false),
                    ]),
                ]
            } ?? []
            return [
                .object([
                    "kind": .string("resource_grants"),
                    "resource_id": .string(channelId),
                    "expected_revision": .string(resourceRev),
                    "grants": .array(grants),
                ]),
                .object([
                    "kind": .string("row_update"),
                    "table": .string("inbox_bindings"),
                    "key": .string(bindingId),
                    "expected_row_version": .string(currentVersion),
                    "data": .object([
                        "assigned_cos_actor_id": cosId.map(CoreJSON.string) ?? .null,
                        "assigned_cos_npub": newCosNpub.map(CoreJSON.string) ?? .null,
                        "assigned_cos_display_name": newCosDisplayName.map(CoreJSON.string) ?? .null,
                        "assignment_revision": .string(nextAssignmentRev),
                        "runtime_kind": cosId != nil ? (verifiedRuntime.map(CoreJSON.string) ?? .null) : .null,
                        "provisioning_state": .string(cosId != nil ? "active" : "unassigned"),
                    ]),
                ]),
            ]
        }
        try await projectTransactionRows(result)
        guard let updated = try await store.reader.personalInboxBinding(try keys) else {
            throw FreshCoreError("personal_inbox_binding_missing")
        }
        return updated
    }

    /// Submits a human-signed root capture message + structured CoS mention + `capture_items` row in ONE atomic transaction.
    @discardableResult
    public func submitCapture(
        rawText: String,
        operationId: String,
        attachments: [CoreJSON] = [],
        capturedAt: String? = nil
    ) async throws -> CoreJSON {
        try await submitCapture(rawText: rawText, operationId: operationId, attachments: attachments,
                                capturedAt: capturedAt, binding: store.reader.personalInboxBinding(try keys))
    }

    private func submitCapture(rawText: String, operationId: String, attachments: [CoreJSON],
                               capturedAt: String?, binding: PersonalInboxBinding?) async throws -> CoreJSON {
        let channelId = try CoreCanonicalIds.personalInboxChannel(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        let (body, mentions) = PersonalInboxProtocol.buildCaptureMessagePayload(
            rawText: rawText,
            cosNpub: binding?.assignedCosNpub,
            cosDisplayName: binding?.assignedCosDisplayName
        )
        guard !body.isEmpty else { throw PersonalInboxValidationError("empty_capture_body") }
        let captureId = stable("capture-item", operationId)
        let messageId = stable("capture-message", operationId)
        let threadId = stable("capture-thread", operationId)
        let timestamp = capturedAt ?? nowISO()

        let result = try await operations.mutations.transact(
            intentId: "inbox-capture:\(operationId)",
            input: .object([
                "operation_id": .string(operationId),
                "body_sha256": .string(SHA256Hex.of(body)),
            ])
        ) { [self] in
            let directory = try await app.authority()["members"]?.values ?? []
            let event = try await signKind33358(recordId: messageId, channelId: channelId, threadId: threadId, body: body)
            let eventJson = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
            let threadMeta = String(decoding: try CoreJSON.object([
                "agent_direct_recipient_npub": binding?.assignedCosNpub.map(CoreJSON.string) ?? .null,
                "personal_inbox_capture_id": .string(captureId),
            ]).canonicalData(), as: UTF8.self)
            let msgMeta = String(decoding: try CoreJSON.object([
                "mentions": .array(mentions.map {
                    .object(["type": .string($0.type), "npub": .string($0.npub), "label": .string($0.label)])
                }),
                "attachments": .array(attachments),
            ]).canonicalData(), as: UTF8.self)

            var ops: [CoreJSON] = [
                try operations.insert("threads", id: threadId, data: [
                    "source_message_id": .string(messageId),
                    "metadata_json": .string(threadMeta),
                ], container: channelId),
                try operations.insert("messages", id: messageId, data: [
                    "thread_id": .string(threadId),
                    "thread_source_message_id": .string(messageId),
                    "body": .string(body),
                    "client_request_id": .string(operationId),
                    "instruction_event_json": .string(eventJson),
                    "metadata_json": .string(msgMeta),
                ], container: channelId),
                try signatureOp(messageId: messageId, channelId: channelId, threadId: threadId, event: event, revision: 1),
            ]
            for mention in mentions {
                let targets = directory.filter { $0["npub"]?.text == mention.npub }
                guard targets.count == 1, let targetActorId = targets[0]["actor_id"]?.text else {
                    throw FreshCoreError("fresh_mention_recipient_unavailable", status: 422)
                }
                let mentionMeta = String(decoding: try CoreJSON.object([
                    "source_event_id": .string(event.id),
                    "source_row_version": .string("1"),
                    "body_sha256": .string(SHA256Hex.of(body)),
                    "source_author_npub": .string(boundary.signerNpub),
                ]).canonicalData(), as: UTF8.self)
                ops.append(try operations.insert(
                    "message_mentions",
                    id: stable("capture-mention", "\(event.id):\(mention.type):\(mention.npub)"),
                    data: [
                        "message_id": .string(messageId),
                        "mentioned_actor_id": .string(targetActorId),
                        "mentioned_npub": .string(mention.npub),
                        "mention_kind": .string(mention.type),
                        "label": .string(mention.label),
                        "metadata_json": .string(mentionMeta),
                    ],
                    container: channelId
                ))
            }
            ops.append(try operations.insert("capture_items", id: captureId, data: [
                "source_message_id": .string(messageId),
                "source_thread_id": .string(threadId),
                "source_row_version": .string("1"),
                "captured_at": .string(timestamp),
                "processing_generation": .string("1"),
                "disposition": .string("active"),
            ], container: channelId))
            return ops
        }
        try await projectTransactionRows(result)
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
        return result
    }

    /// Executes a human-selected proposal option or direct CoS DM chat handoff in ONE atomic cross-resource transaction:
    /// 1. Rejects unsupported `payload_version` or `action_kind` explicitly BEFORE signing.
    /// 2. Revalidates LIVE server state before signing: current `inbox_bindings` CoS actor & `assignment_revision`,
    ///    live `capture_items` disposition & `processing_generation`, live source `messages` row version, and (when a
    ///    proposal is referenced) live server `capture_proposals` creator/digest and all live `proposal_options`.
    ///    No-proposal execution is strictly bound to direct CoS DM chat handoff (`chat_cos_dm`) or `archive_capture`.
    /// 3. Checks canonical CoS DM existence via exact HTTP 404 only (403/5xx/network errors propagate cleanly).
    /// 4. Human-signs the exact outgoing kind-33358 message (never bot-signed).
    /// 5. Atomically inserts `capture_selections` (UNIQUE per `(capture_item_id, processing_generation)`, storing full
    ///    exact outgoing body, structured mentions, and signed event), creates destination thread/message/mentions/signature
    ///    (including canonical CoS DM creation if needed), inserts `capture_handoffs(status="confirmed")`, and CAS-updates
    ///    `capture_items(disposition="processed"|"archived")`.
    /// 6. Two-device concurrent selection conflicts cleanly at Postgres; timeout replay reuses frozen `client_mutation_id`.
    @discardableResult
    public func executeOptionSelection(
        capture: PersonalInboxCapture,
        proposal: PersonalInboxProposal?,
        option: PersonalInboxOption,
        operationId: String
    ) async throws -> CoreJSON {
        guard option.isSupportedPayload else {
            let code = option.payloadVersion != 1 ? "unsupported_payload_version" : "unsupported_action_kind"
            throw PersonalInboxValidationError(code, message: "Unsupported action payload (\(option.actionKind) v\(option.payloadVersion))")
        }
        let inboxChannelId = try CoreCanonicalIds.personalInboxChannel(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        guard capture.channelId == inboxChannelId else {
            throw PersonalInboxValidationError("capture_channel_mismatch")
        }
        let bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        let selectionId = stable("selection", operationId)
        let handoffId = stable("handoff", operationId)
        let nowIso = nowISO()

        let result = try await operations.mutations.transact(
            intentId: "inbox-select:\(operationId)",
            input: .object([
                "operation_id": .string(operationId),
                "capture_item_id": .string(capture.id),
                "processing_generation": .string(String(capture.processingGeneration)),
                "proposal_id": proposal.map { .string($0.id) } ?? .null,
                "proposal_content_sha256": proposal.map { .string($0.contentSha256) } ?? .null,
                "option_id": .string(option.id),
                "option_key": .string(option.optionKey),
                "body_sha256": .string(SHA256Hex.of(option.preparedBody)),
            ])
        ) { [self] in
            let members = try await app.authority()["members"]?.values ?? []
            var memberNpubsByActorId: [String: String] = [:]
            for m in members {
                if let aid = m["actor_id"]?.text, let npub = m["npub"]?.text {
                    memberNpubsByActorId[aid] = npub
                }
            }

            // Live server revalidation BEFORE any kind-33358 signing or transaction write
            let liveBindingEntry = try await app.read(table: "inbox_bindings", key: bindingId)
            try await requireOwnInbox(bindingRow: liveBindingEntry.row)
            let liveBindingRow = liveBindingEntry.row
            guard !liveBindingEntry.deleted,
                  liveBindingRow["container_id"]?.text == inboxChannelId,
                  liveBindingRow["owner_npub"]?.text == boundary.signerNpub,
                  let ownerActorId = liveBindingRow["owner_actor_id"]?.text else {
                throw PersonalInboxValidationError("inbox_binding_invalid")
            }
            let liveBinding = PersonalInboxBinding(
                id: bindingId,
                workspaceId: boundary.workspaceId,
                channelId: inboxChannelId,
                ownerActorId: ownerActorId,
                ownerNpub: boundary.signerNpub,
                inboxScopeId: liveBindingRow["inbox_scope_id"]?.text,
                assignedCosActorId: liveBindingRow["assigned_cos_actor_id"]?.text,
                assignedCosNpub: liveBindingRow["assigned_cos_npub"]?.text,
                assignedCosDisplayName: liveBindingRow["assigned_cos_display_name"]?.text,
                assignmentRevision: PersonalInboxProtocol.flexibleInt64(liveBindingRow["assignment_revision"]) ?? 0,
                runtimeKind: liveBindingRow["runtime_kind"]?.text,
                skillVersion: liveBindingRow["skill_version"]?.text ?? personalInboxSkillVersion,
                contractVersion: Int(PersonalInboxProtocol.flexibleInt64(liveBindingRow["contract_version"]) ?? 1),
                provisioningState: liveBindingRow["provisioning_state"]?.text ?? "active",
                rowVersion: PersonalInboxProtocol.flexibleInt64(liveBindingRow["row_version"]) ?? 1
            )

            let liveCaptureEntry = try await app.read(table: "capture_items", key: capture.id)
            let liveCaptureRow = liveCaptureEntry.row
            guard !liveCaptureEntry.deleted, liveCaptureRow["container_id"]?.text == inboxChannelId else {
                throw FreshCoreError("capture_unavailable", status: 409)
            }
            guard liveCaptureRow["disposition"]?.text == "active",
                  PersonalInboxProtocol.flexibleInt64(liveCaptureRow["processing_generation"]) == capture.processingGeneration else {
                throw FreshCoreError("capture_already_processed", status: 409)
            }
            guard let liveSourceMessageId = liveCaptureRow["source_message_id"]?.text else {
                throw PersonalInboxValidationError("capture_source_missing")
            }
            guard liveSourceMessageId == capture.sourceMessageId else {
                throw PersonalInboxValidationError("capture_source_mismatch")
            }
            guard let liveSourceRowVersion = PersonalInboxProtocol.flexibleInt64(liveCaptureRow["source_row_version"]) else {
                throw PersonalInboxValidationError("capture_source_version_missing")
            }
            let liveSourceMessage = try await app.read(table: "messages", key: liveSourceMessageId)
            guard !liveSourceMessage.deleted, liveSourceMessage.row["container_id"]?.text == inboxChannelId else {
                throw FreshCoreError("capture_source_unavailable", status: 409)
            }
            let currentMessageRowVersion = PersonalInboxProtocol.flexibleInt64(liveSourceMessage.row["row_version"]) ?? -1
            guard currentMessageRowVersion == liveSourceRowVersion else {
                throw FreshCoreError("capture_source_edited_stale", status: 409)
            }
            let captureVersion = liveCaptureRow["row_version"]?.text ?? "1"
            let liveCapture = PersonalInboxCapture(
                id: capture.id,
                workspaceId: capture.workspaceId,
                channelId: capture.channelId,
                sourceMessageId: capture.sourceMessageId,
                sourceThreadId: capture.sourceThreadId,
                sourceRowVersion: liveSourceRowVersion,
                capturedAt: capture.capturedAt,
                processingGeneration: capture.processingGeneration,
                disposition: "active",
                activeProposalId: capture.activeProposalId,
                activeSelectionId: capture.activeSelectionId,
                activeHandoffId: capture.activeHandoffId,
                processedAt: nil,
                rowVersion: PersonalInboxProtocol.flexibleInt64(liveCaptureRow["row_version"]) ?? capture.rowVersion
            )

            let verifiedProposal: PersonalInboxProposal?
            let verifiedOption: PersonalInboxOption

            if let proposal {
                let liveProposalEntry = try await app.read(table: "capture_proposals", key: proposal.id)
                let liveProposalRow = liveProposalEntry.row
                guard !liveProposalEntry.deleted, liveProposalRow["container_id"]?.text == inboxChannelId else {
                    throw PersonalInboxValidationError("proposal_unavailable")
                }
                let liveOptionEntries = try await app.queryRows(table: "proposal_options", column: "proposal_id", equals: .string(proposal.id))
                    .filter { !$0.deleted }
                guard !liveOptionEntries.isEmpty else {
                    throw PersonalInboxValidationError("proposal_options_missing")
                }
                guard let liveCreatorId = liveProposalRow["created_by_actor_id"]?.text else {
                    throw PersonalInboxValidationError("proposal_creator_missing")
                }
                guard liveOptionEntries.allSatisfy({ $0.row["container_id"]?.text == inboxChannelId && $0.row["created_by_actor_id"]?.text == liveCreatorId }) else {
                    throw PersonalInboxValidationError("proposal_option_creator_mismatch")
                }

                var liveOptions: [PersonalInboxOption] = []
                liveOptions.reserveCapacity(liveOptionEntries.count)
                for entry in liveOptionEntries {
                    let row = entry.row
                    let rawMentionsString = row["prepared_mentions_json"]?.text ?? "[]"
                    guard let parsedMentionsJSON = try? CoreJSON.parse(Data(rawMentionsString.utf8)),
                          let rawMentionsArray = parsedMentionsJSON.values else {
                        throw PersonalInboxValidationError("invalid_proposal_mentions")
                    }
                    guard let preparedBody = row["prepared_body"]?.text else {
                        throw PersonalInboxValidationError("invalid_prepared_body")
                    }
                    let parsedMentions = try PersonalInboxProtocol.parseAndValidateMentions(body: preparedBody, raw: rawMentionsArray)
                    guard let optId = row["id"]?.text else { throw PersonalInboxValidationError("invalid_option_id") }
                    guard let optKey = row["option_key"]?.text else { throw PersonalInboxValidationError("invalid_option_key") }
                    guard let order = PersonalInboxProtocol.flexibleInt64(row["presentation_order"]) else {
                        throw PersonalInboxValidationError("invalid_presentation_order")
                    }
                    guard let label = row["label"]?.text else { throw PersonalInboxValidationError("invalid_option_label") }
                    guard let actionKind = row["action_kind"]?.text else { throw PersonalInboxValidationError("unsupported_action_kind") }
                    let payloadVer = Int(PersonalInboxProtocol.flexibleInt64(row["payload_version"]) ?? 1)
                    liveOptions.append(PersonalInboxOption(
                        id: optId,
                        proposalId: proposal.id,
                        optionKey: optKey,
                        presentationOrder: Int(order),
                        isRecommendation: row["is_recommendation"]?.flag == true,
                        isChatHandoff: row["is_chat_handoff"]?.flag == true,
                        label: label,
                        rationale: row["rationale"]?.text,
                        actionKind: actionKind,
                        payloadVersion: payloadVer,
                        destinationScopeId: row["destination_scope_id"]?.text,
                        destinationChannelId: row["destination_channel_id"]?.text,
                        destinationThreadId: row["destination_thread_id"]?.text,
                        destinationLabel: row["destination_label"]?.text ?? "",
                        preparedBody: preparedBody,
                        preparedMentions: parsedMentions,
                        actionPayloadJson: row["action_payload_json"]?.text ?? "{}",
                        referencedSourcesJson: row["referenced_sources_json"]?.text ?? "[]",
                        preconditionsJson: row["preconditions_json"]?.text ?? "{}"
                    ))
                }
                liveOptions.sort { $0.presentationOrder < $1.presentationOrder }

                let liveProposal = PersonalInboxProposal(
                    id: proposal.id,
                    workspaceId: boundary.workspaceId,
                    captureItemId: liveProposalRow["capture_item_id"]?.text ?? "",
                    processingGeneration: PersonalInboxProtocol.flexibleInt64(liveProposalRow["processing_generation"]) ?? -1,
                    sourceMessageId: liveProposalRow["source_message_id"]?.text ?? "",
                    sourceRowVersion: PersonalInboxProtocol.flexibleInt64(liveProposalRow["source_row_version"]) ?? -1,
                    assignmentRevision: PersonalInboxProtocol.flexibleInt64(liveProposalRow["assignment_revision"]) ?? -1,
                    createdByActorId: liveCreatorId,
                    preparingActorNpub: liveProposalRow["preparing_actor_npub"]?.text ?? "",
                    contractVersion: Int(PersonalInboxProtocol.flexibleInt64(liveProposalRow["contract_version"]) ?? 0),
                    skillVersion: liveProposalRow["skill_version"]?.text ?? "",
                    interpretation: liveProposalRow["interpretation"]?.text ?? "",
                    commentaryMessageId: liveProposalRow["commentary_message_id"]?.text,
                    topicsEvidenceJson: liveProposalRow["topics_evidence_json"]?.text ?? "[]",
                    coverageGapsJson: liveProposalRow["coverage_gaps_json"]?.text ?? "[]",
                    contentSha256: liveProposalRow["content_sha256"]?.text ?? "",
                    options: liveOptions
                )
                guard liveProposal.captureItemId == liveCapture.id,
                      liveProposal.sourceMessageId == liveCapture.sourceMessageId,
                      liveProposal.contentSha256 == proposal.contentSha256,
                      PersonalInboxProtocol.isTrustedProposal(liveProposal, binding: liveBinding, capture: liveCapture, memberNpubsByActorId: memberNpubsByActorId) else {
                    throw PersonalInboxValidationError("proposal_untrusted_or_stale")
                }
                let matchedOptions = liveOptions.filter { $0.id == option.id && $0.optionKey == option.optionKey }
                guard matchedOptions.count == 1 else {
                    throw PersonalInboxValidationError("proposal_option_not_found")
                }
                let matched = matchedOptions[0]
                guard matched.isSupportedPayload,
                      matched.actionKind == option.actionKind,
                      matched.payloadVersion == option.payloadVersion,
                      matched.destinationChannelId == option.destinationChannelId,
                      matched.destinationThreadId == option.destinationThreadId,
                      matched.preparedBody == option.preparedBody,
                      matched.preparedMentions == option.preparedMentions else {
                    throw PersonalInboxValidationError("proposal_option_mismatch")
                }
                verifiedProposal = liveProposal
                verifiedOption = matched
            } else {
                // Direct no-proposal execution is strictly restricted to direct CoS DM chat handoff or archive
                let allowedDirectChat = option.actionKind == "send_cos_dm_thread"
                    && option.optionKey == "chat_cos_dm"
                    && option.isChatHandoff
                let allowedArchive = option.actionKind == "archive_capture"
                    && option.optionKey == "archive_capture"
                guard allowedDirectChat || allowedArchive else {
                    throw PersonalInboxValidationError(
                        "proposal_required_for_option",
                        message: "Only direct CoS DM chat handoff or archive may execute without a live verified proposal"
                    )
                }
                if allowedDirectChat {
                    guard let liveCosNpub = liveBinding.assignedCosNpub else {
                        throw FreshCoreError("inbox_cos_unassigned", status: 422)
                    }
                    guard !option.preparedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw PersonalInboxValidationError("invalid_prepared_body")
                    }
                    let rawMentions: [CoreJSON] = option.preparedMentions.map {
                        .object(["type": .string($0.type), "npub": .string($0.npub), "label": .string($0.label)])
                    }
                    let parsedMentions = try PersonalInboxProtocol.parseAndValidateMentions(body: option.preparedBody, raw: rawMentions)
                    guard parsedMentions.contains(where: { $0.type == "agent" && $0.npub == liveCosNpub }) else {
                        throw PersonalInboxValidationError("direct_chat_cos_mention_required")
                    }
                }
                verifiedProposal = nil
                verifiedOption = option
            }

            // Resolve canonical destination channel (creating canonical CoS DM atomically ONLY on exact HTTP 404 or deleted)
            var dmParticipants: [String]?
            var destChannelId: String?
            var needsCreateDm = false

            switch verifiedOption.actionKind {
            case "archive_capture":
                dmParticipants = nil
                destChannelId = nil
                needsCreateDm = false
            case "send_cos_dm_thread":
                guard let cosNpub = liveBinding.assignedCosNpub else {
                    throw FreshCoreError("inbox_cos_unassigned", status: 422)
                }
                guard verifiedOption.preparedMentions.filter({ $0.type == "agent" }).map({ $0.npub }) == [cosNpub] else { throw PersonalInboxValidationError("personal_chief_changed") }
                let sortedPair = [boundary.signerNpub, cosNpub].sorted()
                dmParticipants = sortedPair
                let dmId = try CoreCanonicalIds.directMessage(workspace: boundary.workspaceId, app: boundary.appNpub, participants: sortedPair)
                destChannelId = dmId
                let existingDm = try await rowOrNullOn404(table: "channels", key: dmId)
                needsCreateDm = (existingDm == nil || existingDm?.deleted == true)
            case "send_channel_message":
                guard let targetChannel = verifiedOption.destinationChannelId else {
                    throw PersonalInboxValidationError("destination_channel_required")
                }
                destChannelId = targetChannel
                needsCreateDm = false
            default:
                throw PersonalInboxValidationError("unsupported_action_kind")
            }

            let destThreadId: String? = destChannelId != nil ? (verifiedOption.destinationThreadId ?? stable("dest-thread", operationId)) : nil
            let destMessageId: String? = destChannelId != nil ? stable("dest-message", operationId) : nil

            var ops: [CoreJSON] = []
            var signedEvent: NostrEvent?
            var signedEventJson: String?

            if let destChannelId, let destThreadId, let destMessageId {
                if needsCreateDm, let dmParticipants {
                    let pairKey = dmParticipants.joined(separator: "|")
                    var people: [(actorId: String, npub: String)] = []
                    for npub in dmParticipants {
                        let matches = members.filter { $0["npub"]?.text == npub }
                        guard matches.count == 1, let aid = matches[0]["actor_id"]?.text else {
                            throw FreshCoreError("fresh_dm_participant_unavailable", status: 422)
                        }
                        people.append((aid, npub))
                    }
                    let grants: [CoreJSON] = people.map {
                        .object([
                            "principal_type": .string("actor"),
                            "principal_id": .string($0.actorId),
                            "read": .bool(true),
                            "write": .bool(true),
                            "manage": .bool(false),
                        ])
                    }
                    let dmScope = try CoreCanonicalIds.directMessageScope(workspace: boundary.workspaceId, app: boundary.appNpub, viewer: boundary.signerNpub)
                    let dmMeta = String(decoding: try CoreJSON.object([
                        "participant_npubs": .array(dmParticipants.map(CoreJSON.string)),
                        "display_scope_id": .string(dmScope),
                    ]).canonicalData(), as: UTF8.self)
                    ops.append(.object([
                        "kind": .string("resource_create"),
                        "resource_id": .string(destChannelId),
                        "parent_resource_id": .null,
                        "inherit_permissions": .array([]),
                    ]))
                    ops.append(try operations.insert("channels", id: destChannelId, data: [
                        "name": .string("Chief of Staff DM"),
                        "kind": .string("dm"),
                        "dm_pair_key": .string(SHA256Hex.of(pairKey)),
                        "metadata_json": .string(dmMeta),
                    ], container: destChannelId))
                    ops.append(.object([
                        "kind": .string("resource_grants"),
                        "resource_id": .string(destChannelId),
                        "expected_revision": .string("1"),
                        "grants": .array(grants),
                    ]))
                    for person in people {
                        ops.append(try operations.insert(
                            "channel_participants",
                            id: stable("dm-participant", "\(destChannelId):\(person.actorId)"),
                            data: [
                                "actor_id": .string(person.actorId),
                                "participant_npub": .string(person.npub),
                                "joined_at": .string(nowIso),
                            ],
                            container: destChannelId
                        ))
                    }
                } else {
                    // Verify destination channel is currently readable/accessible before writing
                    _ = try await app.read(table: "channels", key: destChannelId)
                }

                // Human signs exact outgoing instruction bytes at selection time!
                let event = try await signKind33358(recordId: destMessageId, channelId: destChannelId, threadId: destThreadId, body: verifiedOption.preparedBody)
                signedEvent = event
                let encodedEvent = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
                signedEventJson = encodedEvent

                let threadSourceId: String
                if let existingThreadId = verifiedOption.destinationThreadId {
                    let existingThread = try await app.read(table: "threads", key: existingThreadId)
                    threadSourceId = existingThread.row["source_message_id"]?.text ?? destMessageId
                } else {
                    threadSourceId = destMessageId
                    let explicitAgent = verifiedOption.preparedMentions.first(where: { $0.type == "agent" })?.npub
                    let threadMeta = String(decoding: try CoreJSON.object([
                        "agent_direct_recipient_npub": explicitAgent.map(CoreJSON.string) ?? .null,
                        "source_capture_item_id": .string(liveCapture.id),
                    ]).canonicalData(), as: UTF8.self)
                    ops.append(try operations.insert("threads", id: destThreadId, data: [
                        "source_message_id": .string(destMessageId),
                        "metadata_json": .string(threadMeta),
                    ], container: destChannelId))
                }

                let msgMeta = String(decoding: try CoreJSON.object([
                    "mentions": .array(verifiedOption.preparedMentions.map {
                        .object(["type": .string($0.type), "npub": .string($0.npub), "label": .string($0.label)])
                    }),
                    "personal_inbox_source_capture_id": .string(liveCapture.id),
                    "personal_inbox_source_message_id": .string(liveCapture.sourceMessageId),
                ]).canonicalData(), as: UTF8.self)
                ops.append(try operations.insert("messages", id: destMessageId, data: [
                    "thread_id": .string(destThreadId),
                    "thread_source_message_id": .string(threadSourceId),
                    "body": .string(verifiedOption.preparedBody),
                    "client_request_id": .string(operationId),
                    "instruction_event_json": .string(encodedEvent),
                    "metadata_json": .string(msgMeta),
                ], container: destChannelId))
                ops.append(try signatureOp(messageId: destMessageId, channelId: destChannelId, threadId: destThreadId, event: event, revision: 1))

                for mention in verifiedOption.preparedMentions {
                    let targets = members.filter { $0["npub"]?.text == mention.npub }
                    guard targets.count == 1, let targetActorId = targets[0]["actor_id"]?.text else {
                        throw FreshCoreError("fresh_mention_recipient_unavailable", status: 422)
                    }
                    let mentionMeta = String(decoding: try CoreJSON.object([
                        "source_event_id": .string(event.id),
                        "source_row_version": .string("1"),
                        "body_sha256": .string(SHA256Hex.of(verifiedOption.preparedBody)),
                        "source_author_npub": .string(boundary.signerNpub),
                    ]).canonicalData(), as: UTF8.self)
                    ops.append(try operations.insert(
                        "message_mentions",
                        id: stable("dest-mention", "\(event.id):\(mention.type):\(mention.npub)"),
                        data: [
                            "message_id": .string(destMessageId),
                            "mentioned_actor_id": .string(targetActorId),
                            "mentioned_npub": .string(mention.npub),
                            "mention_kind": .string(mention.type),
                            "label": .string(mention.label),
                            "metadata_json": .string(mentionMeta),
                        ],
                        container: destChannelId
                    ))
                }
            }

            let selectionKind: String
            switch verifiedOption.actionKind {
            case "send_cos_dm_thread": selectionKind = "chat_handoff"
            case "archive_capture": selectionKind = "archive"
            default: selectionKind = "proposal_option"
            }

            let isArchive = verifiedOption.actionKind == "archive_capture"
            ops.append(try operations.insert("capture_selections", id: selectionId, data: [
                "capture_item_id": .string(liveCapture.id),
                "processing_generation": .string(String(liveCapture.processingGeneration)),
                "proposal_id": verifiedProposal.map { .string($0.id) } ?? .null,
                "proposal_content_sha256": verifiedProposal.map { .string($0.contentSha256) } ?? .null,
                "option_id": verifiedProposal != nil ? .string(verifiedOption.id) : .null,
                "option_key": .string(verifiedOption.optionKey),
                "selection_kind": .string(selectionKind),
                "operation_id": .string(operationId),
                "destination_channel_id": destChannelId.map(CoreJSON.string) ?? .null,
                "destination_thread_id": destThreadId.map(CoreJSON.string) ?? .null,
                "destination_message_id": destMessageId.map(CoreJSON.string) ?? .null,
                "selected_outgoing_body": isArchive ? .null : .string(verifiedOption.preparedBody),
                "selected_mentions_json": .string(PersonalInboxProtocol.encodeMentionsJSON(verifiedOption.preparedMentions)),
                "signed_instruction_event_json": signedEventJson.map(CoreJSON.string) ?? .null,
                "outgoing_body_sha256": isArchive ? .null : .string(SHA256Hex.of(verifiedOption.preparedBody)),
                "signed_event_id": signedEvent.map { .string($0.id) } ?? .null,
                "selected_at": .string(nowIso),
            ], container: inboxChannelId))

            ops.append(try operations.insert("capture_handoffs", id: handoffId, data: [
                "capture_item_id": .string(liveCapture.id),
                "selection_id": .string(selectionId),
                "operation_id": .string(operationId),
                "action_kind": .string(verifiedOption.actionKind),
                "status": .string("confirmed"),
                "destination_scope_id": verifiedOption.destinationScopeId.map(CoreJSON.string) ?? .null,
                "destination_channel_id": destChannelId.map(CoreJSON.string) ?? .null,
                "destination_thread_id": destThreadId.map(CoreJSON.string) ?? .null,
                "destination_message_id": destMessageId.map(CoreJSON.string) ?? .null,
                "destination_record_type": destMessageId != nil ? .string("message") : .null,
                "destination_record_id": destMessageId.map(CoreJSON.string) ?? .null,
                "destination_label": .string(verifiedOption.destinationLabel),
                "signed_event_id": signedEvent.map { .string($0.id) } ?? .null,
                "completed_at": .string(nowIso),
            ], container: inboxChannelId))

            ops.append(.object([
                "kind": .string("row_update"),
                "table": .string("capture_items"),
                "key": .string(liveCapture.id),
                "expected_row_version": .string(captureVersion),
                "data": .object([
                    "disposition": .string(isArchive ? "archived" : "processed"),
                    "active_proposal_id": verifiedProposal.map { .string($0.id) } ?? .null,
                    "active_selection_id": .string(selectionId),
                    "active_handoff_id": .string(handoffId),
                    "processed_at": .string(nowIso),
                ]),
            ]))
            return ops
        }

        try await projectTransactionRows(result)
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
        return result
    }

    /// Owner re-preparation after the CURRENT preparation failed or expired: one CAS advance of
    /// `capture_items.processing_generation` (clearing the active proposal) keeps the original message, body, source
    /// revision and history; the runtime prepares the new generation. Live binding, capture and preparation are re-read
    /// first. A moved generation or assignment, a remote selection or handoff, or a preparation that is not failed or
    /// expired is reconciled by refreshing (`retry_not_needed`) instead of a second attempt. The exact operation is
    /// frozen, so a lost answer replays it and two devices advance once.
    @discardableResult
    public func retryPreparation(captureItemId: String, fromGeneration: Int64, operationId: String) async throws -> CoreJSON {
        let keys = try keys
        let result = try await operations.mutations.transact(
            intentId: "inbox-retry:\(operationId)",
            input: .object(["operation_id": .string(operationId), "capture_item_id": .string(captureItemId),
                            "processing_generation": .string(String(fromGeneration))])
        ) { [self] in
            let binding = try await app.read(table: "inbox_bindings", key: keys.bindingId)
            try await requireOwnInbox(bindingRow: binding.row)
            let live = try await app.read(table: "capture_items", key: captureItemId)
            guard !live.deleted, live.row["container_id"]?.text == keys.channelId else { throw FreshCoreError("capture_unavailable", status: 409) }
            let generation = PersonalInboxProtocol.flexibleInt64(live.row["processing_generation"]) ?? -1
            guard live.row["disposition"]?.text == "active", live.row["active_selection_id"]?.text == nil, live.row["active_handoff_id"]?.text == nil,
                  generation == fromGeneration else { throw PersonalInboxValidationError("retry_not_needed") }
            let assignment = PersonalInboxProtocol.flexibleInt64(binding.row["assignment_revision"])
            let current = try await app.queryRows(table: "capture_preparations", column: "capture_item_id", equals: .string(captureItemId))
                .filter { !$0.deleted && PersonalInboxProtocol.flexibleInt64($0.row["processing_generation"]) == generation
                    && PersonalInboxProtocol.flexibleInt64($0.row["assignment_revision"]) == assignment }
                .max { (PersonalInboxProtocol.flexibleInt64($0.row["row_version"]) ?? 0) < (PersonalInboxProtocol.flexibleInt64($1.row["row_version"]) ?? 0) }
            let status = current?.row["status"]?.text
            let leaseExpired = current?.row["lease_expires_at"]?.text.flatMap(Self.parseInstant).map { $0 < Date() } == true
            guard status == "failed" || status == "expired" || ((status == "claimed" || status == "preparing") && leaseExpired) else {
                throw PersonalInboxValidationError("retry_not_needed")
            }
            return [.object([
                "kind": .string("row_update"), "table": .string("capture_items"), "key": .string(captureItemId),
                "expected_row_version": .string(live.row["row_version"]?.text ?? "1"),
                "data": .object(["processing_generation": .string(String(generation + 1)), "active_proposal_id": .null]),
            ])]
        }
        try await projectTransactionRows(result)
        try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: operationId)
        return result
    }

    private static func parseInstant(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    /// Ensures the viewer's private `Inbox > <npub>` channel and `inbox_bindings` exist and match the current
    /// approved Chief of Staff assignment and explicit runtime selection.
    /// - If the shared Inbox scope does not exist yet and the viewer is workspace owner/admin/manager, provisions it first.
    /// - Never defaults unknown runtime assignments to `"autopilot"` and never falls back to legacy typed APIs. An assigned
    ///   Chief of Staff with no runtime yet is a valid persisted state (`runtime_kind = null`): the connection is still to be set up.
    public func ensureProvisioned(
        assignedCosNpub: String? = nil,
        assignedCosDisplayName: String? = nil,
        runtimeKind: String? = nil,
        reconcileUnassigned: Bool = false
    ) async throws -> PersonalInboxBinding {
        let scopeId = try CoreCanonicalIds.personalInboxScope(workspace: boundary.workspaceId, app: boundary.appNpub)
        let bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        if let existingBinding = try await rowOrNullOn404(table: "inbox_bindings", key: bindingId), !existingBinding.deleted {
            var requested: String?
            if let assignedCosNpub {
                requested = try await app.authority()["members"]?.values?.first(where: { $0["npub"]?.text == assignedCosNpub && $0["kind"]?.text == "agent" })?["actor_id"]?.text
            }
            try await requireOwnInbox(bindingRow: existingBinding.row, assigning: requested)
            try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: "inbox_bindings", row: existingBinding.row)
            guard let current = try await store.reader.personalInboxBinding(try keys) else {
                throw FreshCoreError("personal_inbox_binding_missing")
            }
            // A runtime pinned for a different agent never carries over to a newly assigned one.
            let desiredRuntime = try Self.validatedRuntimeKind(runtimeKind)
                ?? (assignedCosNpub == nil || current.assignedCosNpub == assignedCosNpub ? current.runtimeKind : nil)
            let cosChanged: Bool
            if let assignedCosNpub {
                cosChanged = current.assignedCosNpub != assignedCosNpub || (runtimeKind != nil && current.runtimeKind != desiredRuntime)
            } else {
                cosChanged = reconcileUnassigned && current.assignedCosNpub != nil
            }
            if cosChanged {
                return try await reassignChiefOfStaff(
                    newCosNpub: assignedCosNpub,
                    newCosDisplayName: assignedCosDisplayName,
                    runtimeKind: assignedCosNpub != nil ? desiredRuntime : nil
                )
            }
            return current
        }

        let existingScope = try await rowOrNullOn404(table: "scopes", key: scopeId)
        if existingScope == nil || existingScope?.deleted == true {
            let members = try await app.authority()["members"]?.values ?? []
            guard let me = members.first(where: { $0["npub"]?.text == boundary.signerNpub }) else {
                throw FreshCoreError("fresh_actor_unavailable", status: 403)
            }
            let role = me["role"]?.text ?? ""
            if ["owner", "admin", "manager"].contains(role) {
                _ = try await provisionSharedInboxScope()
            } else {
                throw FreshCoreError("inbox_scope_not_provisioned", status: 404)
            }
        }
        return try await provisionPersonalInbox(
            assignedCosNpub: assignedCosNpub,
            assignedCosDisplayName: assignedCosDisplayName,
            runtimeKind: assignedCosNpub != nil ? runtimeKind : nil
        )
    }

    /// Assigns, changes, or unassigns the Personal Inbox Chief of Staff using generic directory authority and `inbox_bindings`.
    public func assignChiefOfStaff(
        agentNpub: String?,
        displayName: String?,
        runtimeKind: String?
    ) async throws -> PersonalInboxBinding {
        try await ensureProvisioned(
            assignedCosNpub: agentNpub,
            assignedCosDisplayName: displayName,
            runtimeKind: agentNpub != nil ? runtimeKind : nil,
            reconcileUnassigned: agentNpub == nil
        )
    }

    /// Targeted Personal Inbox sync: fetches ONLY this viewer's private `Inbox > <npub>` tables and capture messages,
    /// projecting them directly into `LocalStore` without triggering any broad workspace refresh.
    public func syncInbox(
        assignedCosNpub: String? = nil,
        assignedCosDisplayName: String? = nil,
        runtimeKind: String? = nil,
        provisionIfMissing: Bool = false,
        reconcileUnassigned: Bool = false
    ) async throws -> SyncResult {
        let channelId = try CoreCanonicalIds.personalInboxChannel(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)
        let bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: boundary.workspaceId, app: boundary.appNpub, ownerNpub: boundary.signerNpub)

        let liveBinding: PersonalInboxBinding?
        if provisionIfMissing || assignedCosNpub != nil || reconcileUnassigned {
            liveBinding = try await ensureProvisioned(
                assignedCosNpub: assignedCosNpub,
                assignedCosDisplayName: assignedCosDisplayName,
                runtimeKind: runtimeKind,
                reconcileUnassigned: reconcileUnassigned
            )
        } else if let existing = try await rowOrNullOn404(table: "inbox_bindings", key: bindingId), !existing.deleted {
            try await requireOwnInbox(bindingRow: existing.row)
            try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: "inbox_bindings", row: existing.row)
            liveBinding = try await store.reader.personalInboxBinding(try keys)
        } else {
            liveBinding = nil
        }

        guard liveBinding != nil else {
            return SyncResult(binding: nil, captureCount: 0, proposalCount: 0)
        }

        var captureCount = 0
        var proposalCount = 0
        for table in [
            "inbox_bindings",
            "capture_items",
            "capture_preparations",
            "capture_proposals",
            "proposal_options",
            "capture_selections",
            "capture_handoffs",
        ] {
            let rows = try await app.queryRows(table: table, column: "container_id", equals: .string(channelId))
            for entry in rows {
                try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: table, row: entry.row)
                if table == "capture_items" && !entry.deleted { captureCount += 1 }
                if table == "capture_proposals" && !entry.deleted { proposalCount += 1 }
            }
        }
        let inboxMessages = try await app.queryRows(table: "messages", column: "container_id", equals: .string(channelId))
        for entry in inboxMessages where !entry.deleted {
            if let body = entry.row["body"]?.text {
                try await store.writer.upsertPersonalInboxSourceMessage(workspaceId: boundary.workspaceId, messageId: entry.id, body: body)
            }
        }
        return SyncResult(
            binding: try await store.reader.personalInboxBinding(try keys),
            captureCount: captureCount,
            proposalCount: proposalCount
        )
    }

    /// Durably drains persisted Personal Inbox outbox entries in FIFO order using their EXACT persisted `operationId`
    /// and payload (replaying frozen `client_mutation_id` receipts first; never inventing new IDs on retry/reconnect).
    /// Automatically provisions the viewer's private Inbox before the first capture/selection flush.
    @discardableResult
    public func drainOutbox(
        assignedCosNpub: String? = nil,
        assignedCosDisplayName: String? = nil,
        runtimeKind: String? = nil,
        includeFailed: Bool = false,
        onlyCaptureItemId: String? = nil, verify: (@Sendable () async throws -> Void)? = nil
    ) async throws -> DrainResult {
        try await store.writer.resetInterruptedPersonalInboxOutbox()
        let pending = try await store.reader.retryablePersonalInboxOutbox(
            workspaceId: boundary.workspaceId,
            includeFailed: includeFailed,
            captureItemId: onlyCaptureItemId
        )
        if pending.isEmpty { return DrainResult(flushedCount: 0, remainingCount: 0, lastError: nil) }

        var flushed = 0
        var lastError: String?
        if verify == nil {
            _ = try await ensureProvisioned(
                assignedCosNpub: assignedCosNpub,
                assignedCosDisplayName: assignedCosDisplayName,
                runtimeKind: runtimeKind
            )
        }
        for item in pending {
            let captureBinding: PersonalInboxBinding?
            if let verify {
                try await requireBoundary()
                guard let row = try await rowOrNullOn404(table: "inbox_bindings", key: keys.bindingId),
                      !row.deleted, row.row["assigned_cos_npub"]?.text == assignedCosNpub else {
                    throw PersonalInboxValidationError("personal_chief_changed")
                }
                try await requireOwnInbox(bindingRow: row.row)
                try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: "inbox_bindings", row: row.row)
                guard let binding = try await store.reader.personalInboxBinding(try keys),
                      binding.assignedCosNpub == assignedCosNpub else {
                    throw PersonalInboxValidationError("personal_chief_changed")
                }
                captureBinding = binding
                try await verify()
            } else {
                captureBinding = try await store.reader.personalInboxBinding(try keys)
            }
            try await store.writer.updatePersonalInboxOutboxState(workspaceId: boundary.workspaceId, operationId: item.operationId, state: "submitting")
            let intentId = item.kind == "capture" ? "inbox-capture:\(item.operationId)"
                : item.kind == "retry" ? "inbox-retry:\(item.operationId)" : "inbox-select:\(item.operationId)"
            do {
                if let replayed = try await operations.mutations.replay(intentId: intentId) {
                    try await projectTransactionRows(replayed)
                    try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: item.operationId)
                    flushed += 1
                    continue
                }
                switch item.kind {
                case "capture":
                    guard let payload = try? CoreJSON.parse(Data(item.payloadJson.utf8)),
                          let rawText = payload["raw_text"]?.text, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw PersonalInboxValidationError("invalid_outbox_capture_payload")
                    }
                    let capturedAt = payload["captured_at"]?.text ?? item.createdAt
                    let attachments = payload["attachments"]?.values ?? []
                    _ = try await submitCapture(rawText: rawText, operationId: item.operationId, attachments: attachments, capturedAt: capturedAt, binding: captureBinding)
                    flushed += 1

                case "selection":
                    guard let envelope = PersonalInboxProtocol.decodeSelectionOutboxPayload(item.payloadJson) else {
                        throw PersonalInboxValidationError("invalid_outbox_selection_payload")
                    }
                    _ = try await executeOptionSelection(
                        capture: envelope.capture,
                        proposal: envelope.proposal,
                        option: envelope.option,
                        operationId: item.operationId
                    )
                    flushed += 1

                case "retry":
                    let payload = try? CoreJSON.parse(Data(item.payloadJson.utf8))
                    _ = try await retryPreparation(captureItemId: payload?["capture_item_id"]?.text ?? item.captureItemId,
                                                   fromGeneration: PersonalInboxProtocol.flexibleInt64(payload?["processing_generation"]) ?? item.processingGeneration,
                                                   operationId: item.operationId)
                    flushed += 1

                default:
                    try await store.writer.updatePersonalInboxOutboxState(
                        workspaceId: boundary.workspaceId,
                        operationId: item.operationId,
                        state: "failed",
                        errorCode: "unknown_outbox_kind",
                        errorMessage: "Unsupported outbox kind: \(item.kind)"
                    )
                }
            } catch let err as FreshCoreError {
                if item.kind == "retry" && err.status == 409 && err.code == "row_conflict" {
                    // The capture changed concurrently (another device advanced it): reconcile server truth, never advance twice.
                    try await reconcileAfterSettled(assignedCosNpub: assignedCosNpub, assignedCosDisplayName: assignedCosDisplayName, runtimeKind: runtimeKind)
                    try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: item.operationId)
                } else if item.kind == "selection" && err.status == 409 && err.code == "capture_already_processed" {
                    // Already processed (e.g. from another device); reconcile server truth and clear stale local outbox
                    try await reconcileAfterSettled(assignedCosNpub: assignedCosNpub, assignedCosDisplayName: assignedCosDisplayName, runtimeKind: runtimeKind)
                    try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: item.operationId)
                } else {
                    let transient = (err.status ?? 0) >= 500 || err.status == 408 || err.status == 429
                    let nextState = transient ? "uncertain" : "failed"
                    lastError = err.localizedDescription
                    try await store.writer.updatePersonalInboxOutboxState(
                        workspaceId: boundary.workspaceId,
                        operationId: item.operationId,
                        state: nextState,
                        errorCode: err.code,
                        errorMessage: lastError
                    )
                    if transient { break }
                }
            } catch let err as PersonalInboxValidationError where item.kind == "retry" && err.code == "retry_not_needed" {
                // Already moved on (another device, or preparing/ready): refresh, never a second attempt.
                try await reconcileAfterSettled(assignedCosNpub: assignedCosNpub, assignedCosDisplayName: assignedCosDisplayName, runtimeKind: runtimeKind)
                try await store.writer.completePersonalInboxOutbox(workspaceId: boundary.workspaceId, operationId: item.operationId)
            } catch let err as PersonalInboxValidationError {
                lastError = err.message
                try await store.writer.updatePersonalInboxOutboxState(
                    workspaceId: boundary.workspaceId,
                    operationId: item.operationId,
                    state: "failed",
                    errorCode: err.code,
                    errorMessage: lastError
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Network/transport failure: preserve exact operationId as uncertain for automatic retry on reconnect
                lastError = error.localizedDescription
                try await store.writer.updatePersonalInboxOutboxState(
                    workspaceId: boundary.workspaceId,
                    operationId: item.operationId,
                    state: "uncertain",
                    errorCode: String(describing: type(of: error)),
                    errorMessage: "Saved locally; will retry automatically when connected."
                )
                break
            }
        }

        let remaining = try await store.reader.retryablePersonalInboxOutbox(
            workspaceId: boundary.workspaceId,
            includeFailed: includeFailed,
            captureItemId: onlyCaptureItemId
        ).count
        return DrainResult(flushedCount: flushed, remainingCount: remaining, lastError: lastError)
    }

    /// Refreshes server truth after an operation was settled elsewhere. A failed refresh is not fatal (the sender reads
    /// the Inbox again on its next pass); cancellation always propagates.
    private func reconcileAfterSettled(assignedCosNpub: String?, assignedCosDisplayName: String?, runtimeKind: String?) async throws {
        do { _ = try await syncInbox() }
        catch { if error is CancellationError || Task.isCancelled { throw CancellationError() } }
    }

    /// Convenience alias for draining queued/uncertain outbox entries on reconnect/activation.
    public func flushPendingOutbox() async throws {
        _ = try await drainOutbox(includeFailed: false, onlyCaptureItemId: nil)
    }

    private func signKind33358(recordId: String, channelId: String, threadId: String, body: String) async throws -> NostrEvent {
        try await app.requireBoundary()
        let tags = [
            ["protocol", MessageInstructionSignature.protocolName],
            ["workspace_id", boundary.workspaceId],
            ["app_npub", boundary.appNpub],
            ["record_id", recordId],
            ["channel_id", channelId],
            ["thread_id", threadId],
            ["body_sha256", SHA256Hex.of(body)],
        ]
        let event = try await app.backend.signer.sign(
            NostrEventTemplate(kind: 33358, tags: tags, content: body, createdAt: Int(Date().timeIntervalSince1970))
        )
        try await app.requireBoundary()
        guard NostrKeys.npub(publicKeyHex: event.pubkey) == boundary.signerNpub else {
            throw FreshCoreError("identity_changed")
        }
        return event
    }

    private func signatureOp(messageId: String, channelId: String, threadId: String, event: NostrEvent, revision: Int64) throws -> CoreJSON {
        try operations.insert("message_signatures", id: stable("sig", event.id), data: [
            "message_id": .string(messageId),
            "message_row_version": .string(String(revision)),
            "event_id": .string(event.id),
            "signer_pubkey": .string(event.pubkey),
            "signature_hex": .string(event.sig),
            "event_kind": .integer(Int64(event.kind)),
            "signed_at_seconds": .string(String(event.created_at)),
            "body_sha256": .string(SHA256Hex.of(event.content)),
            "signed_workspace_id": .string(boundary.workspaceId),
            "signed_channel_id": .string(channelId),
            "signed_thread_id": .string(threadId),
        ], container: channelId)
    }

    private func projectTransactionRows(_ result: CoreJSON) async throws {
        let entries = result["results"]?.values ?? []
        for entry in entries {
            guard let table = entry["table"]?.text, let row = entry["row"] else { continue }
            if personalInboxCoreTables.contains(table) {
                try await store.writer.upsertPersonalInboxRow(workspaceId: boundary.workspaceId, table: table, row: row)
            } else if table == "messages", let msgId = row["id"]?.text, let body = row["body"]?.text {
                try await store.writer.upsertPersonalInboxSourceMessage(workspaceId: boundary.workspaceId, messageId: msgId, body: body)
            }
        }
    }
}
