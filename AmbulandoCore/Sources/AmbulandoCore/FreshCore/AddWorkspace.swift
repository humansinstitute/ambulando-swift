import Foundation

/// The operation an add-workspace failure belongs to. An HTTP status alone never says what was refused.
public enum AddWorkspaceStage: String, Sendable, Equatable {
    case code, reach, identity, list, select, review, approve, open, create
}

/// How a failure should be presented. The view chooses actions from the kind, never from message text.
public enum AddWorkspaceProblemKind: String, Sendable, Equatable {
    case unreachable, noRoute, serverIdentityDiffers, interrupted, notOwner, createRefused, noAccess
    case needsNewerApp, unsupportedServer, notAvailable, pendingOutcome, other
}

public struct AddWorkspaceProblem: Sendable, Equatable {
    public let kind: AddWorkspaceProblemKind
    public let title: String
    public let detail: String
    /// Exact error text for Technical details; never the headline.
    public let technical: String
    public init(kind: AddWorkspaceProblemKind, title: String, detail: String, technical: String) {
        self.kind = kind; self.title = title; self.detail = detail; self.technical = technical
    }
}

public enum AddWorkspaceError: LocalizedError, Equatable, Sendable {
    case serverIdentityDiffers(String)
    case noSupportedRoute
    case unsupportedServer
    public var errorDescription: String? {
        switch self {
        case .serverIdentityDiffers(let server): "This code belongs to a different server than the one saved for \(server)."
        case .noSupportedRoute: "This connection code has no route this device can use."
        case .unsupportedServer: "This NStack doesn't support everything Ambulando needs yet."
        }
    }
}

