import Foundation

public struct DeckInboxSnapshot: Sendable, Equatable {
    public var items: [DeckActivity.Item] = []
    public var viewStates: [String: ViewStateRecord] = [:]
    public var channelLabels: [String: String] = [:]
    public var inProgress = DeckActivity.InProgressSummary()
    public var people = PeopleDirectory()
    public var kindCounts: [DeckActivity.Kind: Int] = [:]
    public init(items: [DeckActivity.Item] = [], viewStates: [String: ViewStateRecord] = [:], channelLabels: [String: String] = [:],
                inProgress: DeckActivity.InProgressSummary = .init(), people: PeopleDirectory = PeopleDirectory(),
                kindCounts: [DeckActivity.Kind: Int] = [:]) {
        self.items = items; self.viewStates = viewStates; self.channelLabels = channelLabels
        self.inProgress = inProgress; self.people = people; self.kindCounts = kindCounts
    }
}

/// The Deck Inbox read for one workspace and context, shared by the platforms' Deck cards.
public enum DeckInboxLoader {
    public static func load(store: LocalStore, workspaceId w: String, context: WorkContext,
                            viewer: String?, origin: String?, windowed: Bool = true,
                            inProgressLimit: Int = 5) async throws -> DeckInboxSnapshot {
        var sources = DeckActivity.Sources()
        // The channel filter is read from the store on every load. A filter captured when the query started would be
        // empty for a context restored before its workspace's channels synced, and no later change could correct it.
        let channelRows = try await store.reader.channels(workspaceId: w)
        // A typed workspace's private Inbox conversation (its captures) belongs to the Inbox, never to Deck activity.
        let inboxChannels = SidebarNavigation.typedInboxChannelIds(channelRows)
        let channelIds = scopedChannelIds(context, channels: channelRows)?.filter { !inboxChannels.contains($0) }
        async let threads = store.reader.deckThreads(workspaceId: w, channelIds: channelIds, viewerNpub: viewer)
        async let tasks = store.reader.tasks(workspaceId: w, scopeId: context.scopeId, channelId: context.channelId)
        async let docs = store.reader.docs(workspaceId: w, scopeId: context.scopeId)
        async let files = store.reader.files(workspaceId: w, channelId: context.channelId)
        async let states = store.reader.viewStates(workspaceId: w)
        async let taskComments = store.reader.deckCommentActivity(workspaceId: w, parent: .task, viewerNpub: viewer)
        async let docComments = store.reader.deckCommentActivity(workspaceId: w, parent: .doc, viewerNpub: viewer)
        async let activities = store.reader.agentActivities(workspaceId: w, channelIds: channelIds)
        let people = try await store.reader.people(workspaceId: w)
        let names = people.names
        sources.channelScopes = Dictionary(channelRows.map { ($0.id, $0.scopeId) }, uniquingKeysWith: { a, _ in a })
        sources.threads = try await threads.filter { !inboxChannels.contains($0.channelId) }
        sources.tasks = try await tasks.filter { !inboxChannels.contains($0.channelId ?? "") }
        sources.docs = try await docs.filter { !inboxChannels.contains($0.channelId ?? "") }
        sources.files = try await files.filter { !inboxChannels.contains($0.channelId ?? "") }
        sources.viewStates = try await states
        sources.taskComments = try await taskComments
        sources.docComments = try await docComments
        sources.activities = try await activities.filter { !inboxChannels.contains($0.channelId) }
        sources.now = ServerClock.shared.now(origin: origin)
        sources.viewerNpub = viewer
        let types = try await store.reader.attentionTypes(workspaceId: w)
        let items = types.deck(DeckActivity.inbox(sources, context: context, windowed: windowed))
        let inProgress = DeckActivity.inProgressTasks(sources, context: context, limit: inProgressLimit)
        var counts: [DeckActivity.Kind: Int] = [:]
        for item in items where !windowed || !item.isDismissed { counts[item.kind, default: 0] += 1 }
        return DeckInboxSnapshot(items: items,
                                 viewStates: Dictionary(sources.viewStates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                                 channelLabels: Dictionary(channelRows.map { ($0.id, SidebarNavigation.label($0, viewerNpub: viewer, names: names)) }, uniquingKeysWith: { a, _ in a }),
                                 inProgress: inProgress,
                                 people: people,
                                 kindCounts: counts)
    }

    /// Channels whose activity the context shows; nil is every channel (Home). A named channel needs no list at all.
    public static func scopedChannelIds(_ context: WorkContext, channels: [ChannelRecord]) -> [String]? {
        guard let scopeId = context.scopeId else { return nil }
        if let channelId = context.channelId { return [channelId] }
        return channels.filter { $0.scopeId == scopeId }.map(\.id)
    }
}
