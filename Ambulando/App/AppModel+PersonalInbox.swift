import AmbulandoCore
import Foundation

struct PersonalInboxAgentOption: Identifiable, Equatable, Sendable {
    var id: String { actorId }
    let actorId: String
    let npub: String
    let displayName: String
}

/// The exact workspace runtime an Inbox screen or action belongs to. It is resolved before any `await`, so a workspace
/// switch while a capture or choice is in flight can never write into the newly selected workspace.
@MainActor
struct PersonalInboxTarget {
    let entry: EnabledWorkspaceEntry
    let runtime: NativeWorkspaceRuntime
    let sender: PersonalInboxSender
    var boundary: WorkspaceBoundary { entry.boundary }
    var store: LocalStore { runtime.store }
    /// The runtime is still the one serving this workspace (not paused, disabled or replaced).
    var isCurrent: Bool { entry.enabled && entry.runtime === runtime }
}

extension AppModel {
    /// Whether the Personal Inbox screen is currently selected for the active workspace.
    var personalInboxSelected: Bool {
        mode == .deck && deckPath.first == selectedWorkspace.map { .personalInbox(workspaceId: $0.id) }
    }

    /// Opens the viewer's private Personal Inbox for the active workspace (between Home and Goals).
    func openPersonalInbox(openCapture: Bool = false) {
        guard let workspace = selectedWorkspace?.id else { return }
        if fileNappletNavigation?({ self.openPersonalInbox(openCapture: openCapture) }) == true { return }
        lockedView = nil
        focusedThread = nil
        selectContext(.home)
        deckSurface = .home
        deckPath = [.personalInbox(workspaceId: workspace)]
        if openCapture { personalInboxCaptureRequest = selectedWorkspaceBoundary?.id }
        show(.deck)
    }

    /// The selected workspace's generic Inbox runtime when it serves `workspaceId`; nil for typed workspaces.
    func personalInboxTarget(workspaceId: String) -> PersonalInboxTarget? {
        guard let boundary = selectedWorkspaceBoundary, let entry = workspaceEntries.first(where: { $0.boundary == boundary }),
              entry.workspace.id == workspaceId, let runtime = entry.runtime, let sender = runtime.personalInbox else { return nil }
        return PersonalInboxTarget(entry: entry, runtime: runtime, sender: sender)
    }

    private func canSend(_ target: PersonalInboxTarget) -> Bool {
        target.isCurrent && isUnlocked && identity.npub == target.boundary.signerNpub
    }

    /// Drains queued Inbox work and reads the private Inbox through the workspace `SyncEngine`.
    /// Returns a recoverable message; cancellation is thrown. Never triggers a broad refresh or a typed CoS route.
    func syncPersonalInbox(_ target: PersonalInboxTarget, includeFailed: Bool = false, onlyCaptureItemId: String? = nil,
                           provisionIfMissing: Bool = false) async throws -> String? {
        guard canSend(target) else { return nil } // Stored locally; the workspace lifecycle resumes it after unlock/activation.
        let report = try await target.sender.run(includeFailed: includeFailed, onlyCaptureItemId: onlyCaptureItemId,
                                                 provisionIfMissing: provisionIfMissing)
        // The background pass picks up items a filtered pass left queued and, when nothing remains, clears a stale
        // background error from the key. It sends nothing when the queue is empty and the Inbox is hydrated.
        await target.sender.kick()
        return report.error
    }

