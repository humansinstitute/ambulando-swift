import Foundation

/// One principal's whole permission set on a channel (typed Tower serialises grants as bundles).
public struct ChannelGrantBundle: Sendable, Equatable {
    public let actorId: String?
    public let npub: String?
    public let isGroup: Bool
    public let permissions: Set<String>
    public init(actorId: String?, npub: String?, isGroup: Bool, permissions: Set<String>) {
        self.actorId = actorId; self.npub = npub; self.isGroup = isGroup; self.permissions = permissions
    }
}

/// The typed Tower operations the Inbox space needs; the production adapter signs them, tests use memory.
public protocol TypedInboxPort: Sendable {
    func scopes() async throws -> [ScopeRecord]
    func channels(scopeId: String) async throws -> [ChannelRecord]
    func members() async throws -> [MemberRecord]
    func createScope(name: String, description: String) async throws -> ScopeRecord
    /// Creates the channel; `grants` are explicit custom permission sets (actor id -> permissions). The creator also receives Tower's default bundle.
    func createChannel(scopeId: String, name: String, description: String, metadata: CoreJSON, grants: [String: Set<String>]) async throws -> ChannelRecord
    func grants(channelId: String) async throws -> [ChannelGrantBundle]
    /// Replaces one actor's whole bundle with exactly `permissions`.
    func replaceGrant(channelId: String, actorId: String, permissions: Set<String>) async throws
    func removeGrant(channelId: String, actorId: String) async throws
    /// A fresh single-channel read (nil when it is gone) with its current `row_version` and whether this Tower honours `expected_row_version`.
    func readChannel(channelId: String) async throws -> VersionedChannel?
    /// Saves `prompt` as the channel's `agent_chat.context_prompt` only if the channel's `row_version` is still `channel`'s, with the metadata
    /// merge done server-side under that check. Throws `ChannelVersionConflict` when the channel changed; never writes unconditionally.
    func saveContextPromptIfUnchanged(channel: ChannelRecord, prompt: String) async throws -> ChannelRecord
}

/// A channel read together with whether its Tower supports conditional PATCH (`concurrency.conditional_patch = expected_row_version`).
public struct VersionedChannel: Sendable, Equatable {
    public let channel: ChannelRecord
    public let conditionalPatch: Bool
    public init(channel: ChannelRecord, conditionalPatch: Bool) { self.channel = channel; self.conditionalPatch = conditionalPatch }
}

/// The channel changed since it was read, so the conditional write was refused and nothing was written.
public struct ChannelVersionConflict: Error, Equatable, Sendable {
    public init() {}
}

/// The Inbox channel's default instructions, saved as `metadata.agent_chat.context_prompt` so ordinary agent dispatch carries the app
/// contract. The text is the Autopilot document `docs/ambulando-inbox-channel-defaults.md` verbatim; Tower accepts at most 8000 characters.
public enum TypedInboxChannelDefaults {
    public static let maxCharacters = 8_000

