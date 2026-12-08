import Foundation

public let personalInboxContract = "org.ambulando.personal-inbox.v1"
public let personalInboxContractVersion = 1
public let personalInboxSkillVersion = "processing-inbox.v1"

public let supportedInboxActionKinds: Set<String> = [
    "send_channel_message",
    "send_cos_dm_thread",
    "archive_capture",
]

public let personalInboxCoreTables: Set<String> = [
    "inbox_bindings",
    "capture_items",
    "capture_preparations",
    "capture_proposals",
    "proposal_options",
    "capture_selections",
    "capture_handoffs",
]

/// The viewer's canonical Inbox identities in one workspace. Local reads accept only these rows, so a readable foreign
/// binding or capture synced into the partition can never become this viewer's Inbox.
public struct PersonalInboxKeys: Sendable, Equatable, Hashable {
    public let workspaceId: String
    public let scopeId: String
    public let bindingId: String
    public let channelId: String
    public init(workspaceId: String, appNpub: String, ownerNpub: String) throws {
        self.workspaceId = workspaceId
        scopeId = try CoreCanonicalIds.personalInboxScope(workspace: workspaceId, app: appNpub)
        bindingId = try CoreCanonicalIds.personalInboxBinding(workspace: workspaceId, app: appNpub, ownerNpub: ownerNpub)
        channelId = try CoreCanonicalIds.personalInboxChannel(workspace: workspaceId, app: appNpub, ownerNpub: ownerNpub)
    }
    public init(boundary: WorkspaceBoundary) throws {
        try self.init(workspaceId: boundary.workspaceId, appNpub: boundary.appNpub, ownerNpub: boundary.signerNpub)
    }
}

public struct PersonalInboxValidationError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(_ code: String, message: String? = nil) {
        self.code = code
        self.message = message ?? code
    }

    public var errorDescription: String? { message }
}

public struct PersonalInboxMention: Sendable, Equatable, Hashable, Codable {
    public let type: String
    public let npub: String
    public let label: String

    public init(type: String, npub: String, label: String) {
        self.type = type
        self.npub = npub
        self.label = label
    }
}

public struct PersonalInboxBinding: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let ownerActorId: String
    public let ownerNpub: String
    public let inboxScopeId: String?
    public let assignedCosActorId: String?
    public let assignedCosNpub: String?
    public let assignedCosDisplayName: String?
    public let assignmentRevision: Int64
    public let runtimeKind: String?
    public let skillVersion: String
    public let contractVersion: Int
    public let provisioningState: String
    public let rowVersion: Int64

    public init(
        id: String,
        workspaceId: String,
        channelId: String,
        ownerActorId: String,
        ownerNpub: String,
        inboxScopeId: String?,
        assignedCosActorId: String?,
        assignedCosNpub: String?,
        assignedCosDisplayName: String?,
        assignmentRevision: Int64,
        runtimeKind: String?,
        skillVersion: String,
        contractVersion: Int,
        provisioningState: String,
        rowVersion: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.channelId = channelId
        self.ownerActorId = ownerActorId
        self.ownerNpub = ownerNpub
        self.inboxScopeId = inboxScopeId
        self.assignedCosActorId = assignedCosActorId
        self.assignedCosNpub = assignedCosNpub
        self.assignedCosDisplayName = assignedCosDisplayName
        self.assignmentRevision = assignmentRevision
        self.runtimeKind = runtimeKind
        self.skillVersion = skillVersion
        self.contractVersion = contractVersion
        self.provisioningState = provisioningState
        self.rowVersion = rowVersion
    }
}

public struct PersonalInboxCapture: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let sourceMessageId: String
    public let sourceThreadId: String
    public let sourceRowVersion: Int64
    public let capturedAt: String
    public let processingGeneration: Int64
    public let disposition: String
    public let activeProposalId: String?
    public let activeSelectionId: String?
    public let activeHandoffId: String?
    public let processedAt: String?
    public let rowVersion: Int64
    public let localBody: String?
    public let localAttachmentsJson: String
    public let isPendingLocal: Bool

    public init(
        id: String,
        workspaceId: String,
        channelId: String,
        sourceMessageId: String,
        sourceThreadId: String,
        sourceRowVersion: Int64,
        capturedAt: String,
        processingGeneration: Int64,
        disposition: String,
        activeProposalId: String?,
        activeSelectionId: String?,
        activeHandoffId: String?,
        processedAt: String?,
        rowVersion: Int64,
        localBody: String? = nil,
        localAttachmentsJson: String = "[]",
        isPendingLocal: Bool = false
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.channelId = channelId
        self.sourceMessageId = sourceMessageId
        self.sourceThreadId = sourceThreadId
        self.sourceRowVersion = sourceRowVersion
        self.capturedAt = capturedAt
        self.processingGeneration = processingGeneration
        self.disposition = disposition
        self.activeProposalId = activeProposalId
        self.activeSelectionId = activeSelectionId
        self.activeHandoffId = activeHandoffId
        self.processedAt = processedAt
        self.rowVersion = rowVersion
        self.localBody = localBody
        self.localAttachmentsJson = localAttachmentsJson
        self.isPendingLocal = isPendingLocal
    }
}