/// Operation-specific wording for add-workspace failures. Wording follows the shared vocabulary:
/// NStack (the server), workspace, connection code, account, set up Ambulando.
public enum AddWorkspaceErrors {
    public static func problem(for error: Error, stage: AddWorkspaceStage, server: String, workspace: String? = nil, account: String? = nil) -> AddWorkspaceProblem {
        let technical = error.localizedDescription
        func make(_ kind: AddWorkspaceProblemKind, _ title: String, _ detail: String) -> AddWorkspaceProblem {
            AddWorkspaceProblem(kind: kind, title: title, detail: detail, technical: technical)
        }
        let named = workspace ?? "this workspace"
        let who = account.map { " (your account \($0))" } ?? ""
        func http(_ status: Int) -> AddWorkspaceProblem? {
            switch (status, stage) {
            case (403, .create):
                return make(.createRefused, "Only this NStack's admin can create workspaces", "Choose an existing workspace instead.")
            case (403, .review), (403, .approve):
                return make(.notOwner, "Ambulando isn't set up in \(named) yet", "Only its owner can do that\(who).")
            case (401, _), (403, _):
                let action = stage == .list ? "list workspaces on" : stage == .open || stage == .select ? "open \(named) on" : "connect to"
                return make(.noAccess, "Your account can't \(action) \(server)", "Your account\(account.map { " (\($0))" } ?? "") isn't allowed to do this. Ask the NStack admin to check its access.")
            case (404, .select), (404, .open), (404, .list):
                return make(.notAvailable, "\(named) isn't available to your account", "It may have been removed, or your access ended. Check again to refresh the list.")
            default: return nil
            }
        }
        if let known = error as? AddWorkspaceError {
            switch known {
            case .serverIdentityDiffers(let saved):
                return make(.serverIdentityDiffers, "This code is for a different server",
                            "It belongs to a different server than the one saved for \(saved). Don't continue unless you expected this change.")
            case .noSupportedRoute:
                return make(.noRoute, "No usable route", "This connection code has no route this device can use. iPhone connects over HTTPS only.")
            case .unsupportedServer:
                return make(.unsupportedServer, "\(server) isn't ready for Ambulando", "This NStack doesn't support everything Ambulando needs yet. Ask its admin to update it.")
            }
        }
        if let identity = error as? IdentityError, identity == .locked || identity == .signerMismatch || identity == .accountMismatch {
            return make(.interrupted, "Connection interrupted", "Your account was locked or changed, or the connection code was edited. Start again.")
        }
        if let core = error as? FreshCoreError {
            switch core.code {
            case "identity_changed", "backend_boundary_changed", "installation_boundary_changed", "workspace_selection_changed", "backend_service_changed":
                return make(.interrupted, "Connection interrupted", "Your account was locked, the code changed or you chose another workspace. Start again.")
            case "application_update_required", "installation_not_current":
                return make(.needsNewerApp, "\(named) needs a newer Ambulando", "Its data model is newer than this version of Ambulando. Update Ambulando, then try again.")
            case "required_core_capability_unavailable":
                return make(.unsupportedServer, "\(server) isn't ready for Ambulando", "This NStack doesn't support everything Ambulando needs yet. Ask its admin to update it.")
            case "application_newer_installed":
                return make(.needsNewerApp, "\(named) needs a newer Ambulando", "Its data model is newer than this version of Ambulando. Update Ambulando, then try again.")
            case "application_upgrade_unavailable":
                return make(.needsNewerApp, "This Ambulando can't update \(named)", "Its data model isn't one this version of Ambulando can update safely. Update Ambulando, then try again.")
            case "installation_conflict", "installation_preview_mismatch", "approval_not_confirmed", "installation_base_changed":
                return make(.pendingOutcome, "Setup didn't finish", "\(named) changed while it was being set up. Nothing was lost; check again to see where it stands.")
            default: break
            }
            if let status = core.status { if let mapped = http(status) { return mapped } }
        }
        if let tower = error as? TowerError, case .http(let status, _, _) = tower, let mapped = http(status) { return mapped }
        if error is URLError {
            return make(.unreachable, "Couldn't reach \(server)", "Check your connection and that \(server) is running. Ambulando didn't switch to another route.")
        }
        #if os(macOS) || os(iOS)
        if error is MacFipsError {
            return make(.unreachable, "Couldn't reach \(server) over FIPS", "Ambulando didn't switch to another route.")
        }
        #endif
        if let tower = error as? TowerError {
            switch tower {
            case .descriptor, .malformed:
                return make(.unsupportedServer, "\(server) didn't answer as an NStack", "Check the connection code or address, then try again.")
            case .unsafeOrigin, .fipsNotSupported, .unsafePath:
                return make(.noRoute, "That address can't be used", tower.localizedDescription)
            default: break
            }
        }
        return make(.other, "Setup didn't finish", "Nothing was lost. Try again; details are under Technical details.")

    }
}

/// How a workspace row reads in the chooser, derived only from its verified installation status.
public enum AddWorkspaceChip: String, Sendable, Equatable {
    case ready, needsSetup, ownerMustSetUp, updateNeeded, ownerMustUpdate, needsNewerApp
    public var label: String {
        switch self {
        case .ready: "Ready"
        case .needsSetup: "Needs setup"
        case .ownerMustSetUp: "Owner must set up"
        case .updateNeeded: "Update needed"
        case .ownerMustUpdate: "Owner must update"
        case .needsNewerApp: "Needs newer Ambulando"
        }
    }
    public static func chip(status: CoreInstallationStatus, schema: CoreApplicationSchema, isOwner: Bool) -> AddWorkspaceChip {
        if !status.installed { return isOwner ? .needsSetup : .ownerMustSetUp }
        // Installation profiles decide: an installed profile is ready; a declared base can be updated by its owner;
        // anything else (newer, or an unknown base) is not something approval here can fix.
        switch schema.resolve(status) {
        case .current: return .ready
        case .install: return isOwner ? .updateNeeded : .ownerMustUpdate
        case .unsupported: return .needsNewerApp
        }
    }
}

/// Plain-language review copy. The full signed change set stays in Technical details.
public enum AddWorkspaceCopy {
    private static let tableLabels = ["messages": "Chat messages", "threads": "Conversations", "scopes": "Projects and areas", "channels": "Channels",
        "tasks": "Tasks", "docs": "Documents", "files": "Files", "canvases": "Canvases", "personal_pins": "Your pins",
        "private_preferences": "Your preferences", "resource_view_states": "Your reading progress"]

