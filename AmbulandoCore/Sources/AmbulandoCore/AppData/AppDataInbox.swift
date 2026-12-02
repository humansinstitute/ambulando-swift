import Foundation

/// The viewer's personal Deck/Home inbox state, planned client-side as app-owned commands over the actor-private generic row of release 2
/// (`resource_view_states` with `inbox_version`, `inbox_dismissed_activity_version`, `inbox_unread_activity_version`). The server only
/// supplies row-version CAS and receipts; every rule below is Ambulando's and is pure, so two clients (and the web planner) can share
/// golden vectors. All counters are exact signed 64-bit integers, travelling as decimal strings.
///
/// Rules: Done stores `max(existing dismissal, observed activity)`; restore (Undo) clears it; Mark unread sets the override to the observed
/// activity and clears the dismissal; a read advances the watermark to `max(old, observed)` and ends the override only when the observed
/// version covers it (even when the watermark itself does not move); a dismissal survives a read. A command that changes nothing produces
/// no write and no token bump. Dismissing never marks anything read and never touches the source record.
public enum AppDataInbox {
    /// The stored row as the planner reads it.
    public struct Row: Sendable, Equatable {
        public var id: String
        public var rowVersion: Int
        public var viewed: Int64
        public var inboxVersion: Int
        public var dismissedThrough: Int64?
        public var unreadOverride: Int64?
        public init(id: String, rowVersion: Int, viewed: Int64, inboxVersion: Int = 0, dismissedThrough: Int64? = nil, unreadOverride: Int64? = nil) {
            self.id = id; self.rowVersion = rowVersion; self.viewed = viewed; self.inboxVersion = inboxVersion
            self.dismissedThrough = dismissedThrough; self.unreadOverride = unreadOverride
        }

        /// A live row of the legacy table in its typed shape (release 2 carries the inbox keys).
        public init?(_ row: AppDataRow) {
            guard !row.tombstone, let t = row.typedObject, let version = Int(row.rowVersion), let viewed = AppDataInbox.counter(t["viewed_activity_version"]) else { return nil }
            self.init(id: row.id, rowVersion: version, viewed: viewed, inboxVersion: flexibleInt(t["inbox_version"]) ?? 0,
                      dismissedThrough: AppDataInbox.counter(t["inbox_dismissed_activity_version"]), unreadOverride: AppDataInbox.counter(t["inbox_unread_activity_version"]))
        }
    }

    /// What the viewer asked for. `observed` is the activity version the card showed.
    public enum Command: Sendable, Equatable {
        case dismiss(observed: Int64)
        case restore
        case markUnread(observed: Int64)
        /// An actual read. It carries no inbox token: it never conflicts on one, it replans against the newer row.
        case view(observed: Int64)
    }

    public enum Outcome: @unchecked Sendable {
        /// Nothing changes; the stored row already says it.
        case noop
        /// The card was decided against an older inbox token (another device changed the inbox first); adopt the stored row, do not replay.
        case conflict
        case write(AppDataPlan)
    }

    /// Where the resource lives; needed to create the first row of a natural key.
    public struct Resource: Sendable, Equatable {
        public var type: String, id: String, scopeId: String, channelId: String
        public init(type: String, id: String, scopeId: String, channelId: String) { self.type = type; self.id = id; self.scopeId = scopeId; self.channelId = channelId }
    }