public struct PersonalInboxPreparation: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let captureItemId: String
    public let processingGeneration: Int64
    public let sourceRowVersion: Int64
    public let assignmentRevision: Int64
    public let createdByActorId: String
    public let assignedProducerActorId: String
    public let assignedProducerNpub: String
    public let runtimeKind: String
    public let status: String
    public let attemptOperationId: String
    public let leaseExpiresAt: String
    public let proposalId: String?
    public let errorCode: String?
    public let errorMessage: String?
    public let coverageJson: String
    public let rowVersion: Int64

    public init(
        id: String,
        workspaceId: String,
        captureItemId: String,
        processingGeneration: Int64,
        sourceRowVersion: Int64,
        assignmentRevision: Int64,
        createdByActorId: String,
        assignedProducerActorId: String,
        assignedProducerNpub: String,
        runtimeKind: String,
        status: String,
        attemptOperationId: String,
        leaseExpiresAt: String,
        proposalId: String?,
        errorCode: String?,
        errorMessage: String?,
        coverageJson: String,
        rowVersion: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.captureItemId = captureItemId
        self.processingGeneration = processingGeneration
        self.sourceRowVersion = sourceRowVersion
        self.assignmentRevision = assignmentRevision
        self.createdByActorId = createdByActorId
        self.assignedProducerActorId = assignedProducerActorId
        self.assignedProducerNpub = assignedProducerNpub
        self.runtimeKind = runtimeKind
        self.status = status
        self.attemptOperationId = attemptOperationId
        self.leaseExpiresAt = leaseExpiresAt
        self.proposalId = proposalId
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.coverageJson = coverageJson
        self.rowVersion = rowVersion
    }
}

public struct PersonalInboxOption: Sendable, Equatable, Identifiable {
    public let id: String
    public let proposalId: String
    public let optionKey: String
    public let presentationOrder: Int
    public let isRecommendation: Bool
    public let isChatHandoff: Bool
    public let label: String
    public let rationale: String?
    public let actionKind: String
    public let payloadVersion: Int
    public let destinationScopeId: String?
    public let destinationChannelId: String?
    public let destinationThreadId: String?
    public let destinationLabel: String
    public let preparedBody: String
    public let preparedMentions: [PersonalInboxMention]
    public let actionPayloadJson: String
    public let referencedSourcesJson: String
    public let preconditionsJson: String

    public var isSupportedPayload: Bool {
        payloadVersion == 1 && supportedInboxActionKinds.contains(actionKind)
    }

    public init(
        id: String,
        proposalId: String,
        optionKey: String,
        presentationOrder: Int,
        isRecommendation: Bool,
        isChatHandoff: Bool,
        label: String,
        rationale: String?,
        actionKind: String,
        payloadVersion: Int,
        destinationScopeId: String?,
        destinationChannelId: String?,
        destinationThreadId: String?,
        destinationLabel: String,
        preparedBody: String,
        preparedMentions: [PersonalInboxMention],
        actionPayloadJson: String,
        referencedSourcesJson: String,
        preconditionsJson: String
    ) {
        self.id = id
        self.proposalId = proposalId
        self.optionKey = optionKey
        self.presentationOrder = presentationOrder
        self.isRecommendation = isRecommendation
        self.isChatHandoff = isChatHandoff
        self.label = label
        self.rationale = rationale
        self.actionKind = actionKind
        self.payloadVersion = payloadVersion
        self.destinationScopeId = destinationScopeId
        self.destinationChannelId = destinationChannelId
        self.destinationThreadId = destinationThreadId
        self.destinationLabel = destinationLabel
        self.preparedBody = preparedBody
        self.preparedMentions = preparedMentions
        self.actionPayloadJson = actionPayloadJson
        self.referencedSourcesJson = referencedSourcesJson
        self.preconditionsJson = preconditionsJson
    }
}

public struct PersonalInboxProposal: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let captureItemId: String
    public let processingGeneration: Int64
    public let sourceMessageId: String
    public let sourceRowVersion: Int64
    public let assignmentRevision: Int64
    public let createdByActorId: String
    public let preparingActorNpub: String
    public let contractVersion: Int
    public let skillVersion: String
    public let interpretation: String
    public let commentaryMessageId: String?
    public let topicsEvidenceJson: String
    public let coverageGapsJson: String
    public let contentSha256: String
    public let options: [PersonalInboxOption]

    public init(
        id: String,
        workspaceId: String,
        captureItemId: String,
        processingGeneration: Int64,
        sourceMessageId: String,
        sourceRowVersion: Int64,
        assignmentRevision: Int64,
        createdByActorId: String,
        preparingActorNpub: String,
        contractVersion: Int,
        skillVersion: String,
        interpretation: String,
        commentaryMessageId: String?,
        topicsEvidenceJson: String,
        coverageGapsJson: String,
        contentSha256: String,
        options: [PersonalInboxOption]
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.captureItemId = captureItemId
        self.processingGeneration = processingGeneration
        self.sourceMessageId = sourceMessageId
        self.sourceRowVersion = sourceRowVersion
        self.assignmentRevision = assignmentRevision
        self.createdByActorId = createdByActorId
        self.preparingActorNpub = preparingActorNpub
        self.contractVersion = contractVersion
        self.skillVersion = skillVersion
        self.interpretation = interpretation
        self.commentaryMessageId = commentaryMessageId
        self.topicsEvidenceJson = topicsEvidenceJson
        self.coverageGapsJson = coverageGapsJson
        self.contentSha256 = contentSha256
        self.options = options
    }
}

public struct PersonalInboxSelection: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let captureItemId: String
    public let processingGeneration: Int64
    public let proposalId: String?
    public let proposalContentSha256: String?
    public let optionId: String?
    public let optionKey: String
    public let selectionKind: String
    public let operationId: String
    public let destinationChannelId: String?
    public let destinationThreadId: String?
    public let destinationMessageId: String?
    public let selectedOutgoingBody: String?
    public let selectedMentionsJson: String
    public let signedInstructionEventJson: String?
    public let outgoingBodySha256: String?
    public let signedEventId: String?
    public let selectedAt: String

    public init(
        id: String,
        workspaceId: String,
        captureItemId: String,
        processingGeneration: Int64,
        proposalId: String?,
        proposalContentSha256: String?,
        optionId: String?,
        optionKey: String,
        selectionKind: String,
        operationId: String,
        destinationChannelId: String?,
        destinationThreadId: String?,
        destinationMessageId: String?,
        selectedOutgoingBody: String?,
        selectedMentionsJson: String,
        signedInstructionEventJson: String?,
        outgoingBodySha256: String?,
        signedEventId: String?,
        selectedAt: String
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.captureItemId = captureItemId
        self.processingGeneration = processingGeneration
        self.proposalId = proposalId
        self.proposalContentSha256 = proposalContentSha256
        self.optionId = optionId
        self.optionKey = optionKey
        self.selectionKind = selectionKind
        self.operationId = operationId
        self.destinationChannelId = destinationChannelId
        self.destinationThreadId = destinationThreadId
        self.destinationMessageId = destinationMessageId
        self.selectedOutgoingBody = selectedOutgoingBody
        self.selectedMentionsJson = selectedMentionsJson
        self.signedInstructionEventJson = signedInstructionEventJson
        self.outgoingBodySha256 = outgoingBodySha256
        self.signedEventId = signedEventId
        self.selectedAt = selectedAt
    }
}