    /// Durably saves a capture to this workspace's partitioned SQLite (capture row and outbox in one transaction) and
    /// returns its item ID only after the commit. A failure throws so the capture sheet keeps the user's text.
    func savePersonalInboxCapture(text: String, in target: PersonalInboxTarget) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PersonalInboxValidationError("empty_capture_body", message: "Write something to capture.") }
        guard target.isCurrent else { throw PersonalInboxValidationError("workspace_closed", message: "This workspace is no longer open. Your capture was not saved.") }
        let boundary = target.boundary
        let operationId = UUID().uuidString.lowercased()
        let keys = try PersonalInboxKeys(boundary: boundary)
        let capturedAt = Self.personalInboxTimestamp()
        let payload = String(decoding: try CoreJSON.object([
            "raw_text": .string(trimmed), "operation_id": .string(operationId), "captured_at": .string(capturedAt),
        ]).canonicalData(), as: UTF8.self)
        let captureId = PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-item", key: operationId)
        try await target.store.writer.enqueuePersonalInboxCapture(
            workspaceId: boundary.workspaceId, channelId: keys.channelId, captureId: captureId,
            messageId: PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-message", key: operationId),
            threadId: PersonalInboxProtocol.stableId(boundaryId: boundary.id, kind: "capture-thread", key: operationId),
            operationId: operationId, body: trimmed, payloadJson: payload, capturedAt: capturedAt)
        return captureId
    }

    /// After the local save: provisions on first use and sends that exact operation through the workspace `SyncEngine`.
    func sendPersonalInboxCapture(_ captureId: String, in target: PersonalInboxTarget) async throws -> String? {
        try await syncPersonalInbox(target, onlyCaptureItemId: captureId, provisionIfMissing: true)
    }

    /// Durably fences a human choice for this capture generation, then signs and sends it immediately (no second
    /// confirmation). A repeated tap reconciles the existing operation rather than creating another.
    /// `proposal` is nil only for the direct CoS chat handoff and archive, which the engine restricts explicitly.
    func selectPersonalInboxOption(card: PersonalInboxCard, proposal: PersonalInboxProposal?, option: PersonalInboxOption,
                                   in target: PersonalInboxTarget) async throws -> String? {
        guard option.isSupportedPayload else {
            return "Unsupported action (\(option.actionKind) v\(option.payloadVersion)). Update Ambulando to use this option."
        }
        guard target.isCurrent else { return "This workspace is no longer open. Nothing was sent." }
        let operationId = UUID().uuidString.lowercased()
        let payload = PersonalInboxProtocol.encodeSelectionOutboxPayload(capture: card.capture, proposal: proposal, option: option)
        let fenced: Bool
        do {
            fenced = try await target.store.writer.enqueuePersonalInboxSelection(
                workspaceId: target.boundary.workspaceId, captureItemId: card.capture.id,
                processingGeneration: card.capture.processingGeneration, operationId: operationId, payloadJson: payload)
        } catch {
            return "Could not save your choice: \(error.localizedDescription)"
        }
        let result = try await syncPersonalInbox(target, includeFailed: !fenced, onlyCaptureItemId: card.capture.id)
        return fenced ? result : (result ?? "Your earlier choice for this capture is still being sent.")
    }

    /// Hands the capture to a new contextual thread in the viewer's canonical CoS DM. Processed only after confirmed delivery.
    func handoffPersonalInboxToCosChat(card: PersonalInboxCard, binding: PersonalInboxBinding?, in target: PersonalInboxTarget) async throws -> String? {
        guard let binding, let cosNpub = binding.assignedCosNpub else { return "Assign a Chief of Staff first to start a DM handoff." }
        // A prepared chat option is part of the verified proposal; otherwise the direct handoff is built from the capture.
        if let proposal = card.proposal, let prepared = proposal.options.first(where: { $0.isChatHandoff && $0.actionKind == "send_cos_dm_thread" }) {
            let result = try await selectPersonalInboxOption(card: card, proposal: proposal, option: prepared, in: target)
            return try await openConfirmedPersonalInboxHandoff(card, result: result, in: target)
        }
        let cosName = binding.assignedCosDisplayName
        let (body, mentions) = PersonalInboxProtocol.buildChatHandoffPayload(captureBody: card.sourceBody, cosNpub: cosNpub, cosDisplayName: cosName)
        let direct = PersonalInboxOption(
            id: "chat_cos_dm", proposalId: "", optionKey: "chat_cos_dm", presentationOrder: 1, isRecommendation: false, isChatHandoff: true,
            label: "Talk it through with \(cosName ?? "Chief of Staff")", rationale: "Start a contextual thread in your Chief of Staff DM",
            actionKind: "send_cos_dm_thread", payloadVersion: 1, destinationScopeId: nil, destinationChannelId: nil, destinationThreadId: nil,
            destinationLabel: "Chief of Staff DM", preparedBody: body, preparedMentions: mentions,
            actionPayloadJson: "{\"handoff_mode\":\"canonical_cos_dm\"}", referencedSourcesJson: "[]", preconditionsJson: "{\"requires_cos_binding\":true}")
        let result = try await selectPersonalInboxOption(card: card, proposal: nil, option: direct, in: target)
        return try await openConfirmedPersonalInboxHandoff(card, result: result, in: target)
    }

    /// Opens the new CoS conversation once its handoff is confirmed, but only while the Inbox it was started from is
    /// still on screen in the same workspace; a later or backgrounded completion keeps it in Processed history instead.
    private func openConfirmedPersonalInboxHandoff(_ card: PersonalInboxCard, result: String?, in target: PersonalInboxTarget) async throws -> String? {
        guard result == nil else { return result }
        let keys = try PersonalInboxKeys(boundary: target.boundary)
        let processed = try await target.store.reader.personalInboxProcessedCards(keys, memberNpubsByActorId: [:])
        guard let handoff = processed.first(where: { $0.capture.id == card.capture.id })?.handoff, handoff.status == "confirmed",
              handoff.actionKind == "send_cos_dm_thread", let channelId = handoff.destinationChannelId else { return nil }
        guard target.isCurrent, selectedWorkspaceBoundary == target.boundary, personalInboxSelected else { return nil }
        // The new conversation is what the user is opening: catch the journal up once so Chat has its channel and thread.
        if navigation.value.channel(channelId) == nil, let core = target.runtime.coreRuntime {
            try? await target.runtime.engine.perform("core-journal", priority: .user) { try await core.catchUp() }
        }
        guard target.isCurrent, selectedWorkspaceBoundary == target.boundary, personalInboxSelected else { return nil }
        openInChat(channelId: channelId, threadId: handoff.destinationThreadId)
        return nil
    }

    func archivePersonalInboxCapture(card: PersonalInboxCard, in target: PersonalInboxTarget) async throws -> String? {
        let archive = PersonalInboxOption(
            id: "archive_capture", proposalId: "", optionKey: "archive_capture", presentationOrder: 99, isRecommendation: false, isChatHandoff: false,
            label: "Archive", rationale: nil, actionKind: "archive_capture", payloadVersion: 1, destinationScopeId: nil, destinationChannelId: nil,
            destinationThreadId: nil, destinationLabel: "Archived", preparedBody: "Archive capture", preparedMentions: [], actionPayloadJson: "{}",
            referencedSourcesJson: "[]", preconditionsJson: "{}")
        return try await selectPersonalInboxOption(card: card, proposal: nil, option: archive, in: target)
    }

    /// Retry. A failed or expired preparation with nothing local pending is prepared again under the next generation
    /// (one durable owner operation); any queued capture or choice keeps its exact operation and bytes and is only
    /// reconciled. The store refuses a re-preparation whenever such an operation exists.
    func retryPersonalInboxCard(card: PersonalInboxCard, in target: PersonalInboxTarget) async throws -> String? {
        guard target.isCurrent else { return "This workspace is no longer open." }
        if [.failed, .expired].contains(card.preparationState), card.selection == nil, card.handoff == nil, !card.isPendingOffline {
            let operationId = UUID().uuidString.lowercased()
            let payload = String(decoding: try CoreJSON.object([
                "capture_item_id": .string(card.capture.id), "processing_generation": .string(String(card.capture.processingGeneration)),
            ]).canonicalData(), as: UTF8.self)
            _ = try await target.store.writer.enqueuePersonalInboxRetry(
                workspaceId: target.boundary.workspaceId, captureItemId: card.capture.id,
                processingGeneration: card.capture.processingGeneration, operationId: operationId, payloadJson: payload)
        }
        return try await syncPersonalInbox(target, includeFailed: true, onlyCaptureItemId: card.capture.id, provisionIfMissing: true)
    }

    /// Assigns, changes or removes the Inbox Chief of Staff through the generic directory and `inbox_bindings`.
    /// Assigning requires an explicit runtime (`autopilot` or `cloud`); an unknown host is never defaulted.
    func assignPersonalInboxChiefOfStaff(agentNpub: String?, displayName: String?, runtimeKind: String?,
                                         in target: PersonalInboxTarget) async throws -> String? {
        guard canSend(target) else { return "Unlock and reopen this workspace to change the Chief of Staff." }
        let inbox = target.sender.inbox
        do {
            _ = try await target.runtime.engine.perform("personal-inbox-assign", priority: .user) {
                try await inbox.assignChiefOfStaff(agentNpub: agentNpub, displayName: displayName, runtimeKind: agentNpub != nil ? runtimeKind : nil)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return PersonalInboxSender.describe(error)
        }
        return try await syncPersonalInbox(target)
    }

    private static func personalInboxTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
