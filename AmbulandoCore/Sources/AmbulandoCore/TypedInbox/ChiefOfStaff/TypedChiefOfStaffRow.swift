import Foundation

/// What the Chief of Staff settings row for the topic index update says. Every input has a visible answer: the row is never absent, so a
/// failed or pending check cannot look the same as "nothing to do".
public struct TypedChiefOfStaffRow: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case checking, needsApproval, approved, notInstalled, unsupported, unavailable, notTyped
    }

    public let kind: Kind
    public let message: String
    /// Short machine-readable reason shown with an unavailable or unsupported row.
    public let reasonCode: String?
    public let canRetry: Bool
    /// Only the workspace owner is offered the review, and only when there is something to approve.
    public let offersReview: Bool

    /// `typed` is whether this workspace has a typed runtime carrying the reviewed package; `state` is nil until the first check returns.
    public static func make(typed: Bool, typedFailure: String? = nil, state: TypedChiefOfStaffState?, viewerIsOwner: Bool) -> TypedChiefOfStaffRow {
        guard typed else {
            if let typedFailure {
                return TypedChiefOfStaffRow(kind: .unavailable, message: "The topic index update cannot be checked on this workspace right now.", reasonCode: typedFailure, canRetry: true, offersReview: false)
            }
            return TypedChiefOfStaffRow(kind: .notTyped, message: "This workspace is not ready for the topic index update yet, so its topic index is unavailable here.", reasonCode: "no_typed_runtime", canRetry: true, offersReview: false)
        }
        switch state {
        case nil:
            return TypedChiefOfStaffRow(kind: .checking, message: "Checking whether the topic index update is available…", reasonCode: nil, canRetry: false, offersReview: false)
        case .needsApproval?:
            return TypedChiefOfStaffRow(kind: .needsApproval,
                                        message: viewerIsOwner
                                            ? "The Chief of Staff topic index can move to NStack tables, which scale beyond one file. This one-time update is approved by the workspace owner. Until then everything keeps working as it does now."
                                            : "The Chief of Staff topic index has an update that the workspace owner must review. Until then everything keeps working as it does now.",
                                        reasonCode: nil, canRetry: false, offersReview: viewerIsOwner)
        case .ready?:
            return TypedChiefOfStaffRow(kind: .approved, message: "The topic index update is approved. The index moves to tables only when an operator switches it over.", reasonCode: nil, canRetry: false, offersReview: false)
        case .notInstalled?:
            return TypedChiefOfStaffRow(kind: .notInstalled, message: "This workspace has no Ambulando app data, so there is no topic index update to approve.", reasonCode: "not_installed", canRetry: true, offersReview: false)
        case .unsupported(let version, let sha)?:
            let hint = version < 3 ? " Approve the Inbox update first." : " This version of Ambulando cannot extend it."
            return TypedChiefOfStaffRow(kind: .unsupported, message: "Not supported by this build: installed app data v\(version) (\(sha)).\(hint)", reasonCode: "unsupported_v\(version)", canRetry: true, offersReview: false)
        case .unavailable(let code)?:
            return TypedChiefOfStaffRow(kind: .unavailable, message: "The topic index update could not be checked right now.", reasonCode: code, canRetry: true, offersReview: false)
        }
    }
}