public struct PersonalInboxHandoff: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let captureItemId: String
    public let selectionId: String
    public let operationId: String
    public let actionKind: String
    public let status: String
    public let destinationScopeId: String?
    public let destinationChannelId: String?
    public let destinationThreadId: String?
    public let destinationMessageId: String?
    public let destinationRecordType: String?
    public let destinationRecordId: String?
    public let destinationLabel: String
    public let signedEventId: String?
    public let errorCode: String?
    public let errorMessage: String?
    public let completedAt: String?
    public let rowVersion: Int64

    public init(
        id: String,
        workspaceId: String,
        captureItemId: String,
        selectionId: String,
        operationId: String,
        actionKind: String,
        status: String,
        destinationScopeId: String?,
        destinationChannelId: String?,
        destinationThreadId: String?,
        destinationMessageId: String?,
        destinationRecordType: String?,
        destinationRecordId: String?,
        destinationLabel: String,
        signedEventId: String?,
        errorCode: String?,
        errorMessage: String?,
        completedAt: String?,
        rowVersion: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.captureItemId = captureItemId
        self.selectionId = selectionId
        self.operationId = operationId
        self.actionKind = actionKind
        self.status = status
        self.destinationScopeId = destinationScopeId
        self.destinationChannelId = destinationChannelId
        self.destinationThreadId = destinationThreadId
        self.destinationMessageId = destinationMessageId
        self.destinationRecordType = destinationRecordType
        self.destinationRecordId = destinationRecordId
        self.destinationLabel = destinationLabel
        self.signedEventId = signedEventId
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.completedAt = completedAt
        self.rowVersion = rowVersion
    }
}

public struct PersonalInboxOutboxItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceId: String
    public let kind: String // "capture" | "selection"
    public let captureItemId: String
    public let processingGeneration: Int64
    public let operationId: String
    public let payloadJson: String
    public let state: String // "queued" | "submitting" | "uncertain" | "failed"
    public let errorCode: String?
    public let errorMessage: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        workspaceId: String,
        kind: String,
        captureItemId: String,
        processingGeneration: Int64,
        operationId: String,
        payloadJson: String,
        state: String,
        errorCode: String?,
        errorMessage: String?,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.kind = kind
        self.captureItemId = captureItemId
        self.processingGeneration = processingGeneration
        self.operationId = operationId
        self.payloadJson = payloadJson
        self.state = state
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum PreparationDisplayState: String, Sendable, Equatable {
    case unassigned
    case awaiting
    case preparing
    case ready
    case submitting
    case failed
    case expired
}

public struct PersonalInboxCard: Sendable, Equatable, Identifiable {
    public var id: String { capture.id }
    public let capture: PersonalInboxCapture
    public let sourceBody: String
    public let attachmentsSummary: [String]
    public let preparationState: PreparationDisplayState
    public let preparationError: String?
    public let proposal: PersonalInboxProposal?
    public let selection: PersonalInboxSelection?
    public let handoff: PersonalInboxHandoff?
    public let isPendingOffline: Bool
    public let coverageGaps: [String]

    public init(
        capture: PersonalInboxCapture,
        sourceBody: String,
        attachmentsSummary: [String],
        preparationState: PreparationDisplayState,
        preparationError: String?,
        proposal: PersonalInboxProposal?,
        selection: PersonalInboxSelection?,
        handoff: PersonalInboxHandoff?,
        isPendingOffline: Bool,
        coverageGaps: [String]
    ) {
        self.capture = capture
        self.sourceBody = sourceBody
        self.attachmentsSummary = attachmentsSummary
        self.preparationState = preparationState
        self.preparationError = preparationError
        self.proposal = proposal
        self.selection = selection
        self.handoff = handoff
        self.isPendingOffline = isPendingOffline
        self.coverageGaps = coverageGaps
    }
}

public enum PersonalInboxProtocol {
    public static func isValidUUID(_ value: String) -> Bool {
        let lower = value.lowercased()
        guard lower.count == 36, UUID(uuidString: lower)?.uuidString.lowercased() == lower else { return false }
        return true
    }

