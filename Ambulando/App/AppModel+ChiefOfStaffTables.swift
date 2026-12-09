import AmbulandoCore
import Foundation

/// The exact typed workspace runtime a Chief of Staff tables action belongs to, resolved before any `await` so a workspace switch while
/// a check or approval is in flight can never act on the newly selected workspace.
@MainActor
struct ChiefOfStaffTablesTarget {
    let entry: EnabledWorkspaceEntry
    let runtime: NativeWorkspaceRuntime
    let typed: TypedInboxRuntime
    var boundary: WorkspaceBoundary { entry.boundary }
    /// Whether the signed-in account is the workspace owner. This only decides whether the review is offered: Tower decides authority.
    var viewerIsOwner: Bool { entry.workspace.ownerNpub == entry.boundary.signerNpub }
}

extension AppModel {
    /// The selected workspace's typed runtime when it carries a verified Chief of Staff package; nil on a generic workspace.
    func chiefOfStaffTablesTarget() -> ChiefOfStaffTablesTarget? {
        guard isUnlocked, let boundary = selectedWorkspaceBoundary, identity.npub == boundary.signerNpub,
              let entry = workspaceEntries.first(where: { $0.boundary == boundary }), entry.enabled, let runtime = entry.runtime,
              let typed = runtime.typedInbox, typed.chiefOfStaffPackage != nil else { return nil }
        return ChiefOfStaffTablesTarget(entry: entry, runtime: runtime, typed: typed)
    }

    private func stillCurrent(_ target: ChiefOfStaffTablesTarget) -> Bool {
        isUnlocked && target.entry.enabled && target.entry.runtime === target.runtime && selectedWorkspaceBoundary == target.boundary
    }

    /// Reads the live installation (read-only `capabilities`). Nil when the read was cancelled or the workspace changed meanwhile.
    func refreshChiefOfStaffTablesState(_ target: ChiefOfStaffTablesTarget) async -> TypedChiefOfStaffState? {
        do {
            let state = try await target.runtime.engine.perform("typed-cos-state", priority: .user) { try await target.typed.chiefOfStaffState() }
            return stillCurrent(target) ? state : nil
        } catch is CancellationError { return nil }
        catch { return .unavailable(Self.typedInboxFailureCode(error)) }
    }

    /// What the owner may be offered (the exact reviewed update and what it adds, keeps and permits), or why nothing is. Read-only;
    /// opening or dismissing the review never contacts Tower beyond this read.
    func chiefOfStaffTablesOffer(_ target: ChiefOfStaffTablesTarget) async -> TypedChiefOfStaffOffer {
        do { return try await target.runtime.engine.perform("typed-cos-offer", priority: .user) { try await target.typed.chiefOfStaffOffer() } }
        catch { return .nothing("Could not check this workspace right now (\(Self.typedInboxFailureCode(error))). Try again.") }
    }

    /// The owner's explicit approval of exactly `profile`, called only from the review dialog's confirming action. Stage over Inbox
    /// version 3, require Tower to hold exactly the bundled digest, approve that version and read the installation back. Returns a
    /// message only when the update was NOT approved (nothing changed). The index shows only from the tables once the cohort status row is active.
    func approveChiefOfStaffTables(_ target: ChiefOfStaffTablesTarget, profile: TypedChiefOfStaffPackage.Profile) async -> String? {
        guard target.viewerIsOwner, stillCurrent(target) else { return "Only the workspace owner can approve this update." }
        do { _ = try await target.runtime.engine.perform("typed-cos-approve", priority: .user) { try await target.typed.approveChiefOfStaff(profile) } }
        catch is CancellationError { return "Approval was interrupted. Nothing was approved; review the update again." }
        catch let error as TypedChiefOfStaffApprovalError { return error.errorDescription }
        catch { return "The topic index update could not be approved (\(Self.typedInboxFailureCode(error))). Nothing was approved." }
        return nil
    }
}
