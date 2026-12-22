import Foundation

// Unified Agents: one row per agent public key, merged from this device's helper,
// the account's encrypted `ambulando-agents-v1`/`-v2` records and the current workspace.
// Pure value logic shared by Mac and iPhone; views and sync stay platform specific.

/// Account-level state of the owner's desired profile for one agent.
public enum OwnedAgentStatus: String, Sendable, Equatable {
    /// Host receipt matches the latest desired profile, or no edit has been made.
    case upToDate = "Up to date"
    /// Saved locally or on the service, waiting for the matching host receipt.
    case pending = "Pending"
    /// The host or another editor changed the profile first; nothing was overwritten.
    case conflict = "Conflict"
    /// The host rejected the request (invalid, replayed or a legacy edit after migration).
    case failed = "Failed"
}

/// Why editing is not offered. Authority comes only from verified host records.
public enum OwnedAgentEditBlock: String, Sendable, Equatable {
    case checking = "Checking which agent records this host supports."
    case waiting = "Waiting for the host to apply the previous change."
    case multipleHosts = "More than one host reports this agent. Edit it on the Mac that runs it."
    case hostWithdrawn = "The host no longer runs this agent for your account."
    case legacyDraft = "An earlier edit was saved for the previous record format. Review it first."
    case legacyHost = "This host uses the previous record format. Update Ambulando on that Mac to edit here."
}

public struct OwnedAgentEntry: Identifiable, Sendable, Equatable {
    public var id: String { agent }
    public let agent: String
    /// The single verified host snapshot used for display and as the edit base.
    public var snapshot: AccountAgent
    /// All verified host snapshots for this agent in the active namespace.
    public var hosts: [AccountAgent]
    public var namespace: AgentMailbox.Namespace
    public var seen: Date?
    /// Service copy of the desired profile (`p_`) or v1 edit (`e_`) for the snapshot host.
    public var desired: AccountAgent?
    /// Local draft not yet acknowledged, in the active namespace.
    public var queued: AccountAgent?
    /// v1 drafts held on this device after the host moved to v2. Never sent automatically.
    public var legacyQueued: [AccountAgent]
    public var status: OwnedAgentStatus
    public var block: OwnedAgentEditBlock?
    /// Revision of the existing desired-profile slot; a new edit writes the next one.
    public var previousRevision: String

    public var title: String { snapshot.displayName.isEmpty ? snapshot.name : snapshot.displayName }
    public var canEdit: Bool { block == nil }

    /// A new draft with a fresh request, frozen against the current host base.
    public func draft() throws -> AccountAgent {
        guard block == nil else { throw AgentMailbox.invalid }
        return try snapshot.pending(after: previousRevision, namespace: namespace)
    }

    /// Explicit review of a v1 draft held on this device: its editable fields seed a new v2 draft.
    /// The caller discards the legacy draft only after the new one is queued.
    public func draft(adopting legacy: AccountAgent) throws -> AccountAgent {
        guard block == .legacyDraft, namespace == .v2, legacyQueued.contains(where: { $0.request == legacy.request }) else {
            throw AgentMailbox.invalid
        }
        var value = try snapshot.pending(after: previousRevision, namespace: .v2)
        value.name = legacy.name
        value.displayName = legacy.displayName
        value.about = legacy.about
        value.instructions = legacy.instructions
        return value
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.agent == b.agent && a.snapshot.revision == b.snapshot.revision && a.snapshot.key == b.snapshot.key &&
        a.hosts.map(\.key) == b.hosts.map(\.key) && a.namespace == b.namespace && a.seen == b.seen &&
        a.desired?.revision == b.desired?.revision && a.queued?.request == b.queued?.request &&
        a.legacyQueued.map(\.request) == b.legacyQueued.map(\.request) && a.status == b.status &&
        a.block == b.block && a.previousRevision == b.previousRevision
    }
}

public enum OwnedAgentRoster {
    /// Seconds after the last host heartbeat before a host is shown offline.
    public static let offlineAfter: TimeInterval = 180