    public static func canonicalProposalDigest(
        captureItemId: String,
        processingGeneration: String,
        sourceMessageId: String,
        sourceRowVersion: String,
        assignmentRevision: String,
        contractVersion: Int,
        skillVersion: String,
        interpretation: String,
        topicsEvidence: [CoreJSON],
        coverageGaps: [CoreJSON],
        options: [PersonalInboxOption]
    ) -> String {
        let sortedOptions: [CoreJSON] = options.sorted { $0.presentationOrder < $1.presentationOrder }.map { o in
            CoreJSON.object([
                "action_kind": .string(o.actionKind),
                "action_payload": parseObjectOrEmpty(o.actionPayloadJson),
                "destination_channel_id": o.destinationChannelId.map(CoreJSON.string) ?? .null,
                "destination_label": .string(o.destinationLabel),
                "destination_scope_id": o.destinationScopeId.map(CoreJSON.string) ?? .null,
                "destination_thread_id": o.destinationThreadId.map(CoreJSON.string) ?? .null,
                "is_chat_handoff": .bool(o.isChatHandoff),
                "is_recommendation": .bool(o.isRecommendation),
                "label": .string(o.label),
                "option_key": .string(o.optionKey),
                "payload_version": .integer(Int64(o.payloadVersion)),
                "preconditions": parseObjectOrEmpty(o.preconditionsJson),
                "prepared_body": .string(o.preparedBody),
                "prepared_mentions": .array(o.preparedMentions.map { m in
                    .object([
                        "label": .string(m.label),
                        "npub": .string(m.npub),
                        "type": .string(m.type),
                    ])
                }),
                "presentation_order": .integer(Int64(o.presentationOrder)),
                "rationale": o.rationale.map(CoreJSON.string) ?? .null,
                "referenced_sources": parseArrayOrEmpty(o.referencedSourcesJson),
            ])
        }
        let payload = CoreJSON.object([
            "assignment_revision": .string(assignmentRevision),
            "capture_item_id": .string(captureItemId),
            "contract_version": .integer(Int64(contractVersion)),
            "coverage_gaps": .array(coverageGaps),
            "interpretation": .string(interpretation),
            "options": .array(sortedOptions),
            "processing_generation": .string(processingGeneration),
            "skill_version": .string(skillVersion),
            "source_message_id": .string(sourceMessageId),
            "source_row_version": .string(sourceRowVersion),
            "topics_evidence": .array(topicsEvidence),
        ])
        guard let bytes = try? payload.canonicalData() else { return "" }
        return SHA256Hex.of(bytes)
    }

    public static func canonicalProposalDigest(_ proposal: PersonalInboxProposal) -> String {
        canonicalProposalDigest(
            captureItemId: proposal.captureItemId,
            processingGeneration: String(proposal.processingGeneration),
            sourceMessageId: proposal.sourceMessageId,
            sourceRowVersion: String(proposal.sourceRowVersion),
            assignmentRevision: String(proposal.assignmentRevision),
            contractVersion: proposal.contractVersion,
            skillVersion: proposal.skillVersion,
            interpretation: proposal.interpretation,
            topicsEvidence: parseArrayValuesOrEmpty(proposal.topicsEvidenceJson),
            coverageGaps: parseArrayValuesOrEmpty(proposal.coverageGapsJson),
            options: proposal.options
        )
    }

