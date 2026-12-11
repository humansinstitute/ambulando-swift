import Foundation

/// How one family of one workspace is reached right now, with the client when it is generic.
public struct AppDataAccess: Sendable {
    public let route: AppDataRoute
    public let client: AppDataClient?
    public let boundary: AppDataBoundary?
    /// The approved profile the workspace proved; set with a generic route.
    public let profile: AppDataProfile?

    static let typed = AppDataAccess(route: .typed, client: nil, boundary: nil, profile: nil)
}

extension TowerAPI {
    /// Resolves the route of a family inside this connection's boundary (origin + signer + app + workspace). A Tower that was never
    /// opted in answers `.typed` without any request, so the original workspace never sees a generic call.
    public func appDataAccess(_ family: AppDataFamily, workspaceId: String, appNpub: String) async -> AppDataAccess {
        // Fresh workspaces keep the existing native facade, whose transport signs only generic core requests.
        // They must never negotiate or write a legacy v5.2/v5.3 storage profile.
        if let services = client.coreServices {
            guard services.app.boundary.workspaceId == workspaceId, services.app.boundary.appNpub == appNpub else { return .init(route: .suspended, client: nil, boundary: nil, profile: nil) }
            return .typed
        }
        guard let signer = client.signer, let hex = try? await signer.publicKeyHex(), let signerNpub = NostrKeys.npub(publicKeyHex: hex),
              (try? AppDataContext(workspaceId: workspaceId, appNpub: appNpub)) != nil else { return .typed }
        let boundary = AppDataBoundary(origin: client.origin, signerNpub: signerNpub, appNpub: appNpub, workspaceId: workspaceId)
        let decision = await appData.decision(family, boundary: boundary, client: client)
        guard decision.route == .generic, let profile = decision.profile,
              let proven = try? AppDataContext(workspaceId: workspaceId, appNpub: appNpub, profile: profile) else {
            return AppDataAccess(route: decision.route, client: nil, boundary: boundary, profile: nil)
        }
        return AppDataAccess(route: .generic, client: AppDataClient(client: client, context: proven), boundary: boundary, profile: profile)
    }

    /// The error a reader sees while a generic family is suspended: cached rows stay, nothing is replaced or wiped.
    static var appDataSuspended: TowerError { .http(status: 503, code: "app_data_suspended", stage: nil) }

    // MARK: Generic reads in typed shapes

    /// One stored actor-private row of the legacy table, read in the typed shape of the view state it belongs to.
    struct GenericView: Equatable {
        var viewed: Int
        var inboxVersion = 0
        var dismissedThrough: Int?
        var unreadOverride: Int?
    }

    /// `type:resource` → the viewer's stored read position and (release 2) personal inbox state, from the generic rows. A row of a type
    /// this build does not know is not part of any card and is skipped, never an error.
    func genericViews(_ c: AppDataClient) async throws -> [String: GenericView] {
        Self.genericViews(try await c.readAll(.resourceViewState).upserts)
    }

    static func genericViews(_ rows: [AppDataRow]) -> [String: GenericView] {
        var views: [String: GenericView] = [:]
        for row in rows {
            guard let typed = row.typedObject, let type = typed["resource_type"] as? String, ViewStateRecord.ResourceType(rawValue: type) != nil, type != "file",
                  let id = typed["resource_id"] as? String, let value = flexibleInt(typed["viewed_activity_version"]) else { continue }
            views[type + ":" + id] = GenericView(viewed: value, inboxVersion: flexibleInt(typed["inbox_version"]) ?? 0,
                                                 dismissedThrough: flexibleInt(typed["inbox_dismissed_activity_version"]),
                                                 unreadOverride: flexibleInt(typed["inbox_unread_activity_version"]))
        }
        return views
    }

    /// Typed states are the source of the activity and attention counters (pre-existing, authorized source reads); the personal state is
    /// App Data's. The watermark never moves backwards (the larger wins). The inbox fields the typed read may also describe are never used:
    /// under release 2 the stored generic row is the only inbox state (no row yet = token 0, nothing dismissed or marked), and under
    /// release 1, which stores none, a card offers neither Done nor Mark unread. Typed file states are dropped here: a file's state
    /// comes only from its own partition joined to the file's row version (`fileInboxStates`), never from the legacy table.
    static func overlay(_ states: [ViewStateRecord], views: [String: GenericView], profile: AppDataProfile) -> [ViewStateRecord] {
        states.filter { $0.resourceType != .file }.map { state in
            let stored = views[state.id]
            var next = ViewStateRecord(workspaceId: state.workspaceId, resourceType: state.resourceType, resourceId: state.resourceId, scopeId: state.scopeId,
                                       channelId: state.channelId, activityVersion: state.activityVersion,
                                       viewedActivityVersion: max(state.viewedActivityVersion, stored?.viewed ?? 0),
                                       attentionActivityVersion: state.attentionActivityVersion, mentionActivityVersion: state.mentionActivityVersion,
                                       channelMentionsOnly: state.channelMentionsOnly, rowVersion: state.rowVersion, updatedAt: state.updatedAt)
            next.attentionEligible = state.attentionEligible
            if profile.hasInbox { next.setInbox(stored?.inboxVersion ?? 0, dismissedThrough: stored?.dismissedThrough, unreadOverride: stored?.unreadOverride) }
            return next
        }
    }
}

extension ViewStateRecord {
    /// The personal inbox verdicts derived from the stored fields: hidden while the dismissal covers the current activity, unread while
    /// attention is unread or the override stands.
    mutating func setInbox(_ version: Int, dismissedThrough: Int?, unreadOverride: Int?) {
        inboxVersion = version; inboxDismissedActivityVersion = dismissedThrough; inboxUnreadActivityVersion = unreadOverride
        inboxDismissed = dismissedThrough.map { activityVersion <= $0 } ?? false
        inboxUnreadFlag = needsAttention || unreadOverride != nil
    }
}
