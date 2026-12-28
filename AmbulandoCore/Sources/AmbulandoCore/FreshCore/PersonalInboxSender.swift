import Foundation

/// Sends the Personal Inbox durable outbox and hydrates the viewer's private `Inbox > <npub>` channel through the
/// boundary's existing `SyncEngine`.
///
/// It owns no loop or timer. The workspace lifecycle kicks it: completed core catch-up (activation, the core poll,
/// background refresh), opened writes, network return and foreground. User actions run the same keyed job at user
/// priority and receive its report. Keyed coalescing merges overlapping requests, so a drain never runs twice at once.
/// Every queued capture or selection is retried with its persisted operation ID and frozen transaction bytes.
public struct PersonalInboxSender: Sendable {
    public static let key = "personal-inbox"

    public let engine: SyncEngine
    public let inbox: any PersonalInboxEngine
    public let writeActivity: WorkspaceActivity
    let personalSync: WorkspaceSync?
    let progress = Progress()

    public init(engine: SyncEngine, inbox: any PersonalInboxEngine, writeActivity: WorkspaceActivity,
                personalSync: WorkspaceSync? = nil, assignment: @escaping @Sendable () async -> ChiefOfStaffAssignment? = { nil }) {
        self.engine = engine; self.inbox = inbox; self.writeActivity = writeActivity; self.personalSync = personalSync
    }


    /// Called only for a versioned Settings choice, never from a refresh or drain.
    public func applyChoice(_ state: AttentionPreferenceState) async throws {
        guard let personalSync, writeActivity.isEnabled else { throw CancellationError() }
        try await inbox.requireBoundary()
        let cos = try await personalSync.resolvedChief(boundary, state: state)
        let live = try await personalSync.readChief(boundary)
        guard cos.reconcile, live.value == state.value, live.rowVersion == state.rowVersion else {
            throw PersonalInboxValidationError("personal_chief_changed")
        }
        _ = try await inbox.assignChiefOfStaff(agentNpub: cos.npub, displayName: cos.displayName, runtimeKind: nil)
    }

    public func derivedChiefOfStaff(binding: PersonalInboxBinding?) async -> PersonalInboxChiefOfStaff {
        guard let personalSync, let state = try? await personalSync.cachedChief(boundary) else { return .none }
        return (try? await personalSync.resolvedChief(boundary, state: state, binding: binding)) ?? .none
    }

    public var boundary: WorkspaceBoundary { inbox.boundary }

    /// One pass. `drainError` belongs to queued captures/selections (they stay queued); `syncError` to the targeted read.
    public struct Report: Sendable, Equatable {
        public var skipped = false
        public var flushed = 0
        public var remaining = 0
        public var drainError: String?
        public var syncError: String?
        public var error: String? { drainError ?? syncError }
    }

    /// Hydration is per runtime: once the private Inbox has been read, the core journal keeps it current.
    actor Progress {
        private(set) var hydrated = false
        func markHydrated() { hydrated = true }
    }

    public var hydrated: Bool { get async { await progress.hydrated } }

    /// Lifecycle trigger. Schedules a background pass only when there is queued work or the Inbox was never read on
    /// this runtime, so the steady core poll adds no Inbox requests.
    public func kickIfNeeded(force: Bool = false) async {
        guard writeActivity.isEnabled else { return }
        let pending = (try? await inbox.store.reader.retryablePersonalInboxOutbox(workspaceId: boundary.workspaceId)) ?? []
        let hydrated = await progress.hydrated
        guard !pending.isEmpty || !hydrated else { return }
        await kick(force: force)
    }

    /// Background pass. A failure is recorded on `key` by the engine (shown on the Inbox screen) and retried with backoff.
    public func kick(force: Bool = false) async {
        let sender = self
        await engine.enqueue(Self.key, priority: .background, force: force, retries: SyncBackoff.readRetries) {
            let report = try await sender.pass(includeFailed: false, onlyCaptureItemId: nil, provisionIfMissing: false, hydrate: false)
            if let error = report.error { throw PersonalInboxSyncError(message: error) }
        }
    }