    public static func validateProposalJSON(_ root: CoreJSON) throws -> PersonalInboxProposal {
        guard let obj = root.fields else {
            throw PersonalInboxValidationError("invalid_proposal_object")
        }
        let contractVersion: Int
        if let rawVer = obj["contract_version"] {
            guard let v = rawVer.number else { throw PersonalInboxValidationError("unsupported_contract_version") }
            contractVersion = Int(v)
        } else {
            contractVersion = personalInboxContractVersion
        }
        guard contractVersion == personalInboxContractVersion else {
            throw PersonalInboxValidationError("unsupported_contract_version")
        }

        let skillVersion: String
        if let rawSkill = obj["skill_version"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSkill.isEmpty, rawSkill.count <= 64 {
            skillVersion = rawSkill
        } else {
            skillVersion = personalInboxSkillVersion
        }

        guard let captureItemId = obj["capture_item_id"]?.text?.lowercased(), isValidUUID(captureItemId) else {
            throw PersonalInboxValidationError("invalid_capture_item_id")
        }
        guard let processingGen = flexibleInt64(obj["processing_generation"]), processingGen >= 0 else {
            throw PersonalInboxValidationError("invalid_processing_generation")
        }
        guard let sourceMessageId = obj["source_message_id"]?.text?.lowercased(), isValidUUID(sourceMessageId) else {
            throw PersonalInboxValidationError("invalid_source_message_id")
        }
        guard let sourceRowVersion = flexibleInt64(obj["source_row_version"]), sourceRowVersion >= 0 else {
            throw PersonalInboxValidationError("invalid_source_row_version")
        }
        guard let assignmentRev = flexibleInt64(obj["assignment_revision"]), assignmentRev >= 0 else {
            throw PersonalInboxValidationError("invalid_assignment_revision")
        }
        guard let interpretation = obj["interpretation"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !interpretation.isEmpty, interpretation.count <= 2048 else {
            throw PersonalInboxValidationError("invalid_interpretation")
        }

        let topicsEvidence = obj["topics_evidence"]?.values ?? []
        let coverageGaps = obj["coverage_gaps"]?.values ?? []
        guard let rawOptions = obj["options"]?.values, (1...8).contains(rawOptions.count) else {
            throw PersonalInboxValidationError("invalid_proposal_options")
        }

        var seenKeys = Set<String>()
        var seenOrders = Set<Int>()
        var options: [PersonalInboxOption] = []
        options.reserveCapacity(rawOptions.count)

        for raw in rawOptions {
            guard let o = raw.fields else { throw PersonalInboxValidationError("invalid_proposal_options") }
            let payloadVersion = Int(flexibleInt64(o["payload_version"]) ?? 1)
            guard payloadVersion == 1 else {
                throw PersonalInboxValidationError("unsupported_payload_version")
            }
            let actionKind = o["action_kind"]?.text ?? ""
            guard supportedInboxActionKinds.contains(actionKind) else {
                throw PersonalInboxValidationError("unsupported_action_kind")
            }
            guard let optionKey = o["option_key"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !optionKey.isEmpty, optionKey.count <= 64 else {
                throw PersonalInboxValidationError("invalid_option_key")
            }
            guard seenKeys.insert(optionKey).inserted else {
                throw PersonalInboxValidationError("duplicate_option_key")
            }
            guard let rawOrder = flexibleInt64(o["presentation_order"]), (1...8).contains(Int(rawOrder)) else {
                throw PersonalInboxValidationError("invalid_presentation_order")
            }
            let order = Int(rawOrder)
            guard seenOrders.insert(order).inserted else {
                throw PersonalInboxValidationError("invalid_presentation_order")
            }
            guard let label = o["label"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty, label.count <= 256 else {
                throw PersonalInboxValidationError("invalid_option_label")
            }
            guard let destLabel = o["destination_label"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !destLabel.isEmpty, destLabel.count <= 256 else {
                throw PersonalInboxValidationError("invalid_destination_label")
            }
            guard let preparedBody = o["prepared_body"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !preparedBody.isEmpty, preparedBody.count <= 16000 else {
                throw PersonalInboxValidationError("invalid_prepared_body")
            }
            let isRec = o["is_recommendation"]?.flag == true
            let isChat = o["is_chat_handoff"]?.flag == true
            if isChat && actionKind != "send_cos_dm_thread" {
                throw PersonalInboxValidationError("invalid_chat_handoff_option")
            }

            let destScope: String?
            if let s = o["destination_scope_id"]?.text?.lowercased() {
                guard isValidUUID(s) else { throw PersonalInboxValidationError("invalid_destination_scope") }
                destScope = s
            } else { destScope = nil }

            let destChannel: String?
            if let s = o["destination_channel_id"]?.text?.lowercased() {
                guard isValidUUID(s) else { throw PersonalInboxValidationError("invalid_destination_channel") }
                destChannel = s
            } else { destChannel = nil }

            let destThread: String?
            if let s = o["destination_thread_id"]?.text?.lowercased() {
                guard isValidUUID(s) else { throw PersonalInboxValidationError("invalid_destination_thread") }
                destThread = s
            } else { destThread = nil }

            if actionKind == "send_channel_message" && destChannel == nil {
                throw PersonalInboxValidationError("destination_channel_required")
            }

            let mentions = try parseAndValidateMentions(body: preparedBody, raw: o["prepared_mentions"]?.values ?? [])
            let rationale = o["rationale"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let actionPayloadJson = encodeJSONString(o["action_payload"].flatMap { $0.fields != nil ? $0 : nil } ?? .object([:]))
            let referencedSourcesJson = encodeJSONString(o["referenced_sources"].flatMap { $0.values != nil ? $0 : nil } ?? .array([]))
            let preconditionsJson = encodeJSONString(o["preconditions"].flatMap { $0.fields != nil ? $0 : nil } ?? .object([:]))

            options.append(PersonalInboxOption(
                id: o["id"]?.text ?? optionKey,
                proposalId: obj["id"]?.text ?? "",
                optionKey: optionKey,
                presentationOrder: order,
                isRecommendation: isRec,
                isChatHandoff: isChat,
                label: label,
                rationale: rationale,
                actionKind: actionKind,
                payloadVersion: payloadVersion,
                destinationScopeId: destScope,
                destinationChannelId: destChannel,
                destinationThreadId: destThread,
                destinationLabel: destLabel,
                preparedBody: preparedBody,
                preparedMentions: mentions,
                actionPayloadJson: actionPayloadJson,
                referencedSourcesJson: referencedSourcesJson,
                preconditionsJson: preconditionsJson
            ))
        }

        options.sort { $0.presentationOrder < $1.presentationOrder }
        for (idx, opt) in options.enumerated() {
            if opt.presentationOrder != idx + 1 {
                throw PersonalInboxValidationError("non_contiguous_presentation_order")
            }
        }
        guard options.first?.isRecommendation == true else {
            throw PersonalInboxValidationError("option_1_must_be_recommendation")
        }
        guard options.contains(where: { $0.isChatHandoff && $0.actionKind == "send_cos_dm_thread" }) else {
            throw PersonalInboxValidationError("missing_chat_handoff_option")
        }

        let digest = canonicalProposalDigest(
            captureItemId: captureItemId,
            processingGeneration: String(processingGen),
            sourceMessageId: sourceMessageId,
            sourceRowVersion: String(sourceRowVersion),
            assignmentRevision: String(assignmentRev),
            contractVersion: contractVersion,
            skillVersion: skillVersion,
            interpretation: interpretation,
            topicsEvidence: topicsEvidence,
            coverageGaps: coverageGaps,
            options: options
        )

        return PersonalInboxProposal(
            id: obj["id"]?.text ?? "",
            workspaceId: obj["workspace_id"]?.text ?? "",
            captureItemId: captureItemId,
            processingGeneration: processingGen,
            sourceMessageId: sourceMessageId,
            sourceRowVersion: sourceRowVersion,
            assignmentRevision: assignmentRev,
            createdByActorId: obj["created_by_actor_id"]?.text ?? "",
            preparingActorNpub: obj["preparing_actor_npub"]?.text ?? "",
            contractVersion: contractVersion,
            skillVersion: skillVersion,
            interpretation: interpretation,
            commentaryMessageId: obj["commentary_message_id"]?.text,
            topicsEvidenceJson: encodeJSONString(.array(topicsEvidence)),
            coverageGapsJson: encodeJSONString(.array(coverageGaps)),
            contentSha256: digest,
            options: options
        )
    }

    public static func parseAndValidateMentions(body: String, raw: [CoreJSON]) throws -> [PersonalInboxMention] {
        var seen = Set<String>()
        var result: [PersonalInboxMention] = []
        result.reserveCapacity(raw.count)
        for item in raw {
            guard let m = item.fields,
                  let type = m["type"]?.text,
                  let npub = m["npub"]?.text,
                  let label = m["label"]?.text else {
                throw PersonalInboxValidationError("invalid_proposal_mentions")
            }
            guard (type == "agent" || type == "person"),
                  NostrKeys.isValidNpub(npub),
                  !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !label.contains(where: { $0 == "]" || $0 == "\n" || $0 == "\r" }) else {
                throw PersonalInboxValidationError("invalid_proposal_mentions")
            }
            guard seen.insert("\(type):\(npub)").inserted else {
                throw PersonalInboxValidationError("duplicate_proposal_mention")
            }
            let tag = "@[\(label)](mention:\(type):\(npub))"
            guard body.contains(tag) else {
                throw PersonalInboxValidationError("mention_tag_missing_from_body")
            }
            result.append(PersonalInboxMention(type: type, npub: npub, label: label))
        }
        return result
    }

    /// Authoritative client verification of server-stamped creator & assignment revision.
    /// Prevents foreign-contributor spoofed proposals and stale/regranted old-revision proposals
    /// from ever rendering or executing.
    public static func isTrustedProposal(
        _ proposal: PersonalInboxProposal,
        binding: PersonalInboxBinding?,
        capture: PersonalInboxCapture,
        memberNpubsByActorId: [String: String]
    ) -> Bool {
        guard let binding,
              let assignedActorId = binding.assignedCosActorId,
              let assignedNpub = binding.assignedCosNpub else {
            return false
        }
        guard proposal.createdByActorId == assignedActorId else { return false }
        guard let actualNpub = memberNpubsByActorId[proposal.createdByActorId],
              actualNpub == assignedNpub,
              proposal.preparingActorNpub == assignedNpub else {
            return false
        }
        guard proposal.assignmentRevision == binding.assignmentRevision else { return false }
        guard proposal.processingGeneration == capture.processingGeneration else { return false }
        guard proposal.sourceRowVersion == capture.sourceRowVersion else { return false }
        guard !proposal.options.isEmpty else { return false }
        return canonicalProposalDigest(proposal) == proposal.contentSha256
    }

    /// Whether the assigned CoS can receive this Inbox's captures: a chosen runtime and a verified, unarchived roster for
    /// that agent enrolled in the Inbox channel itself (an enrolment elsewhere is rejected by the host). Same rule as Android.
    public static func isRuntimeConnected(binding: PersonalInboxBinding?, agents: [WorkspaceAgentRecord]) -> Bool {
        guard let binding, let cos = binding.assignedCosNpub, binding.runtimeKind != nil else { return false }
        return enrolledAgentNpubs(workspaceId: binding.workspaceId, channelId: binding.channelId, agents: agents).contains(cos)
    }

    /// Agents with a verified, unarchived roster enrolled in this Inbox channel itself, independent of any binding.
    public static func enrolledAgentNpubs(workspaceId: String, channelId: String, agents: [WorkspaceAgentRecord]) -> Set<String> {
        Set(agents.compactMap { agent -> String? in
            guard !agent.archived, agent.workspaceId == workspaceId,
                  let raw = (try? JSONSerialization.jsonObject(with: agent.raw)) as? [String: Any],
                  raw["container_id"] as? String == channelId, raw["producer_resource_id"] as? String != nil,
                  agent.freshRuntimeVerified == true else { return nil }
            return raw["runtime_actor_npub"] as? String ?? agent.agentNpub
        })
    }

    /// Strict FIFO ordering: oldest original capture first, stable ID tie-breaker. Never reorders on prep state.
    public static func sortActiveCardsFIFO(_ cards: [PersonalInboxCard]) -> [PersonalInboxCard] {
        cards.sorted { a, b in
            if a.capture.capturedAt != b.capture.capturedAt {
                return a.capture.capturedAt < b.capture.capturedAt
            }
            return a.capture.id < b.capture.id
        }
    }

    /// Attaches canonical structured mention for the bound CoS without requiring the user to type @Rick.
    ///
    /// Authority contract: the structured `mentions` list is the only routing input, and it is ONLY the bound Chief of
    /// Staff (the default capture dispatch). Anything the user tagged while writing (people, agents, documents, tasks,
    /// threads, channels, scopes, files) stays in the signed body as a canonical `@[Label](mention:type:id)` token: it is
    /// context for the thought, never a request to run that agent. A Chief of Staff the user tagged by hand is not tagged twice.
    public static func buildCaptureMessagePayload(
        rawText: String,
        cosNpub: String?,
        cosDisplayName: String?
    ) -> (body: String, mentions: [PersonalInboxMention]) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cosNpub, NostrKeys.isValidNpub(cosNpub) else {
            return (trimmed, [])
        }
        // A hand-tagged Chief of Staff keeps the label the user's token carries, so the visible tag and the structured
        // mention stay one canonical representation (the host rejects a label mismatch). Otherwise we add our own tag.
        if let manual = MentionRanking.mentions(inBody: trimmed).first(where: {
            $0.type == .agent && $0.npub == cosNpub
        }) {
            return (trimmed, [PersonalInboxMention(type: "agent", npub: cosNpub, label: manual.label)])
        }
        let label = sanitizeLabel(cosDisplayName) ?? "Chief of Staff"
        return ("@[\(label)](mention:agent:\(cosNpub)) \(trimmed)", [PersonalInboxMention(type: "agent", npub: cosNpub, label: label)])
    }

    /// A capture's references as the user's picks left them in the body: every canonical token, any supported kind, once each.
    /// The body (which the human signs) is the source of truth; this list is derived from it and never widens what is sent.
    public static func captureReferences(inBody body: String) -> [PersonalInboxMention] {
        var seen = Set<String>()
        return MentionRanking.mentions(inBody: body).compactMap { mention in
            seen.insert("\(mention.type.rawValue):\(mention.npub)").inserted
                ? PersonalInboxMention(type: mention.type.rawValue, npub: mention.npub, label: mention.label) : nil
        }
    }

    /// Agents the user tagged inside the thought other than the bound Chief of Staff: carried as context only, never dispatched.
    public static func contextAgents(inBody body: String, cosNpub: String?) -> [PersonalInboxMention] {
        captureReferences(inBody: body).filter { $0.type == MentionType.agent.rawValue && $0.npub != cosNpub }
    }

    /// The durable outbox payload for one capture: the canonical wire text (picked references as tokens) plus the derived
    /// reference list, so a restored or retried capture is sent exactly as saved.
    public static func captureOutboxPayload(canonicalText: String, operationId: String, capturedAt: String) throws -> String {
        let references = captureReferences(inBody: canonicalText).map {
            CoreJSON.object(["type": .string($0.type), "id": .string($0.npub), "label": .string($0.label)])
        }
        return String(decoding: try CoreJSON.object([
            "raw_text": .string(canonicalText), "operation_id": .string(operationId), "captured_at": .string(capturedAt),
            "references": .array(references),
        ]).canonicalData(), as: UTF8.self)
    }

    /// Strips leading CoS routing tag for clean capture card presentation while preserving the human thought.
    public static func displayCaptureBody(_ body: String, cosNpub: String?) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cosNpub else { return trimmed }
        let escaped = NSRegularExpression.escapedPattern(for: cosNpub)
        let pattern = "^@\\[[^\\]]+\\]\\(mention:agent:\(escaped)\\)\\s*"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            let stripped = regex.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { return stripped }
        }
        return trimmed
    }

    public static func buildChatHandoffPayload(
        captureBody: String,
        cosNpub: String,
        cosDisplayName: String?
    ) -> (body: String, mentions: [PersonalInboxMention]) {
        let label = sanitizeLabel(cosDisplayName) ?? "Chief of Staff"
        let clean = displayCaptureBody(captureBody, cosNpub: cosNpub)
        let body = "@[\(label)](mention:agent:\(cosNpub)) Let's talk through this capture from my Inbox:\n\n\(clean)"
        return (body, [PersonalInboxMention(type: "agent", npub: cosNpub, label: label)])
    }

    public static func parseMentionsJSON(_ json: String) -> [PersonalInboxMention] {
        guard let parsed = try? CoreJSON.parse(Data(json.utf8)), let array = parsed.values else { return [] }
        return array.compactMap { el in
            guard let o = el.fields,
                  let t = o["type"]?.text,
                  let n = o["npub"]?.text,
                  let l = o["label"]?.text else { return nil }
            return PersonalInboxMention(type: t, npub: n, label: l)
        }
    }

    public static func encodeMentionsJSON(_ mentions: [PersonalInboxMention]) -> String {
        let arr: [CoreJSON] = mentions.map { m in
            .object([
                "type": .string(m.type),
                "npub": .string(m.npub),
                "label": .string(m.label),
            ])
        }
        return encodeJSONString(.array(arr))
    }

    public static func stableId(boundaryId: String, kind: String, key: String) -> String {
        CoreCanonicalIds.deterministicNameUUID("\(boundaryId)|personal-inbox|\(kind)|\(key)")
    }

    public struct SelectionOutboxEnvelope: Sendable, Equatable {
        public let capture: PersonalInboxCapture
        public let proposal: PersonalInboxProposal?
        public let option: PersonalInboxOption

        public init(capture: PersonalInboxCapture, proposal: PersonalInboxProposal?, option: PersonalInboxOption) {
            self.capture = capture
            self.proposal = proposal
            self.option = option
        }
    }

    public static func encodeSelectionOutboxPayload(
        capture: PersonalInboxCapture,
        proposal: PersonalInboxProposal?,
        option: PersonalInboxOption
    ) -> String {
        let capJson: CoreJSON = .object([
            "id": .string(capture.id),
            "workspace_id": .string(capture.workspaceId),
            "channel_id": .string(capture.channelId),
            "source_message_id": .string(capture.sourceMessageId),
            "source_thread_id": .string(capture.sourceThreadId),
            "source_row_version": .string(String(capture.sourceRowVersion)),
            "captured_at": .string(capture.capturedAt),
            "processing_generation": .string(String(capture.processingGeneration)),
            "disposition": .string(capture.disposition),
            "row_version": .string(String(capture.rowVersion)),
        ])
        let optJson: CoreJSON = .object([
            "id": .string(option.id),
            "proposal_id": .string(option.proposalId),
            "option_key": .string(option.optionKey),
            "presentation_order": .integer(Int64(option.presentationOrder)),
            "is_recommendation": .bool(option.isRecommendation),
            "is_chat_handoff": .bool(option.isChatHandoff),
            "label": .string(option.label),
            "rationale": option.rationale.map(CoreJSON.string) ?? .null,
            "action_kind": .string(option.actionKind),
            "payload_version": .integer(Int64(option.payloadVersion)),
            "destination_scope_id": option.destinationScopeId.map(CoreJSON.string) ?? .null,
            "destination_channel_id": option.destinationChannelId.map(CoreJSON.string) ?? .null,
            "destination_thread_id": option.destinationThreadId.map(CoreJSON.string) ?? .null,
            "destination_label": .string(option.destinationLabel),
            "prepared_body": .string(option.preparedBody),
            "prepared_mentions": .array(option.preparedMentions.map {
                .object(["type": .string($0.type), "npub": .string($0.npub), "label": .string($0.label)])
            }),
            "action_payload_json": .string(option.actionPayloadJson),
            "referenced_sources_json": .string(option.referencedSourcesJson),
            "preconditions_json": .string(option.preconditionsJson),
        ])
        let propJson: CoreJSON = proposal.map { p in
            .object([
                "id": .string(p.id),
                "workspace_id": .string(p.workspaceId),
                "capture_item_id": .string(p.captureItemId),
                "processing_generation": .string(String(p.processingGeneration)),
                "source_message_id": .string(p.sourceMessageId),
                "source_row_version": .string(String(p.sourceRowVersion)),
                "assignment_revision": .string(String(p.assignmentRevision)),
                "created_by_actor_id": .string(p.createdByActorId),
                "preparing_actor_npub": .string(p.preparingActorNpub),
                "contract_version": .integer(Int64(p.contractVersion)),
                "skill_version": .string(p.skillVersion),
                "interpretation": .string(p.interpretation),
                "commentary_message_id": p.commentaryMessageId.map(CoreJSON.string) ?? .null,
                "topics_evidence_json": .string(p.topicsEvidenceJson),
                "coverage_gaps_json": .string(p.coverageGapsJson),
                "content_sha256": .string(p.contentSha256),
            ])
        } ?? .null
        return encodeJSONString(.object([
            "capture": capJson,
            "proposal": propJson,
            "option": optJson,
        ]))
    }

    public static func decodeSelectionOutboxPayload(_ json: String) -> SelectionOutboxEnvelope? {
        guard let root = try? CoreJSON.parse(Data(json.utf8)),
              let capObj = root["capture"]?.fields,
              let optObj = root["option"]?.fields,
              let capId = capObj["id"]?.text,
              let capWs = capObj["workspace_id"]?.text,
              let capCh = capObj["channel_id"]?.text,
              let srcMsg = capObj["source_message_id"]?.text,
              let srcThr = capObj["source_thread_id"]?.text,
              let optId = optObj["id"]?.text,
              let optKey = optObj["option_key"]?.text,
              let label = optObj["label"]?.text,
              let actionKind = optObj["action_kind"]?.text,
              let preparedBody = optObj["prepared_body"]?.text else {
            return nil
        }
        let capture = PersonalInboxCapture(
            id: capId,
            workspaceId: capWs,
            channelId: capCh,
            sourceMessageId: srcMsg,
            sourceThreadId: srcThr,
            sourceRowVersion: flexibleInt64(capObj["source_row_version"]) ?? 1,
            capturedAt: capObj["captured_at"]?.text ?? "",
            processingGeneration: flexibleInt64(capObj["processing_generation"]) ?? 1,
            disposition: capObj["disposition"]?.text ?? "active",
            activeProposalId: nil,
            activeSelectionId: nil,
            activeHandoffId: nil,
            processedAt: nil,
            rowVersion: flexibleInt64(capObj["row_version"]) ?? 1
        )
        let mentions: [PersonalInboxMention] = (optObj["prepared_mentions"]?.values ?? []).compactMap { el in
            guard let t = el["type"]?.text, let n = el["npub"]?.text, let l = el["label"]?.text else { return nil }
            return PersonalInboxMention(type: t, npub: n, label: l)
        }
        let option = PersonalInboxOption(
            id: optId,
            proposalId: optObj["proposal_id"]?.text ?? "",
            optionKey: optKey,
            presentationOrder: Int(flexibleInt64(optObj["presentation_order"]) ?? 1),
            isRecommendation: optObj["is_recommendation"]?.flag == true,
            isChatHandoff: optObj["is_chat_handoff"]?.flag == true,
            label: label,
            rationale: optObj["rationale"]?.text,
            actionKind: actionKind,
            payloadVersion: Int(flexibleInt64(optObj["payload_version"]) ?? 1),
            destinationScopeId: optObj["destination_scope_id"]?.text,
            destinationChannelId: optObj["destination_channel_id"]?.text,
            destinationThreadId: optObj["destination_thread_id"]?.text,
            destinationLabel: optObj["destination_label"]?.text ?? "",
            preparedBody: preparedBody,
            preparedMentions: mentions,
            actionPayloadJson: optObj["action_payload_json"]?.text ?? "{}",
            referencedSourcesJson: optObj["referenced_sources_json"]?.text ?? "[]",
            preconditionsJson: optObj["preconditions_json"]?.text ?? "{}"
        )
        let proposal: PersonalInboxProposal?
        if let p = root["proposal"]?.fields, let pid = p["id"]?.text {
            proposal = PersonalInboxProposal(
                id: pid,
                workspaceId: p["workspace_id"]?.text ?? capWs,
                captureItemId: p["capture_item_id"]?.text ?? capId,
                processingGeneration: flexibleInt64(p["processing_generation"]) ?? capture.processingGeneration,
                sourceMessageId: p["source_message_id"]?.text ?? srcMsg,
                sourceRowVersion: flexibleInt64(p["source_row_version"]) ?? capture.sourceRowVersion,
                assignmentRevision: flexibleInt64(p["assignment_revision"]) ?? 0,
                createdByActorId: p["created_by_actor_id"]?.text ?? "",
                preparingActorNpub: p["preparing_actor_npub"]?.text ?? "",
                contractVersion: Int(flexibleInt64(p["contract_version"]) ?? 1),
                skillVersion: p["skill_version"]?.text ?? personalInboxSkillVersion,
                interpretation: p["interpretation"]?.text ?? "",
                commentaryMessageId: p["commentary_message_id"]?.text,
                topicsEvidenceJson: p["topics_evidence_json"]?.text ?? "[]",
                coverageGapsJson: p["coverage_gaps_json"]?.text ?? "[]",
                contentSha256: p["content_sha256"]?.text ?? "",
                options: [option]
            )
        } else {
            proposal = nil
        }
        return SelectionOutboxEnvelope(capture: capture, proposal: proposal, option: option)
    }

    static func flexibleInt64(_ value: CoreJSON?) -> Int64? {
        guard let value else { return nil }
        if let n = value.number { return n }
        if let s = value.text { return Int64(s) }
        return nil
    }

    private static func sanitizeLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: { $0 == "]" || $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        return trimmed
    }

    private static func parseObjectOrEmpty(_ json: String) -> CoreJSON {
        guard let el = try? CoreJSON.parse(Data(json.utf8)), el.fields != nil else { return .object([:]) }
        return el
    }

    private static func parseArrayOrEmpty(_ json: String) -> CoreJSON {
        guard let el = try? CoreJSON.parse(Data(json.utf8)), el.values != nil else { return .array([]) }
        return el
    }

    private static func parseArrayValuesOrEmpty(_ json: String) -> [CoreJSON] {
        guard let el = try? CoreJSON.parse(Data(json.utf8)), let vals = el.values else { return [] }
        return vals
    }

    private static func encodeJSONString(_ value: CoreJSON) -> String {
        guard let data = try? value.canonicalData() else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
