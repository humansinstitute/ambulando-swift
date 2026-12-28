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
    /// Typed workspaces only: the installation gate and the manager's approval. Nil on a generic workspace.
    var typed: TypedInboxRuntime? { runtime.typedInbox }
    /// Whether the signed-in account is the workspace owner. This only decides whether the review is offered: Tower decides authority.
    var viewerIsOwner: Bool { entry.workspace.ownerNpub == entry.boundary.signerNpub }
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

    /// The selected workspace's Inbox runtime (generic or typed) when it serves `workspaceId`.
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

    /// Reads a typed workspace's installation (read-only `capabilities`); a verified approved profile is remembered, nothing else changes.
    /// Nil when this is not a typed workspace, the identity is not the workspace's own, or the read was cancelled.
    func refreshTypedInboxState(_ target: PersonalInboxTarget) async -> TypedInboxState? {
        guard let typed = target.typed, canSend(target) else { return nil }
        do { return try await target.runtime.engine.perform("typed-inbox-state", priority: .user) { try await typed.installation.refresh() } }
        catch is CancellationError { return nil }
        catch { return .unavailable(Self.typedInboxFailureCode(error)) }
    }

    /// What the manager may be offered (the exact reviewed update and what it adds, keeps and permits), or why nothing is. Read-only;
    /// opening or dismissing the review never contacts Tower beyond this read.
    func typedInboxOffer(_ target: PersonalInboxTarget) async -> TypedInboxOffer {
        guard let typed = target.typed, canSend(target) else { return .nothing("Unlock your identity in this workspace first.") }
        do { return try await target.runtime.engine.perform("typed-inbox-offer", priority: .user) { try await typed.offer() } }
        catch { return .nothing("Could not check this workspace right now (\(Self.typedInboxFailureCode(error))). Try again.") }
    }

    /// The manager's explicit approval of exactly `profile`, called only from the review dialog's confirming action. Stage, require
    /// Tower to hold exactly the bundled digest, approve that version and read the installation back; only then are the saved captures
    /// provisioned and sent. `failure` is set only when the update was NOT approved (nothing changed); `notice` carries what the
    /// follow-up send had to say, which never undoes the approval.
    func approveTypedInbox(_ target: PersonalInboxTarget, profile: TypedInboxPackage.Profile) async -> (failure: String?, notice: String?) {
        guard let typed = target.typed, canSend(target), target.viewerIsOwner else { return ("Only the workspace manager can approve this update.", nil) }
        do { _ = try await target.runtime.engine.perform("typed-inbox-approve", priority: .user) { try await typed.approve(profile) } }
        catch is CancellationError { return ("Approval was interrupted. Nothing was approved; review the update again.", nil) }
        catch let error as TypedInboxApprovalError { return (error.errorDescription, nil) }
        catch { return ("The Inbox update could not be approved (\(Self.typedInboxFailureCode(error))). Nothing was approved.", nil) }
        return (nil, (try? await syncPersonalInbox(target, provisionIfMissing: true)) ?? nil)
    }

    nonisolated static func typedInboxFailureCode(_ error: Error) -> String {
        if case TowerError.http(let status, let code, _) = error { return code ?? "http_\(status)" }
        if let error = error as? FreshCoreError { return error.code }
        return "network"
    }

    /// Durably saves a capture to this workspace's partitioned SQLite (capture row and outbox in one transaction) and
    /// returns its item ID only after the commit. A failure throws so the capture sheet keeps the user's text.
    func savePersonalInboxCapture(text: String, mentions: [Mention] = [], in target: PersonalInboxTarget) async throws -> String {
        // Picked workspace references become their canonical tokens in the saved text, exactly as a chat send writes them.
        // They are context for the thought: the send still routes only to the bound Chief of Staff.
        let trimmed = MentionCodec.encode(text: text.trimmingCharacters(in: .whitespacesAndNewlines), selected: mentions).body
        guard !trimmed.isEmpty else { throw PersonalInboxValidationError("empty_capture_body", message: "Write something to capture.") }
        guard target.isCurrent else { throw PersonalInboxValidationError("workspace_closed", message: "This workspace is no longer open. Your capture was not saved.") }
        let boundary = target.boundary
        let operationId = UUID().uuidString.lowercased()
        let keys = try PersonalInboxKeys(boundary: boundary)
        let capturedAt = Self.personalInboxTimestamp()
        let payload = try PersonalInboxProtocol.captureOutboxPayload(canonicalText: trimmed, operationId: operationId, capturedAt: capturedAt)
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
    func handoffPersonalInboxToCosChat(card: PersonalInboxCard, cos: PersonalInboxChiefOfStaff, in target: PersonalInboxTarget) async throws -> String? {
        guard let cosNpub = cos.npub else { return "No Chief of Staff is assigned in this workspace. Assign one in Settings to start a DM handoff." }
        let state = try await target.runtime.sync.personalChief(target.boundary, readOnly: true)
        guard state.pending == nil, state.value == cosNpub, target.isCurrent else { return "Your Chief of Staff changed. Refresh the Inbox." }
        // A prepared chat option is part of the verified proposal; otherwise the direct handoff is built from the capture.
        if let proposal = card.proposal, let prepared = proposal.options.first(where: { $0.isChatHandoff && $0.actionKind == "send_cos_dm_thread" }) {
            let result = try await selectPersonalInboxOption(card: card, proposal: proposal, option: prepared, in: target)
            return try await openConfirmedPersonalInboxHandoff(card, result: result, in: target)
        }
        let cosName = cos.displayName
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

    /// Records the Autopilot runtime on the Inbox binding once the workspace's own Chief of Staff is verifiably enrolled in this
    /// Inbox channel. This mirrors the Settings assignment and the existing enrollment; it never chooses an agent.
    func bindPersonalInboxRuntime(cosNpub: String, displayName: String?, in target: PersonalInboxTarget) async throws -> String? {
        guard canSend(target) else { return nil }
        let state = try await target.runtime.sync.personalChief(target.boundary, readOnly: true)
        guard state.pending == nil, state.value == cosNpub, canSend(target) else { return "Your Chief of Staff changed. Refresh the Inbox." }
        let inbox = target.sender.inbox
        do {
            _ = try await target.runtime.engine.perform("personal-inbox-assign", priority: .user) {
                try await inbox.assignChiefOfStaff(agentNpub: cosNpub, displayName: displayName, runtimeKind: "autopilot")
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