    /// A visible user action (capture, selection, retry, open). Runs the same keyed job at user priority and returns
    /// its report; only cancellation is thrown.
    public func run(includeFailed: Bool = false, onlyCaptureItemId: String? = nil, provisionIfMissing: Bool = false,
                    hydrate: Bool = true) async throws -> Report {
        let sender = self
        do {
            return try await engine.perform(Self.key, priority: .user) {
                try await sender.pass(includeFailed: includeFailed, onlyCaptureItemId: onlyCaptureItemId,
                                      provisionIfMissing: provisionIfMissing, hydrate: hydrate)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return Report(drainError: Self.describe(error))
        }
    }

    func pass(includeFailed: Bool, onlyCaptureItemId: String?, provisionIfMissing: Bool, hydrate: Bool) async throws -> Report {
        var report = Report()
        // Locked identity, paused workspace or closed writes: the queue stays durable until the lifecycle reopens it.
        guard writeActivity.isEnabled, (try? await inbox.requireBoundary()) != nil else { report.skipped = true; return report }
        let reader = inbox.store.reader, workspaceId = boundary.workspaceId
        let pending = try await reader.retryablePersonalInboxOutbox(workspaceId: workspaceId, includeFailed: includeFailed,
                                                                    captureItemId: onlyCaptureItemId)
        let binding = try await reader.personalInboxBinding(try inbox.keys)
        let snapshot = try await personalSync?.personalChief(boundary, readOnly: true)
        let cos: PersonalInboxChiefOfStaff
        if let personalSync, let snapshot {
            cos = try await personalSync.resolvedChief(boundary, state: snapshot, binding: binding)
            guard snapshot.value == nil || cos.reconcile else { throw PersonalInboxValidationError("personal_chief_unavailable") }
            // Explicit first open can create a private Inbox, never select or remove an agent.
            if provisionIfMissing, binding == nil, cos.npub == nil {
                _ = try await inbox.ensureProvisioned(assignedCosNpub: nil, assignedCosDisplayName: nil,
                                                      runtimeKind: nil, reconcileUnassigned: false)
            }
        } else { cos = .none }
        let verify: (@Sendable () async throws -> Void)?
        if let personalSync, let snapshot {
            verify = {
                let live = try await personalSync.readChief(boundary)
                guard live.rowVersion == snapshot.rowVersion, live.value == snapshot.value,
                      writeActivity.isEnabled else { throw PersonalInboxValidationError("personal_chief_changed") }
            }
        } else { verify = nil }
        if !pending.isEmpty {
            do {
                let drained = try await inbox.drainOutbox(assignedCosNpub: cos.npub, assignedCosDisplayName: cos.displayName,
                                                          runtimeKind: cos.runtimeKind, includeFailed: includeFailed, onlyCaptureItemId: onlyCaptureItemId, verify: verify)
                report.flushed = drained.flushedCount
                report.remaining = drained.remainingCount
                report.drainError = drained.lastError
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                report.remaining = pending.count
                report.drainError = Self.describe(error)
            }
        }
        let hydrated = await progress.hydrated
        if hydrate || provisionIfMissing || report.flushed > 0 || !hydrated {
            do {
                _ = try await inbox.syncInbox(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil,
                                              provisionIfMissing: personalSync == nil && provisionIfMissing, reconcileUnassigned: false)
                await progress.markHydrated()
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                report.syncError = Self.describe(error)
            }
        }
        return report
    }

    /// Recoverable failures in user terms. Captures and choices remain stored locally in every case.
    public static func describe(_ error: Error) -> String {
        let code = (error as? FreshCoreError)?.code ?? (error as? PersonalInboxValidationError)?.code
        switch code {
        case "inbox_scope_not_provisioned":
            return "A workspace owner or manager needs to open Inbox once to set it up. Your captures are kept on this device until then."
        case "required_core_capability_unavailable":
            return "This NStack does not support private Inbox channels yet (app-member-private-child.v1). Your captures are kept on this device."
        case "fresh_actor_unavailable", "actor_not_current_member":
            return "This account is not a current member of the workspace. Your captures are kept on this device."
        case "fresh_cos_unavailable":
            return "The chosen Chief of Staff is not an agent in this workspace's directory."
        case "fresh_mention_recipient_unavailable":
            return "The assigned Chief of Staff is no longer in this workspace's directory. Your capture is kept; change the assignment to continue."
        case "inbox_channel_unverified", "inbox_channel_foreign_owner", "inbox_channel_parent_mismatch", "inbox_channel_inherits_permissions",
             "inbox_scope_unexpected", "inbox_binding_foreign", "inbox_channel_unexpected_grants":
            return "This workspace's Inbox channel could not be verified as your private Inbox (\(code ?? "")). Nothing was sent; your captures are kept on this device."
        case "typed_inbox_not_approved":
            return PersonalInboxAvailability.typedNeedsApprovalNotice
        case "identity_changed":
            return "The signed-in identity is not this workspace's account. Nothing was sent; your captures are kept on this device."
        case "mutation_in_progress":
            return "Inbox is already sending this item."
        default:
            if let validation = error as? PersonalInboxValidationError { return validation.message }
            return (error as? LocalizedError)?.errorDescription ?? "Inbox could not sync. Your captures are kept on this device."
        }
    }
}

public struct PersonalInboxSyncError: LocalizedError, Sendable, Equatable {
    public let message: String
    public var errorDescription: String? { message }
}