    static func counter(_ value: Any?) -> Int64? {
        if value == nil || value is NSNull { return nil }
        if let s = value as? String { return AppDataCodec.isBigint(s) ? Int64(s) : nil }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n) { return n.int64Value }
        return nil
    }

    /// The new field values a command produces from a row; nil when nothing changes.
    public static func apply(_ command: Command, to row: Row) -> Row? {
        var next = row
        switch command {
        case .dismiss(let observed):
            next.dismissedThrough = max(row.dismissedThrough ?? observed, observed)
        case .restore:
            next.dismissedThrough = nil
        case .markUnread(let observed):
            next.unreadOverride = observed; next.dismissedThrough = nil
        case .view(let observed):
            next.viewed = max(row.viewed, observed)
            if let override = row.unreadOverride, observed >= override { next.unreadOverride = nil }
        }
        let inboxChanged = next.dismissedThrough != row.dismissedThrough || next.unreadOverride != row.unreadOverride
        guard inboxChanged || next.viewed != row.viewed else { return nil }
        if inboxChanged { next.inboxVersion = row.inboxVersion + 1 }
        return next
    }

    /// Plans one command. `expectedInboxVersion` is the token the card was decided against (ignored for a read). `existing == nil` means no
    /// row of the natural key exists yet: it is created with expected row version 0 and the deterministic id of the key.
    public static func plan(_ command: Command, existing: Row?, expectedInboxVersion: Int, resource: Resource, mutationId: String) throws -> Outcome {
        if case .view = command {} else if (existing?.inboxVersion ?? 0) != expectedInboxVersion { return .conflict }
        // A first row starts at watermark 0 and token 0: the pre-existing source counters supply the real cursor when the two are joined.
        let base = existing ?? Row(id: AppDataCodec.NewRowKey.resourceViewState(type: resource.type, resourceId: resource.id), rowVersion: 0, viewed: 0)
        // The token is a 32-bit column: a command that would overflow it is refused, never wrapped.
        if base.inboxVersion >= Int(Int32.max) { throw AppDataError.invalid("inbox_version_overflow", resource.id) }
        guard let next = apply(command, to: base) else {
            // A first row for a no-op command still does not exist: there is nothing to say.
            return .noop
        }
        if existing == nil {
            var data: [String: Any] = ["resource_type": resource.type, "resource_id": try AppDataCodec.requireUUID(resource.id, "resource_id"),
                                       "scope_id": try AppDataCodec.requireUUID(resource.scopeId, "scope_id"), "channel_id": try AppDataCodec.requireUUID(resource.channelId, "channel_id"),
                                       "viewed_activity_version": String(next.viewed), "inbox_version": next.inboxVersion]
            data["inbox_dismissed_activity_version"] = next.dismissedThrough.map(String.init) ?? NSNull()
            data["inbox_unread_activity_version"] = next.unreadOverride.map(String.init) ?? NSNull()
            return .write(AppDataPlan(op: .insert, family: resource.type == "file" ? .fileResourceViewState : .resourceViewState, key: base.id, mutationId: mutationId, expectedRowVersion: "0", data: data))
        }
        var data: [String: Any] = [:]
        if next.viewed != base.viewed { data["viewed_activity_version"] = String(next.viewed) }
        if next.dismissedThrough != base.dismissedThrough { data["inbox_dismissed_activity_version"] = next.dismissedThrough.map(String.init) ?? NSNull() }
        if next.unreadOverride != base.unreadOverride { data["inbox_unread_activity_version"] = next.unreadOverride.map(String.init) ?? NSNull() }
        if next.inboxVersion != base.inboxVersion { data["inbox_version"] = next.inboxVersion }
        return .write(AppDataPlan(op: .update, family: resource.type == "file" ? .fileResourceViewState : .resourceViewState, key: base.id, mutationId: mutationId, expectedRowVersion: String(base.rowVersion), data: data))
    }
}

/// The exact request(s) of one queued item, stored durably BEFORE they are sent. A retry after a lost response resends these bytes with the
/// same mutation id (the server replays its receipt); only an explicit rejection replaces an entry, with a new mutation id.
public struct AppDataFrozenPlans: Sendable {
    private var plans: [String: Data] = [:]
    public init(_ data: Data?) {
        guard let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["v"] as? Int == 1,
              let stored = object["plans"] as? [String: String] else { return }
        plans = stored.compactMapValues { Data(base64Encoded: $0) }
    }
    public func plan(_ key: String) -> AppDataPlan? { plans[key].flatMap(AppDataPlan.init(frozen:)) }
    /// The read profile the request was decided and first sent under. A request stored without one was sent under release 2 (the only profile that
    /// ever stored one), so a missing value reads as release 2: a retry or rebase never changes the profile header of an attempt.
    public func profile(_ key: String) -> AppDataProfile {
        plans[key].flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }.flatMap { ($0["profile"] as? String).flatMap(AppDataProfile.init(rawValue:)) } ?? .v53
    }
    /// The source-provider selection a (file) command was decided under; nil for a command that has none.
    public func selection(_ key: String) -> String? {
        plans[key].flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }.flatMap { $0["selection"] as? String }
    }
    public mutating func set(_ key: String, _ plan: AppDataPlan, profile: AppDataProfile, selection: String? = nil) throws { plans[key] = try plan.frozen(profile: profile, selection: selection) }
    public mutating func clear(_ key: String) { plans[key] = nil }
    public func encoded() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["v": 1, "plans": plans.mapValues { $0.base64EncodedString() }], options: [.sortedKeys])
    }
}

extension AppDataPlan {
    /// The plan as stable JSON (sorted keys), the form that is persisted and resent.
    func frozen(profile: AppDataProfile, selection: String? = nil) throws -> Data {
        var object: [String: Any] = ["profile": profile.rawValue, "op": op.rawValue, "family": family.rawValue, "key": key, "mutationId": mutationId, "expectedRowVersion": expectedRowVersion]
        if let data { object["data"] = data }
        if let selection { object["selection"] = selection }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    init?(frozen: Data) {
        guard let o = (try? JSONSerialization.jsonObject(with: frozen)) as? [String: Any], let opName = o["op"] as? String, let op = Op(rawValue: opName),
              let familyName = o["family"] as? String, let family = AppDataFamily(rawValue: familyName), let key = o["key"] as? String,
              let mutation = o["mutationId"] as? String, let expected = o["expectedRowVersion"] as? String else { return nil }
        self.init(op: op, family: family, key: key, mutationId: mutation, expectedRowVersion: expected, data: o["data"] as? [String: Any])
    }
}
