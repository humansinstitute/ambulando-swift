import Foundation

/// One planned row write. A plan is data: the client sends it through `AppDataClient`, which owns CAS, receipts and retries.
public struct AppDataPlan: @unchecked Sendable {
    public enum Op: String, Sendable { case insert, update, delete }
    public let op: Op
    public let family: AppDataFamily
    public let key: String
    public let mutationId: String
    public let expectedRowVersion: String
    public let data: [String: Any]?

    public var opName: String { op.rawValue }

    public var operation: AppDataTransport.Operation {
        switch op {
        case .insert: .insert(data: data ?? [:])
        case .update: .update(data: data ?? [:], expectedRowVersion: expectedRowVersion)
        case .delete: .delete(expectedRowVersion: expectedRowVersion)
        }
    }
}

/// Ambulando semantics for the generic read-position family, expressed as a planned row write. This is the rule the typed server
/// enforced inside its route (a monotonic watermark) that the client now plans itself. A `nil` plan means there is nothing to send.
/// Reference: `ambulando/sol src/app-data/commands.js` (`planViewAdvance`).
public enum AppDataPlanner {
    public struct ExistingView: Sendable, Equatable {
        public var id: String, rowVersion: Int, viewed: String
        public init(id: String, rowVersion: Int, viewed: String) { self.id = id; self.rowVersion = rowVersion; self.viewed = viewed }
    }

    /// The viewed watermark never moves backwards (the typed route used GREATEST).
    public static func viewAdvance(existing: ExistingView?, newId: String? = nil, type: String, resourceId: String, scopeId: String, channelId: String,
                                   activityVersion: String, mutationId: String) throws -> AppDataPlan? {
        guard AppDataCodec.isBigint(activityVersion), let next = Int64(activityVersion), next >= 0 else { throw AppDataError.invalid("bad_counter", activityVersion) }
        let resource = try AppDataCodec.requireUUID(resourceId, "resource_id")
        guard let existing else {
            let data: [String: Any] = ["resource_type": type, "resource_id": resource, "scope_id": try AppDataCodec.requireUUID(scopeId, "scope_id"),
                                       "channel_id": try AppDataCodec.requireUUID(channelId, "channel_id"), "viewed_activity_version": String(next)]
            return AppDataPlan(op: .insert, family: .resourceViewState, key: newId ?? AppDataCodec.NewRowKey.resourceViewState(type: type, resourceId: resource), mutationId: mutationId,
                               expectedRowVersion: "0", data: data)
        }
        if let current = Int64(existing.viewed), current >= next { return nil }
        return AppDataPlan(op: .update, family: .resourceViewState, key: existing.id, mutationId: mutationId, expectedRowVersion: String(existing.rowVersion),
                           data: ["viewed_activity_version": String(next)])
    }
}
