import Foundation

/// The Chief of Staff the Inbox prepares with. There is exactly one assignment per user in a workspace, made in Settings;
/// `inbox_bindings` only mirrors it so the host can reconcile the Inbox channel. Nothing in the Inbox chooses an agent.
public struct PersonalInboxChiefOfStaff: Sendable, Equatable {
    public let npub: String?
    public let displayName: String?
    /// `autopilot` / `cloud` when known; nil means the runtime connection still has to be set up.
    public let runtimeKind: String?
    /// Only a confirmed personal preference can reconcile the Inbox.
    public let reconcile: Bool
    public var isAssigned: Bool { npub != nil }

    public init(npub: String?, displayName: String?, runtimeKind: String?, reconcile: Bool) {
        self.npub = npub; self.displayName = displayName; self.runtimeKind = runtimeKind
        self.reconcile = reconcile
    }

    public static let none = PersonalInboxChiefOfStaff(npub: nil, displayName: nil, runtimeKind: nil, reconcile: false)
}
