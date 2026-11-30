import Foundation

/// How one family of one workspace is reached right now, with the client when it is generic.
public struct AppDataAccess: Sendable {
    public let route: AppDataRoute
    public let client: AppDataClient?
    public let boundary: AppDataBoundary?

    static let typed = AppDataAccess(route: .typed, client: nil, boundary: nil)
}

extension TowerAPI {
    /// Resolves the route of a family inside this connection's boundary (origin + signer + app + workspace). A Tower that was never
    /// opted in answers `.typed` without any request, so the original workspace never sees a generic call.
    public func appDataAccess(_ family: AppDataFamily, workspaceId: String, appNpub: String) async -> AppDataAccess {
        guard let signer = client.signer, let hex = try? await signer.publicKeyHex(), let signerNpub = NostrKeys.npub(publicKeyHex: hex),
              let context = try? AppDataContext(workspaceId: workspaceId, appNpub: appNpub) else { return .typed }
        let boundary = AppDataBoundary(origin: client.origin, signerNpub: signerNpub, appNpub: appNpub, workspaceId: workspaceId)
        let route = await appData.route(family, boundary: boundary, client: client)
        return AppDataAccess(route: route, client: route == .generic ? AppDataClient(client: client, context: context) : nil, boundary: boundary)
    }

    /// The error a reader sees while a generic family is suspended: cached rows stay, nothing is replaced or wiped.
    static var appDataSuspended: TowerError { .http(status: 503, code: "app_data_suspended", stage: nil) }

    // MARK: Generic reads in typed shapes

    func genericPins(_ c: AppDataClient) async throws -> (pins: [PinRecord], deleted: [String], ordering: Bool) {
        let all = try await c.readAll(.personalPin)
        let pins = try all.upserts.compactMap { row -> PinRecord? in
            guard let typed = row.typed else { return nil }
            let pin = try PinRecord(raw: typed)
            guard pin.workspaceId == c.context.workspaceId, pin.id == row.id else { throw TowerError.malformed("personal pins") }
            return pin
        }
        // Order positions are stored on the rows themselves, so ordering is always supported through App Data.
        return (pins, all.deletes.map(\.id), true)
    }

    func genericScopeOrder(_ c: AppDataClient) async throws -> (ids: [String], row: AppDataRow?) {
        let all = try await c.readAll(.scopeOrder)
        guard let row = all.upserts.first, let typed = row.typedObject else { return ([], nil) }
        let ids = ((typed["scope_ids"] as? [String]) ?? []).filter { UUID(uuidString: $0) != nil }.map { $0.lowercased() }
        return (ids, row)
    }

    /// `type:resource` → viewed watermark, from the generic rows.
    func genericViewed(_ c: AppDataClient) async throws -> [String: Int] {
        var viewed: [String: Int] = [:]
        for row in try await c.readAll(.resourceViewState).upserts {
            guard let typed = row.typedObject, let type = typed["resource_type"] as? String, let id = typed["resource_id"] as? String,
                  let value = flexibleInt(typed["viewed_activity_version"]) else { continue }
            viewed[type + ":" + id] = value
        }
        return viewed
    }

    /// Typed states carry server-computed activity and attention counters that the generic row does not, so the typed read stays the
    /// source of those and only the personal watermark is taken from App Data. The watermark never moves backwards: the larger wins.
    static func overlay(_ states: [ViewStateRecord], viewed: [String: Int]) -> [ViewStateRecord] {
        states.map { state in
            guard let generic = viewed[state.id], generic > state.viewedActivityVersion else { return state }
            var next = ViewStateRecord(workspaceId: state.workspaceId, resourceType: state.resourceType, resourceId: state.resourceId, scopeId: state.scopeId,
                                       channelId: state.channelId, activityVersion: state.activityVersion, viewedActivityVersion: generic,
                                       attentionActivityVersion: state.attentionActivityVersion, mentionActivityVersion: state.mentionActivityVersion,
                                       channelMentionsOnly: state.channelMentionsOnly, rowVersion: state.rowVersion, updatedAt: state.updatedAt)
            next.attentionEligible = state.attentionEligible
            return next
        }
    }
}
