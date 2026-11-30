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

/// Ambulando semantics for the generic families, expressed as planned row writes. These are the rules the typed server
/// enforced inside its routes (insert-if-absent, unpin keeps the row, monotonic watermarks) that App Data cannot enforce, so
/// the client does. A `nil` plan means there is nothing to send. Reference: `ambulando/sol src/app-data/commands.js`.
public enum AppDataPlanner {
    public struct ExistingPin: Sendable, Equatable {
        public var id: String, rowVersion: Int, pinned: Bool
        public var channelId: String?, scopeId: String?, rootRecordId: String?
        public init(id: String, rowVersion: Int, pinned: Bool, channelId: String? = nil, scopeId: String? = nil, rootRecordId: String? = nil) {
            self.id = id; self.rowVersion = rowVersion; self.pinned = pinned; self.channelId = channelId; self.scopeId = scopeId; self.rootRecordId = rootRecordId
        }
    }

    public struct ExistingView: Sendable, Equatable {
        public var id: String, rowVersion: Int, viewed: String
        public init(id: String, rowVersion: Int, viewed: String) { self.id = id; self.rowVersion = rowVersion; self.viewed = viewed }
    }

    public struct ExistingOrder: Sendable, Equatable {
        public var id: String, rowVersion: Int
        public init(id: String, rowVersion: Int) { self.id = id; self.rowVersion = rowVersion }
    }

    static func nullable(_ s: String?) -> Any { s ?? NSNull() }

    /// Pin or unpin. Unpin keeps the row (a tombstone-like `pinned=false`), so a stale device cannot resurrect it; an explicit
    /// repin starts again at `order_position` null.
    public static func pin(existing: ExistingPin?, newId: String? = nil, type: String, resourceId: String, pinned: Bool, pinnedAt: String?,
                           channelId: String? = nil, scopeId: String? = nil, rootRecordId: String? = nil, mutationId: String) throws -> AppDataPlan? {
        guard AppDataCodec.pinTypes.contains(type) else { throw AppDataError.invalid("bad_pin_type", type) }
        let resource = try AppDataCodec.requireUUID(resourceId, "resource_id")
        guard let existing else {
            let data: [String: Any] = ["resource_type": type, "resource_id": resource, "thread_id": nullable(type == "thread" ? resource : nil),
                                       "channel_id": nullable(channelId), "scope_id": nullable(scopeId), "root_record_id": nullable(rootRecordId),
                                       "pinned": pinned, "pinned_at": nullable(pinned ? pinnedAt : nil), "order_position": NSNull()]
            return AppDataPlan(op: .insert, family: .personalPin, key: newId ?? AppDataCodec.NewRowKey.personalPin(type: type, resourceId: resource), mutationId: mutationId,
                               expectedRowVersion: "0", data: data)
        }
        if existing.pinned == pinned { return nil }
        let data: [String: Any] = pinned
            ? ["pinned": true, "pinned_at": nullable(pinnedAt), "order_position": NSNull(), "channel_id": nullable(channelId ?? existing.channelId),
               "scope_id": nullable(scopeId ?? existing.scopeId), "root_record_id": nullable(rootRecordId ?? existing.rootRecordId)]
            : ["pinned": false]
        return AppDataPlan(op: .update, family: .personalPin, key: existing.id, mutationId: mutationId, expectedRowVersion: String(existing.rowVersion), data: data)
    }

    public struct OrderedPin: Sendable, Equatable {
        public var id: String, type: String, resourceId: String, pinned: Bool, pinnedAt: String?, orderPosition: Int?, rowVersion: Int
        public init(id: String, type: String, resourceId: String, pinned: Bool, pinnedAt: String?, orderPosition: Int?, rowVersion: Int) {
            self.id = id; self.type = type; self.resourceId = resourceId; self.pinned = pinned; self.pinnedAt = pinnedAt; self.orderPosition = orderPosition; self.rowVersion = rowVersion
        }
        var name: String { "\(type):\(resourceId)" }
    }

    /// Display order of active pins: unpositioned first (newest pin first, then name), then by position.
    public static func orderPins(_ pins: [OrderedPin]) -> [OrderedPin] {
        func time(_ p: OrderedPin) -> TimeInterval { p.pinnedAt.flatMap(AppDataTime.parse)?.timeIntervalSince1970 ?? 0 }
        return pins.filter(\.pinned).sorted { a, b in
            switch (a.orderPosition, b.orderPosition) {
            case (nil, nil): return time(a) != time(b) ? time(a) > time(b) : a.name < b.name
            case (nil, _): return true
            case (_, nil): return false
            case let (x?, y?): return x != y ? x < y : a.name < b.name
            }
        }
    }

    /// Move one pin before another (`before == nil` moves to the end): one CAS update per row whose position changes. This is not
    /// atomic (App Data has no cross-row transaction in the released profile); a stale plan conflicts and recovers from a fresh read.
    public static func pinOrder(pins: [OrderedPin], move: String, before: String?, mutationId: String) throws -> [AppDataPlan] {
        var ordered = orderPins(pins)
        guard let from = ordered.firstIndex(where: { $0.name == move }) else { throw AppDataError.invalid("pin_order_target_missing", move) }
        if before == move { throw AppDataError.invalid("invalid_pin_order", move) }
        let moved = ordered.remove(at: from)
        let at: Int
        if let before { guard let i = ordered.firstIndex(where: { $0.name == before }) else { throw AppDataError.invalid("pin_order_anchor_missing", before) }; at = i } else { at = ordered.count }
        ordered.insert(moved, at: at)
        return ordered.enumerated().compactMap { index, pin in
            pin.orderPosition == index ? nil
                : AppDataPlan(op: .update, family: .personalPin, key: pin.id, mutationId: "\(mutationId).\(index)", expectedRowVersion: String(pin.rowVersion), data: ["order_position": index])
        }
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

    public static func scopeOrder(existing: ExistingOrder?, newId: String? = nil, scopeIds: [String], mutationId: String) throws -> AppDataPlan {
        guard Set(scopeIds).count == scopeIds.count else { throw AppDataError.invalid("bad_scope_order", "") }
        let ids = try scopeIds.map { try AppDataCodec.requireUUID($0, "scope_ids") }
        guard let existing else {
            return AppDataPlan(op: .insert, family: .scopeOrder, key: newId ?? AppDataCodec.NewRowKey.scopeOrder, mutationId: mutationId, expectedRowVersion: "0", data: ["scope_ids": ids])
        }
        return AppDataPlan(op: .update, family: .scopeOrder, key: existing.id, mutationId: mutationId, expectedRowVersion: String(existing.rowVersion), data: ["scope_ids": ids])
    }
}