    public static func bundled() throws -> String {
        guard let url = Bundle.module.url(forResource: "inbox-channel-defaults", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { throw FreshCoreError("inbox_channel_defaults_missing") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxCharacters else { throw FreshCoreError("inbox_channel_defaults_too_long") }
        return trimmed
    }
}

public enum TypedInboxSpaceState: Sendable, Equatable {
    /// The private Inbox channel exists and carries exactly the owner's and the assigned Chief of Staff's reviewed grants.
    case ready(channel: ChannelRecord, cosActorId: String?)
    /// No Inbox channel of this owner exists yet.
    case needsProvision(inboxScope: ScopeRecord?)
    /// A channel claims to be the Inbox but is shared beyond the owner and the assigned agent, or cannot be checked. Never used.
    case unsafe(String)
}

extension ChannelRecord {
    fileprivate var rawObject: [String: Any] { (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:] }
    var recordStateIsRemoved: Bool { ["deleted", "access_removed", "revoked"].contains(rawObject["record_state"] as? String ?? "") }
    var createdAtSortKey: String { rawObject["created_at"] as? String ?? "" }
}

extension ScopeRecord {
    fileprivate var rawObject: [String: Any] { (try? JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:] }
    var recordStateIsRemoved: Bool { ["deleted", "access_removed", "revoked"].contains(rawObject["record_state"] as? String ?? "") }
    var createdAtSortKey: String { rawObject["created_at"] as? String ?? "" }
    var isArchived: Bool { rawObject["archived_at"] as? String != nil }
}

/// The owner's private Inbox channel on a typed workspace. Tower authorises a channel only through grants on that exact channel, so
/// the channel is as private as its grants. The client therefore reads the grants before every use and refuses the channel if
/// anyone other than the owner and one workspace agent holds access, or if either holds a permission outside the reviewed set; it
/// repairs only those two principals' bundles, never anyone else's.
public struct TypedInboxSpace: Sendable {
    public static let channelKey = "ambulando.inbox"
    public static let scopeName = "Inbox"
    public static let channelName = "Inbox"

    let port: TypedInboxPort
    let viewerNpub: String
    let owner: Set<String>
    let chiefOfStaff: Set<String>
    let defaultInstructions: String?

    /// `defaultInstructions` is the channel's default context prompt; nil loads the bundled text.
    public init(port: TypedInboxPort, viewerNpub: String, owner: Set<String>, chiefOfStaff: Set<String>, defaultInstructions: String? = nil) {
        self.port = port; self.viewerNpub = viewerNpub; self.owner = owner; self.chiefOfStaff = chiefOfStaff; self.defaultInstructions = defaultInstructions
    }

    public static func channelMetadata(owner: String, instructions: String = "") -> CoreJSON {
        .object(["system_key": .string(channelKey), "personal_inbox": .object(["schema_version": .integer(1), "owner_npub": .string(owner)]),
                 "agent_chat": .object(["enabled": .bool(true), "context_prompt": .string(instructions), "activation": .string(AgentChatConfig.activation)])])
    }

    private func instructions() throws -> String { try defaultInstructions ?? TypedInboxChannelDefaults.bundled() }

    /// Fills an empty channel default so an owner mention reaches the agent with the app contract. A saved prompt, including one the
    /// owner edited, is never replaced: the write is conditional on the channel's `row_version`, so an edit that lands between the read
    /// and the write makes Tower refuse it (we re-read and look again). A Tower that does not advertise conditional PATCH would accept
    /// the write unconditionally, so on such a server the repair is skipped rather than attempted.
    private func withDefaultInstructions(_ channel: ChannelRecord) async throws -> ChannelRecord {
        func isEmpty(_ c: ChannelRecord) -> Bool { AgentChatConfig.contextPrompt(c.metadata).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard isEmpty(channel) else { return channel }
        var current = channel
        for _ in 0..<Self.repairAttempts {
            guard let fresh = try await port.readChannel(channelId: channel.id) else { return current }
            current = fresh.channel
            guard isEmpty(current), fresh.conditionalPatch else { return current }
            do { return try await port.saveContextPromptIfUnchanged(channel: current, prompt: try instructions()) }
            catch is ChannelVersionConflict { continue }
        }
        return current
    }

    private static let repairAttempts = 3

    private static func metadata(_ channel: ChannelRecord) -> [String: Any]? { channel.rawObject["metadata"] as? [String: Any] }

    public static func isChannel(_ channel: ChannelRecord, of viewer: String) -> Bool {
        guard channel.kind == "channel", !channel.recordStateIsRemoved, channel.rawObject["archived_at"] as? String == nil,
              let meta = metadata(channel) else { return false }
        return meta["system_key"] as? String == channelKey && (meta["personal_inbox"] as? [String: Any])?["owner_npub"] as? String == viewer
    }

    /// Any typed Inbox channel by its marker, whoever owns it (only the owner's is ever visible); used to keep it out of Deck activity.
    public static func isAnyInboxChannel(_ channel: ChannelRecord) -> Bool {
        // Navigation calls this for every channel on every recompute: skip the JSON parse unless the marker text is present at all.
        guard channel.raw.range(of: markerBytes) != nil else { return false }
        return metadata(channel)?["system_key"] as? String == channelKey
    }
    private static let markerBytes = Data(channelKey.utf8)

    /// Tower scopes carry no metadata, so the shared scope is found by name; the channel's privacy never depends on it.
    public static func isInboxScope(_ scope: ScopeRecord) -> Bool {
        !scope.recordStateIsRemoved && !scope.isArchived && scope.kind != "dm" && (scope.name == scopeName || scope.name.hasPrefix("\(scopeName) ("))
    }

    private func findScope() async throws -> ScopeRecord? {
        try await port.scopes().filter(Self.isInboxScope).min { ($0.createdAtSortKey, $0.id) < ($1.createdAtSortKey, $1.id) }
    }

    private func findChannel() async throws -> ChannelRecord? {
        var found: [ChannelRecord] = []
        for scope in try await port.scopes() where scope.kind != "dm" && !scope.recordStateIsRemoved && !scope.isArchived {
            found += try await port.channels(scopeId: scope.id).filter { $0.scopeId == scope.id && Self.isChannel($0, of: viewerNpub) }
        }
        return found.min { ($0.createdAtSortKey, $0.id) < ($1.createdAtSortKey, $1.id) }
    }

    /// Reads without writing.
    public func resolve() async throws -> TypedInboxSpaceState {
        guard let channel = try await findChannel() else { return .needsProvision(inboxScope: try await findScope()) }
        return try await verify(channel)
    }

    private func verify(_ channel: ChannelRecord) async throws -> TypedInboxSpaceState {
        let members = try await port.members()
        let me = members.first { $0.npub == viewerNpub }
        let agents = Dictionary(members.filter { $0.kind == "agent" }.map { ($0.actorId, $0) }, uniquingKeysWith: { a, _ in a })
        let grants: [ChannelGrantBundle]
        do { grants = try await port.grants(channelId: channel.id) }
        catch is CancellationError { throw CancellationError() }
        catch { return .unsafe("The Inbox could not be checked, so it was not used.") }
        var owned = false
        var cos: String?
        for g in grants {
            if g.isGroup { return .unsafe("The Inbox is shared with a group, so it was not used.") }
            else if g.npub == viewerNpub || (g.actorId != nil && g.actorId == me?.actorId) {
                guard g.permissions == owner else { return .unsafe("Your Inbox grant is not the reviewed one.") }
                owned = true
            } else if let id = g.actorId, agents[id] != nil {
                guard cos == nil else { return .unsafe("More than one agent can reach the Inbox.") }
                guard g.permissions == chiefOfStaff else { return .unsafe("The agent's Inbox grant is not the reviewed one.") }
                cos = id
            } else {
                return .unsafe("The Inbox is shared with someone other than you and one agent, so it was not used.")
            }
        }
        guard owned else { return .unsafe("You do not hold the Inbox, so it was not used.") }
        return .ready(channel: channel, cosActorId: cos)
    }

    /// Explicit workspace owner action. The typed server always adds the creator. Until
    /// that grant is removed the recipient refuses to use the empty channel.
    func prepareMemberInbox(workspace: String, recipient: String) async throws {
        let people = try await port.members().filter { $0.workspaceId == workspace && $0.kind == "human" }
        guard let me = people.first(where: { $0.npub == viewerNpub }),
              let target = people.first(where: { $0.npub == recipient }), target.actorId != me.actorId else {
            throw PersonalInboxValidationError("invalid_inbox_member", message: "Refresh the workspace and choose another person.")
        }
        let scope: ScopeRecord
        if let existing = try await findScope() { scope = existing }
        else { scope = try await port.createScope(name: Self.scopeName, description: "Personal capture Inbox") }
        guard scope.workspaceId == workspace, Self.isInboxScope(scope) else { throw TowerError.malformed("Inbox scope") }
        let name = "Inbox (" + SHA256Hex.of(Data(recipient.utf8)).prefix(16) + ")"
        let channel: ChannelRecord
        let visible = try await port.channels(scopeId: scope.id)
        if let existing = visible.first(where: { Self.isChannel($0, of: recipient) || $0.name == name }) {
            channel = existing
        } else {
            channel = try await port.createChannel(scopeId: scope.id, name: name, description: "Private Inbox",
                metadata: Self.channelMetadata(owner: recipient, instructions: try instructions()), grants: [target.actorId: owner])
        }
        guard channel.workspaceId == workspace, channel.scopeId == scope.id, channel.name == name,
              Self.isChannel(channel, of: recipient) else { throw TowerError.malformed("Inbox channel") }
        let grants = try await port.grants(channelId: channel.id)
        guard grants.count == 2, !grants.contains(where: { $0.isGroup }),
              grants.contains(where: { $0.actorId == target.actorId && ($0.npub == nil || $0.npub == recipient) && $0.permissions == owner }),
              grants.contains(where: { $0.actorId == me.actorId && ($0.npub == nil || $0.npub == viewerNpub) && $0.permissions.contains("channel.grants.manage") }) else {
            throw PersonalInboxValidationError("unexpected_inbox_access", message: "Inbox access could not be verified. No grants were changed.")
        }
        try await port.removeGrant(channelId: channel.id, actorId: me.actorId)
    }

    /// Idempotently provisions the scope (when none) and channel, then makes both principals' bundles exactly the reviewed ones.
    public func ensure(cosNpub: String?) async throws -> TypedInboxSpaceState {
        let members = try await port.members()
        guard let me = members.first(where: { $0.npub == viewerNpub }) else { return .unsafe("You are not a member of this workspace.") }
        var cos: MemberRecord?
        if let cosNpub {
            guard let agent = members.first(where: { $0.npub == cosNpub && $0.kind == "agent" }) else { return .unsafe("The Chief of Staff is not an agent of this workspace.") }
            cos = agent
        }
        var channel = try await findChannel()
        if channel == nil {
            // A scope of this name that another member created may not be visible to this person; take a distinct name rather than fail.
            let scope: ScopeRecord
            if let existing = try await findScope() { scope = existing }
            else {
                do { scope = try await port.createScope(name: Self.scopeName, description: "Personal capture Inbox") }
                catch TowerError.http(let status, _, _) where status == 409 {
                    scope = try await port.createScope(name: "\(Self.scopeName) (\(viewerNpub.suffix(6)))", description: "Personal capture Inbox")
                }
            }
            channel = try await port.createChannel(scopeId: scope.id, name: Self.channelName, description: "Private Inbox: visible only to you and your Chief of Staff.",
                                                   metadata: Self.channelMetadata(owner: viewerNpub, instructions: try instructions()), grants: cos.map { [$0.actorId: chiefOfStaff] } ?? [:])
        }
        guard var channel else { throw TowerError.malformed("channel") }
        // Tower gives a channel's creator its default bundle; the reviewed owner bundle excludes the producer permission.
        let grants = try await port.grants(channelId: channel.id)
        let agentIds = Set(members.filter { $0.kind == "agent" }.map(\.actorId))
        guard grants.allSatisfy({ !$0.isGroup && ($0.actorId == me.actorId || $0.npub == viewerNpub || agentIds.contains($0.actorId ?? "")) }) else {
            return .unsafe("Another person or group still has access. Ask the workspace owner to finish private Inbox setup.")
        }
        channel = try await withDefaultInstructions(channel)
        let mine = grants.first { !$0.isGroup && ($0.actorId == me.actorId || $0.npub == viewerNpub) }
        if mine == nil || mine?.permissions != owner { try await port.replaceGrant(channelId: channel.id, actorId: me.actorId, permissions: owner) }
        for g in grants {
            guard let id = g.actorId, !g.isGroup, id != me.actorId, agentIds.contains(id) else { continue }
            if cos == nil || id != cos?.actorId { try await port.removeGrant(channelId: channel.id, actorId: id) }   // a previously assigned agent
        }
        if let cos, grants.first(where: { $0.actorId == cos.actorId })?.permissions != chiefOfStaff {
            try await port.replaceGrant(channelId: channel.id, actorId: cos.actorId, permissions: chiefOfStaff)
        }
        return try await verify(channel)
    }
}

/// The typed Tower operations of `TypedInboxPort`, signed with the workspace's existing client.
public struct TowerTypedInboxPort: TypedInboxPort {
    let api: TowerAPI
    let workspaceId: String
    let appNpub: String

    public init(api: TowerAPI, workspaceId: String, appNpub: String) { self.api = api; self.workspaceId = workspaceId; self.appNpub = appNpub }

    private var base: String { get throws { try TowerAPI.base(workspaceId) } }
    private func grantsPath(_ channelId: String) throws -> String { try base + "/channels/" + TowerAPI.uuid(channelId) + "/grants" }

    private func send(_ method: String, _ path: String, _ body: CoreJSON? = nil) async throws -> CoreJSON {
        let data = try await api.client.request(method: method, path: path, appNpub: appNpub, jsonBody: try body?.canonicalData())
        return data.isEmpty ? .object([:]) : try CoreJSON.parse(data)
    }

    public func scopes() async throws -> [ScopeRecord] { try await api.scopes(workspaceId: workspaceId, appNpub: appNpub) }
    public func channels(scopeId: String) async throws -> [ChannelRecord] { try await api.channels(workspaceId: workspaceId, scopeId: scopeId, appNpub: appNpub) }
    public func members() async throws -> [MemberRecord] { try await api.members(workspaceId: workspaceId, appNpub: appNpub) }

    public func createScope(name: String, description: String) async throws -> ScopeRecord {
        let o = try await send("POST", try base + "/scopes", .object(["name": .string(name), "description": .string(description), "kind": .string("custom")]))
        guard let row = o["scope"] else { throw TowerError.malformed("scope") }
        return try ScopeRecord(raw: row.canonicalData())
    }

    public func createChannel(scopeId: String, name: String, description: String, metadata: CoreJSON, grants: [String: Set<String>]) async throws -> ChannelRecord {
        let list = grants.sorted { $0.key < $1.key }.map { actor, permissions -> CoreJSON in
            .object(["principal_type": .string("person"), "principal_id": .string(actor.lowercased()), "permissions": .array(permissions.sorted().map(CoreJSON.string))])
        }
        let o = try await send("POST", try base + "/scopes/" + TowerAPI.uuid(scopeId) + "/channels",
                               .object(["name": .string(name), "kind": .string("channel"), "description": .string(description), "metadata": metadata, "grants": .array(list)]))
        guard let row = o["channel"] else { throw TowerError.malformed("channel") }
        return try ChannelRecord(raw: row.canonicalData())
    }

    public func grants(channelId: String) async throws -> [ChannelGrantBundle] {
        let o = try await send("GET", try grantsPath(channelId))
        guard let rows = o["grants"]?.values else { throw TowerError.malformed("channel grants") }
        return try rows.map { g in
            let principal = g["principal"]
            let isGroup = g["principal_type"]?.text == "group" || principal?["type"]?.text == "group"
            guard let permissions = g["permissions"]?.values else { throw TowerError.malformed("channel grants") }
            return ChannelGrantBundle(actorId: (principal?["actor_id"]?.text ?? principal?["id"]?.text ?? g["principal_id"]?.text)?.lowercased(),
                                      npub: principal?["npub"]?.text, isGroup: isGroup, permissions: Set(permissions.compactMap(\.text)))
        }
    }

    public func replaceGrant(channelId: String, actorId: String, permissions: Set<String>) async throws {
        _ = try await send("PUT", try grantsPath(channelId) + "/person/" + TowerAPI.uuid(actorId.lowercased()),
                           .object(["permissions": .array(permissions.sorted().map(CoreJSON.string))]))
    }

    public func readChannel(channelId: String) async throws -> VersionedChannel? {
        let o: CoreJSON
        do { o = try await send("GET", try base + "/channels/" + TowerAPI.uuid(channelId)) }
        catch TowerError.http(let status, _, _) where status == 404 { return nil }
        guard let row = o["channel"] else { throw TowerError.malformed("channel") }
        let channel = try ChannelRecord(raw: row.canonicalData())
        guard channel.workspaceId == workspaceId, channel.id == channelId.lowercased() else { throw TowerError.malformed("channel") }
        // Older Towers serialise a literal row_version of 1 and ignore expected_row_version; only the explicit marker proves the check is enforced.
        let conditional = o["concurrency"]?["conditional_patch"]?.text == "expected_row_version" && channel.rowVersion >= 1
        return VersionedChannel(channel: channel, conditionalPatch: conditional)
    }

    public func saveContextPromptIfUnchanged(channel: ChannelRecord, prompt: String) async throws -> ChannelRecord {
        let metadata = try CoreJSON.parse(JSONSerialization.data(withJSONObject: AgentChatConfig.write(channel.metadata, contextPrompt: prompt)))
        let o: CoreJSON
        do { o = try await send("PATCH", try base + "/channels/" + TowerAPI.uuid(channel.id), .object(["expected_row_version": .integer(Int64(channel.rowVersion)), "metadata": metadata])) }
        catch TowerError.http(let status, let code, _) where status == 409 && code == "channel_version_conflict" { throw ChannelVersionConflict() }
        guard let row = o["channel"] else { throw TowerError.malformed("channel") }
        let saved = try ChannelRecord(raw: row.canonicalData())
        guard saved.workspaceId == workspaceId, saved.id == channel.id, saved.rowVersion > channel.rowVersion else { throw TowerError.malformed("channel") }
        return saved
    }

    public func removeGrant(channelId: String, actorId: String) async throws {
        let result = try await send("DELETE", try grantsPath(channelId) + "/person/" + TowerAPI.uuid(actorId.lowercased()))
        guard (result["revoked"]?.number ?? 0) > 0 else { throw TowerError.malformed("Inbox grant removal") }
    }
}
