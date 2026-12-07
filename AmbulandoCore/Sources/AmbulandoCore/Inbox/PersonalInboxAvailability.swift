import Foundation

/// Why a workspace can or cannot sync the Personal Inbox. Captures are always stored locally; this only says what the server side is
/// missing, so the person is told the real next step instead of one generic sentence. Same cases and wording as Android.
public enum PersonalInboxAvailability: Sendable, Equatable {
    case available
    /// An existing (typed) workspace whose App Data is not yet the approved Inbox profile; its manager approves a one-time update.
    case typedWorkspace
    /// A generic workspace whose connection evidence is missing or no longer matches this identity.
    case connectionUnverified
    /// The installed Ambulando schema is older than the Inbox; the workspace owner reviews and approves the update.
    case schemaUpdateNeeded(installedVersion: Int64, viewerIsOwner: Bool)
    /// The workspace has a schema this build cannot use or upgrade (newer, or an unrecognised older manifest).
    case appUpdateNeeded(installedVersion: Int64)

    public static let typedNeedsApprovalNotice = "The Inbox needs a one-time update that this workspace's manager approves. Your captures stay saved on this device."

    public var notice: String? {
        switch self {
        case .available: nil
        case .typedWorkspace: Self.typedNeedsApprovalNotice
        case .connectionUnverified:
            "This workspace's NStack connection needs to be verified again before the Inbox can sync. Your captures stay saved on this device."
        case .schemaUpdateNeeded(let version, let owner):
            owner
                ? "The Inbox needs an Ambulando schema update (installed v\(version)). Review it in connection setup; your captures stay saved on this device."
                : "The Inbox needs an Ambulando schema update (installed v\(version)) that the workspace owner must approve. Your captures stay saved on this device."
        case .appUpdateNeeded(let version):
            "This workspace's Ambulando schema (v\(version)) is not one this app version can use or upgrade. Update the app to sync the Inbox; your captures stay saved on this device."
        }
    }

    /// - Parameters:
    ///   - evidenceVersion/evidenceSha256: the locally verified installation evidence, nil for a typed workspace
    ///   - backendPinned: whether the NStack service identity is pinned for this connection
    ///   - connectionCurrent: whether the signer, origin and service identity still match that evidence
    ///   - bundled: the Ambulando package this build ships
    public static func classify(evidenceVersion: Int64?, evidenceSha256: String?, backendPinned: Bool, connectionCurrent: Bool,
                                viewerIsOwner: Bool, bundled: CoreApplicationSchema) -> PersonalInboxAvailability {
        if evidenceVersion == nil && evidenceSha256 == nil && !backendPinned { return .typedWorkspace }
        guard let evidenceVersion, let evidenceSha256, backendPinned, connectionCurrent else { return .connectionUnverified }
        switch bundled.resolve(CoreInstallationStatus(version: evidenceVersion, sha256: evidenceSha256)) {
        case .current: return .available
        case .install: return .schemaUpdateNeeded(installedVersion: evidenceVersion, viewerIsOwner: viewerIsOwner)
        case .unsupported: return .appUpdateNeeded(installedVersion: evidenceVersion)
        }
    }

    /// The notice for a typed workspace from its live installation (the manager's review is offered separately, only for `needsApproval`).
    public static func notice(for state: TypedInboxState) -> String? {
        switch state {
        case .ready: nil
        case .needsApproval(let profile): "The Inbox needs a one-time update that the workspace manager approves (Inbox data v\(profile.version)). Your captures stay saved on this device."
        case .notInstalled: "This workspace has no Ambulando app data yet, so the Inbox cannot sync. Your captures stay saved on this device."
        case .unsupported(let version, _): "This workspace's app data (v\(version)) is not one this app version can extend for the Inbox. Update the app. Your captures stay saved on this device."
        case .unavailable(let code): "The Inbox could not check this workspace right now (\(code)); it will retry. Your captures stay saved on this device."
        }
    }
}
