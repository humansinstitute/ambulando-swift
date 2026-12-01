import Foundation

/// Which store changes can alter a chat screen, and which parts of its snapshot they can alter.
///
/// Each screen reloads only for the tables its reads depend on. Message changes that carry an exact conversation scope
/// are narrowed to the channel (or thread) on screen; changes without a scope, workspace-wide resets (`workspaceId ==
/// nil`) and access removals always reload, so deletion, revocation and relationship changes are never missed.
public enum ChatInvalidation {
    /// Tables read for names and avatars (the workspace directory, its agents and cached public profiles).
    public static let people: Set<StoreTable> = [.members, .agents, .profiles]
    /// Tables read for reactions and unsent edits/deletes of the messages on screen.
    public static let extras: Set<StoreTable> = [.reactions, .writes]

    static let channelTables: Set<StoreTable> = people.union(extras).union([.messages, .threads, .channels, .outbox, .access])
    static let threadTables: Set<StoreTable> = people.union(extras).union([.messages, .threads, .outbox, .access])
    static let inboxTables: Set<StoreTable> = people.union([.messages, .threads, .channels, .scopes, .viewStates, .access])

    private static func inWorkspace(_ key: ChangeKey, _ workspaceId: String) -> Bool {
        key.workspaceId == nil || key.workspaceId == workspaceId
    }

    /// A channel's posts (thread roots and plain posts), titles, pending sends, people and message extras.
    /// Messages of other channels are ignored; their thread roots are not in this feed.
    public static func channel(workspaceId: String, channelId: String) -> @Sendable (ChangeKey) -> Bool {
        { key in
            guard channelTables.contains(key.table), inWorkspace(key, workspaceId) else { return false }
            switch key.table {
            case .messages, .outbox: return key.affectsChannel(workspaceId: workspaceId, channelId: channelId)
            default: return true
            }
        }
    }

    /// One thread (with inherited branch history): its messages, record, pending sends, people and message extras.
    public static func thread(workspaceId: String, channelId: String, threadId: String) -> @Sendable (ChangeKey) -> Bool {
        { key in
            guard threadTables.contains(key.table), inWorkspace(key, workspaceId) else { return false }
            if key.table == .access { return true }
            return key.affectsThread(workspaceId: workspaceId, channelId: channelId, threadId: threadId)
        }
    }

    /// The Chat list of a context. With a channel selected, messages of other channels are ignored; scope and home
    /// contexts span channels and keep every message change. Thread records stay broad (a moved thread is announced
    /// only under its new channel).
    public static func inbox(workspaceId: String, channelId: String?) -> @Sendable (ChangeKey) -> Bool {
        { key in
            guard inboxTables.contains(key.table), inWorkspace(key, workspaceId) else { return false }
            if key.table == .messages {
                if case .channelHistory = key.chatScope { return false }   // catch-up cursors only; no rows changed
                if let channelId { return key.affectsChannel(workspaceId: workspaceId, channelId: channelId) }
            }
            return true
        }
    }
}

extension ChangeKey {
    /// Unknown scopes reload; exact scopes must name this channel. A reparented message is announced under its old
    /// and new conversations, so a message moving out of the channel still reloads it.
    public func affectsChannel(workspaceId: String, channelId: String) -> Bool {
        guard self.workspaceId == nil || self.workspaceId == workspaceId else { return false }
        guard let chatScope else { return true }
        switch chatScope {
        case .conversation(let channel, _): return channel == channelId
        case .channelHistory(let channel): return channel == channelId
        }
    }
}

/// Which parts of a chat snapshot must be read again after a set of changes. `nil` changes (the first read of a query,
/// or a resumed one) and any access removal read everything.
public struct ChatRefresh: Sendable, Equatable {
    public let everything: Bool
    public let tables: Set<StoreTable>

    public init(_ changes: Set<ChangeKey>?) {
        tables = Set((changes ?? []).map(\.table))
        everything = changes == nil || tables.contains(.access)
    }

    public func needs(_ dependencies: Set<StoreTable>) -> Bool { everything || !tables.isDisjoint(with: dependencies) }
    public var people: Bool { needs(ChatInvalidation.people) }
    public var extras: Bool { needs(ChatInvalidation.extras) }
    public var messages: Bool { needs([.messages]) }
    public var outbox: Bool { needs([.outbox]) }
    public var threads: Bool { needs([.threads]) }
    public var channels: Bool { needs([.channels]) }
}