    /// - Parameters:
    ///   - legacy: v1 state (read fallback and old hosts).
    ///   - current: v2 state, from a fresh read or the previous cache.
    ///   - currentKnown: whether `current` came from a successful read or cache. Without it,
    ///     a host that already moved to v2 cannot be ruled out, so no edit is offered.
    public static func entries(legacy: AgentMailbox.State, current: AgentMailbox.State,
                               currentKnown: Bool) -> [OwnedAgentEntry] {
        func snapshots(_ state: AgentMailbox.State) -> [String: [AccountAgent]] {
            Dictionary(grouping: state.records.values.filter { $0.key == $0.id }, by: \.agent)
        }
        let v2 = snapshots(current), v1 = snapshots(legacy)
        var result = [OwnedAgentEntry]()
        for agent in Set(v2.keys).union(v1.keys) {
            let legacyDrafts = legacy.queued.values.filter { $0.agent == agent }.sorted { $0.request < $1.request }
            if let hosts = v2[agent]?.sorted(by: { $0.host < $1.host }), let host = hosts.first {
                let key = AccountAgent.profileKey(agent: agent)
                let record = current.records[key]
                let desired = record?.spendingRequest == nil ? record : nil
                let queued = current.queued[key]
                var entry = OwnedAgentEntry(agent: agent, snapshot: host, hosts: hosts, namespace: .v2,
                                            seen: current.seen[host.id], desired: desired, queued: queued,
                                            legacyQueued: legacyDrafts, status: .upToDate, block: nil,
                                            previousRevision: record?.revision ?? "0")
                let target = desired.flatMap { value in hosts.first { $0.host == value.host } }
                entry.status = status(snapshot: target ?? host, desired: desired, queued: queued,
                                      staleTarget: desired != nil && target == nil)
                if !legacyDrafts.isEmpty && queued == nil { entry.status = .conflict }
                entry.block = hosts.count > 1 ? .multipleHosts
                    : host.status == "offline" ? .hostWithdrawn
                    : !legacyDrafts.isEmpty ? .legacyDraft
                    : queued != nil || entry.status == .pending ? .waiting : nil
                result.append(entry)
            } else if let hosts = v1[agent]?.sorted(by: { $0.host < $1.host }), let host = hosts.first {
                let desired = legacy.records[host.editKey]
                let queued = legacy.queued[host.editKey]
                var entry = OwnedAgentEntry(agent: agent, snapshot: host, hosts: hosts, namespace: .v1,
                                            seen: legacy.seen[host.id], desired: desired, queued: queued,
                                            legacyQueued: [], status: .upToDate, block: nil,
                                            previousRevision: desired?.revision ?? "0")
                entry.status = status(snapshot: host, desired: desired, queued: queued, staleTarget: false)
                entry.block = !currentKnown ? .checking
                    : hosts.count > 1 ? .multipleHosts
                    : queued != nil || entry.status == .pending ? .waiting : nil
                result.append(entry)
            }
        }
        return result.sorted { ($0.title.lowercased(), $0.agent) < ($1.title.lowercased(), $1.agent) }
    }

    static func status(snapshot: AccountAgent, desired: AccountAgent?, queued: AccountAgent?,
                       staleTarget: Bool) -> OwnedAgentStatus {
        if let queued {
            // Another editor took this revision first. Keep the draft until it is reviewed.
            if let desired, desired.request != queued.request,
               (UInt64(queued.revision) ?? 0) <= (UInt64(desired.revision) ?? 0) { return .conflict }
            return .pending
        }
        guard let desired else { return snapshot.status == "rejected" ? .failed : snapshot.status == "conflict" ? .conflict : .upToDate }
        if staleTarget { return .conflict }
        guard snapshot.request == desired.request else { return .pending }
        switch snapshot.status {
        case "conflict": return .conflict
        case "rejected": return .failed
        default: return .upToDate
        }
    }

    /// v1 drafts are delivered only while no v2 host is known for their agent.
    public static func legacyDeliverable(current: AgentMailbox.State, currentKnown: Bool) -> @Sendable (AccountAgent) -> Bool {
        let migrated = Set(current.records.values.filter { $0.key == $0.id }.map(\.agent))
        return { currentKnown && !migrated.contains($0.agent) }
    }

    public static func online(_ entry: OwnedAgentEntry, now: Date) -> Bool {
        entry.snapshot.status != "offline" && (entry.seen.map { now.timeIntervalSince($0) <= offlineAfter } ?? false)
    }
}