    public static func changes(_ review: CoreInstallationReview) -> String {
        guard let rows = review.changes.values else { return "Review the full requested changes in Technical details." }
        if rows.isEmpty { return "No additional changes requested." }
        let order = ["channels", "threads", "messages", "tasks", "docs", "files", "canvases", "scopes", "personal_pins", "private_preferences", "resource_view_states"]
        let tables = Set(rows.compactMap { $0["table"]?.text })
        let named = order.filter(tables.contains).compactMap { tableLabels[$0] }
        return named.isEmpty ? "\(rows.count) workspace data changes requested." : "Adds: \(named.joined(separator: ", ")). Existing data stays in place."
    }

    public static func permissions(_ review: CoreInstallationReview) -> String {
        guard case .object(let verbs)? = review.manifest["verbs"] else { return "Review the requested permissions in Technical details." }
        let labels = ["ambulando.read": "read the content you can access", "ambulando.write": "create and change content where you have permission"]
        let known = ["ambulando.read", "ambulando.write"].filter(verbs.keys.contains).compactMap { labels[$0] }
        if known.isEmpty { return "Review the requested permissions in Technical details." }
        let extra = verbs.keys.contains { labels[$0] == nil } ? " Other permissions are listed in Technical details." : ""
        return "Ambulando will be able to " + known.joined(separator: " and ") + "." + extra
    }

    /// `acme.example`, or a shortened FIPS peer such as `npub1abcdef…uvwxyz.fips`.
    public static func serverName(origin: String) -> String {
        guard let url = URL(string: origin), let host = url.host else { return origin }
        if host.hasSuffix(".fips"), host.count > 24 { return host.prefix(12) + "…" + host.dropLast(".fips".count).suffix(6) + ".fips" }
        return host
    }

    public static func shortId(_ npub: String) -> String { npub.count > 12 ? "…" + npub.suffix(6) : npub }
}

public extension CoreInstallationStatus {
    /// A newer installed data model than this app can read is not something approval can fix.
    func isNewer(than schema: CoreApplicationSchema) -> Bool {
        if installed, case .unsupported(newer: true) = schema.resolve(self) { return true }
        return false
    }
    /// Installed at one of this build's declared profiles.
    func isCurrent(for schema: CoreApplicationSchema) -> Bool {
        if case .current = schema.resolve(self) { return true }
        return false
    }
}

/// Resume record for an interrupted setup. The code is the public signed connection code; no secret is stored.
public struct AddWorkspaceDraft: Codable, Sendable, Equatable {
    public let account: String
    public let code: String
    public let mode: String?
    public let workspaceId: String
    public let workspaceName: String
    public init(account: String, code: String, mode: String?, workspaceId: String, workspaceName: String) {
        self.account = account; self.code = code; self.mode = mode; self.workspaceId = workspaceId; self.workspaceName = workspaceName
    }
    public static func key(account: String) -> String { "add-workspace.draft:" + WorkspaceBoundary.digest([account]) }
    public func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    public static func decode(_ text: String, account: String) -> AddWorkspaceDraft? {
        guard let value = try? JSONDecoder().decode(AddWorkspaceDraft.self, from: Data(text.utf8)), value.account == account else { return nil }
        return value
    }
}

public enum AddWorkspaceRoutes {
    /// Native clients with a local FIPS transport can offer both routes.
    public static func supported(_ modes: [String]) -> [String] {
        #if os(macOS) || os(iOS)
        return modes
        #else
        return modes.filter { $0 == "https" }
        #endif
    }
    public static func label(_ mode: String) -> String { mode == "fips" ? "FIPS" : "HTTPS" }
}

/// Which setup path an address takes, from the capabilities its signed descriptor verified.
public enum AddWorkspacePath: Sendable, Equatable {
    case core, legacy
    public static func choose(capabilities: [String]) -> AddWorkspacePath {
        capabilities.contains("workspaces.core.v1") && !capabilities.contains("flightdeck.pg") ? .core : .legacy
    }
}
