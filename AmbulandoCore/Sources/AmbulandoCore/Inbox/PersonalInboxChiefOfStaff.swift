import Foundation

/// The Chief of Staff the Inbox prepares with. There is exactly one assignment per user in a workspace, made in Settings;
/// `inbox_bindings` only mirrors it so the host can reconcile the Inbox channel. Nothing in the Inbox chooses an agent.
public struct PersonalInboxChiefOfStaff: Sendable, Equatable {
    public let npub: String?
    public let displayName: String?
    /// `autopilot` / `cloud` when known; nil means the runtime connection still has to be set up.
    public let runtimeKind: String?
    /// True when the workspace assignment is known and the binding must be brought in line with it (including an explicit
    /// unassignment). False when it is unknown, so existing Inbox state is left alone.
    public let reconcile: Bool
    /// True when `npub` came from the workspace assignment rather than the legacy binding.
    public let fromWorkspaceAssignment: Bool

    public var isAssigned: Bool { npub != nil }

    public init(npub: String?, displayName: String?, runtimeKind: String?, reconcile: Bool, fromWorkspaceAssignment: Bool) {
        self.npub = npub; self.displayName = displayName; self.runtimeKind = runtimeKind
        self.reconcile = reconcile; self.fromWorkspaceAssignment = fromWorkspaceAssignment
    }

    public static let none = PersonalInboxChiefOfStaff(npub: nil, displayName: nil, runtimeKind: nil, reconcile: false, fromWorkspaceAssignment: false)

    /// The workspace assignment is authoritative. When it is unknown (not loaded yet, another workspace's, cleared on access
    /// loss) the binding is shown as-is and never changed, so an offline or cold start cannot unassign anything. A binding
    /// naming a different agent than the workspace assignment is legacy and is reconciled to it.
    public static func derive(workspaceId: String, assignment: ChiefOfStaffAssignment?, binding: PersonalInboxBinding?) -> PersonalInboxChiefOfStaff {
        guard let known = assignment, known.workspaceId.lowercased() == workspaceId.lowercased() else {
            return PersonalInboxChiefOfStaff(npub: binding?.assignedCosNpub, displayName: binding?.assignedCosDisplayName,
                                             runtimeKind: binding?.runtimeKind, reconcile: false, fromWorkspaceAssignment: false)
        }
        guard known.isAssigned, let npub = known.assignedNpub else {
            return PersonalInboxChiefOfStaff(npub: nil, displayName: nil, runtimeKind: nil, reconcile: true, fromWorkspaceAssignment: true)
        }
        let sameAgent = binding?.assignedCosNpub == npub
        let name = known.assignedDisplayName.flatMap { $0.isEmpty ? nil : $0 } ?? (sameAgent ? binding?.assignedCosDisplayName : nil)
        // A runtime chosen for another agent never carries over; the assignment's own Autopilot binding does.
        let runtime = (sameAgent ? binding?.runtimeKind : nil) ?? (known.runtimeBinding != nil ? "autopilot" : nil)
        return PersonalInboxChiefOfStaff(npub: npub, displayName: name, runtimeKind: runtime, reconcile: true, fromWorkspaceAssignment: true)
    }
}