// MARK: - Unified rows

/// Agent running on this device, as verified by the local helper for the signed-in account.
public struct LocalAgentSource: Sendable, Equatable {
    public var id, name, deviceName, status: String
    public var picture: String?
    public var linked: Bool
    public init(id: String, name: String, deviceName: String, status: String, picture: String?, linked: Bool) {
        self.id = id; self.name = name; self.deviceName = deviceName; self.status = status
        self.picture = picture; self.linked = linked
    }
}

/// Agent installed in the selected workspace (Autopilot-managed or local), with its capabilities.
public struct WorkspaceAgentSource: Sendable, Equatable {
    public var id, name, status: String
    public var avatar: String?
    public var capabilities: [String]
    public init(id: String, name: String, status: String, avatar: String?, capabilities: [String]) {
        self.id = id; self.name = name; self.status = status; self.avatar = avatar; self.capabilities = capabilities
    }
}

public enum AgentFilter: String, CaseIterable, Sendable {
    case all = "All", mine = "Mine", thisDevice = "This device", workspace = "Workspace"
}

public enum AgentSection: String, CaseIterable, Sendable {
    case overview = "Overview", access = "Access", activity = "Activity", advanced = "Advanced"
}

public struct UnifiedAgent: Identifiable, Sendable, Equatable {
    /// Lowercase agent public key hex.
    public let id: String
    public var local: LocalAgentSource?
    public var owned: OwnedAgentEntry?
    public var workspace: WorkspaceAgentSource?
    // Membership affects filtering only. It must never confer channel installation capabilities.
    private var enrolled = false

    public var name: String {
        if let local, local.linked || owned == nil { return local.name }
        if let owned { return owned.title }
        return local?.name ?? workspace?.name ?? "Agent"
    }
    /// Existing avatar only: account edits never carry a picture.
    public var picture: String? {
        [local?.picture, workspace?.avatar].compactMap { $0 }.first {
            URL(string: $0)?.scheme?.lowercased() == "https"
        }
    }
    public var about: String { owned?.snapshot.about ?? "" }
    public var mine: Bool { owned != nil || local?.linked == true }

    public func matches(_ filter: AgentFilter) -> Bool {
        switch filter {
        case .all: true
        case .mine: mine
        case .thisDevice: local != nil
        case .workspace: workspace != nil || enrolled
        }
    }

    public func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return [name, about, local?.deviceName, owned?.snapshot.machine, workspace?.name]
            .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(q) }
            || (workspace?.capabilities ?? []).contains { $0.localizedCaseInsensitiveContains(q) }
    }

    /// Sections offered for the viewer's authority and the agent's capabilities.
    /// Access needs local authority or a workspace installation; Activity needs a place to act.
    public var sections: [AgentSection] {
        AgentSection.allCases.filter {
            switch $0 {
            case .overview, .advanced: true
            case .access: local?.linked == true || workspace != nil
            case .activity: local?.linked == true || workspace != nil
            }
        }
    }

    public func status(now: Date) -> String {
        if let local, local.linked { return local.status }
        if let owned {
            if owned.status != .upToDate { return owned.status.rawValue }
            return OwnedAgentRoster.online(owned, now: now) ? "Online" : "Offline"
        }
        return workspace?.status ?? local?.status ?? ""
    }

    public static func merge(local: [(agent: String, source: LocalAgentSource)], owned: [OwnedAgentEntry],
                             workspace: [(agent: String, source: WorkspaceAgentSource)], memberKeys: Set<String> = []) -> [UnifiedAgent] {
        var rows = [String: UnifiedAgent]()
        func key(_ value: String) -> String? {
            let lower = value.lowercased()
            return lower.utf8.count == 64 && lower.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) ? lower : nil
        }
        for item in local { if let k = key(item.agent) { rows[k, default: .init(id: k)].local = item.source } }
        for item in owned { if let k = key(item.agent) { rows[k, default: .init(id: k)].owned = item } }
        for item in workspace { if let k = key(item.agent) { rows[k, default: .init(id: k)].workspace = item.source } }
        for k in memberKeys where rows[k] != nil { rows[k]?.enrolled = true }
        return rows.values.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    init(id: String) { self.id = id }
}
