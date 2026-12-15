import AmbulandoCore
import Foundation

/// The exact workspace runtime an NStack Schema read or approval belongs to, resolved before any `await` so a workspace switch while a
/// check or approval is in flight can never act on the newly selected workspace.
@MainActor
struct NStackSchemaTarget {
    let entry: EnabledWorkspaceEntry
    let runtime: NativeWorkspaceRuntime
    var boundary: WorkspaceBoundary { entry.boundary }
    /// Nil on a generic workspace, or when the typed runtime could not be built (`runtime.typedInboxFailure` says why).
    var typed: TypedInboxRuntime? { runtime.typedInbox }
    var viewerIsOwner: Bool { entry.workspace.ownerNpub == entry.boundary.signerNpub }
}

enum NStackSchemaLoad: Equatable {
    case loaded(NStackSchemaSnapshot)
    /// Nothing could be concluded; `code` is shown with Retry. Never the same as "nothing to apply".
    case unavailable(code: String)
}

extension AppModel {
    /// The selected, enabled workspace's runtime; nil while locked or when another identity is signed in.
    func nstackSchemaTarget() -> NStackSchemaTarget? {
        guard isUnlocked, let boundary = selectedWorkspaceBoundary, identity.npub == boundary.signerNpub,
              let entry = workspaceEntries.first(where: { $0.boundary == boundary }), entry.enabled, let runtime = entry.runtime else { return nil }
        return NStackSchemaTarget(entry: entry, runtime: runtime)
    }

    /// Owners and workspace managers are offered Approve and the on-load notice; Tower still decides (`workspace.manage`).
    func canActOnNStackSchema(_ target: NStackSchemaTarget) -> Bool {
        target.viewerIsOwner || membership?.isAdmin == true
    }

    private func stillCurrent(_ target: NStackSchemaTarget) -> Bool {
        isUnlocked && target.entry.enabled && target.entry.runtime === target.runtime && selectedWorkspaceBoundary == target.boundary
    }

    /// Reads the installation (read-only `capabilities`) and places it in this build's reviewed chain. Background work on the workspace
    /// engine; nil when cancelled or the workspace changed meanwhile.
    func loadNStackSchema(_ target: NStackSchemaTarget) async -> NStackSchemaLoad? {
        guard let typed = target.typed else { return .unavailable(code: target.runtime.typedInboxFailure ?? "no_typed_runtime") }
        let canApprove = canActOnNStackSchema(target)
        do {
            let snapshot = try await target.runtime.engine.perform("nstack-schema-state", priority: .user) { try await typed.schemaSnapshot(canApprove: canApprove) }
            return stillCurrent(target) ? .loaded(snapshot) : nil
        } catch is CancellationError { return nil }
        catch { return .unavailable(code: Self.typedInboxFailureCode(error)) }
    }

    /// Applies one pending schema: stage over exactly its base, verify the checksum, approve, read back. Returns a message only when it was
    /// NOT applied (nothing changed). Called only from the Approve button.
    func approveNStackSchema(_ target: NStackSchemaTarget, entry: NStackSchemaEntry) async -> String? {
        guard let typed = target.typed, stillCurrent(target) else { return "This workspace is not available right now. Nothing was approved." }
        guard canActOnNStackSchema(target) else { return "The workspace owner must review this schema." }
        do { try await target.runtime.engine.perform("nstack-schema-approve", priority: .user) { try await typed.approveSchema(entry) } }
        catch where entry.version == 6 { return "Routines approval unconfirmed. Check again before retrying. "+error.localizedDescription }
        catch is CancellationError { return "Approval was interrupted. Nothing was approved; check again." }
        catch let error as TypedInboxApprovalError { return error.errorDescription }
        catch let error as TypedChiefOfStaffApprovalError { return error.errorDescription }
        catch { return "The schema could not be approved (\(Self.typedInboxFailureCode(error))). Nothing was approved." }
        // The Inbox captures that waited for the update are provisioned and sent, as the Inbox's own review does; it never undoes the approval.
        if entry.kind == .inbox, let inbox = personalInboxTarget(workspaceId: target.entry.workspace.id) { _ = try? await syncPersonalInbox(inbox, provisionIfMissing: true) }
        return nil
    }

    func nstackSchemaShouldPrompt(_ target: NStackSchemaTarget, pending: [NStackSchemaEntry]) async -> Bool {
        let remembered = try? await target.runtime.store.reader.state(NStackSchemaReminder.evidenceKey(target.boundary))
        return NStackSchemaReminder.shouldPrompt(pending: pending, remembered: remembered ?? nil, now: Date())
    }

    /// "Remind me later" and opening the screen both quiet the notice for a day (or until a different schema is waiting).
    func nstackSchemaSnooze(_ target: NStackSchemaTarget, pending: [NStackSchemaEntry]) async {
        try? await target.runtime.store.writer.setState(NStackSchemaReminder.evidenceKey(target.boundary), NStackSchemaReminder.remember(pending: pending, now: Date()))
    }
}
