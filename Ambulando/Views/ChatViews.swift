import AmbulandoCore
import PhotosUI
import AVFoundation
import SwiftUI

/// Scoped to the visible conversation so a focused thread never edits the background channel's composer.
struct ChatMessageEdit: Identifiable {
    let id = UUID()
    let message: MessageRecord
    let body: String
}
#if os(macOS)
/// Environment closure values can invalidate equatable rows on every parent update.
/// Give each composer a stable identity and resolve the binding only when Edit is chosen.
@MainActor final class ChatEditHandler: Equatable {
    typealias Lookup = @MainActor (String) -> (MessageRecord?, MessageExtras)
    private let current: Lookup
    private let edit: Binding<ChatMessageEdit?>
    private weak var model: AppModel?

    init(edit: Binding<ChatMessageEdit?>, model: AppModel, current: @escaping ChatEditHandler.Lookup) {
        self.current = current
        self.edit = edit
        self.model = model
    }

    nonisolated static func == (lhs: ChatEditHandler, rhs: ChatEditHandler) -> Bool { lhs === rhs }

    func begin(_ original: MessageRecord) {
        // AppKit may still be tracking a menu built before a remote revision or removal.
        let (row, extras) = current(original.id)
        guard let model else { return }
        guard let message = row, !message.deleted, message.id == original.id,
              message.workspaceId == original.workspaceId, message.channelId == original.channelId,
              message.threadId == original.threadId, let sender = message.senderNpub,
              sender == model.identity.npub, sender == original.senderNpub else {
            model.notice = "This message is no longer available to edit here. Reopen the message and try again."
            return
        }
        guard edit.wrappedValue == nil else {
            model.notice = "Save or cancel the current edit first."
            return
        }
        let pending = extras.writes[message.id]?.last { $0.kind == .messageEdit }
        edit.wrappedValue = ChatMessageEdit(message: message, body: pending?.string("body") ?? message.body)
    }
}

struct MacEditAction: ViewModifier {
    @State private var action: ChatEditHandler

    init(edit: Binding<ChatMessageEdit?>, model: AppModel, current: @escaping ChatEditHandler.Lookup) {
        _action = State(initialValue: ChatEditHandler(edit: edit, model: model, current: current))
    }

    func body(content: Content) -> some View {
        content.environment(\.editChatMessage, action)
    }
}

/// Pin the displayed page during a gesture without invalidating the view or its live subscription.
@MainActor private final class MacThreadReading {
    var anchor: String?
    init(_ anchor: String?) { self.anchor = anchor }

    /// One ticket per subscription. A cancelled page cannot change a newer page's sampled anchor.
    @MainActor final class Read {
        let reading: MacThreadReading
        private var sampled: String?

        init(_ reading: MacThreadReading) { self.reading = reading }

        func sample() -> String? {
            sampled = reading.anchor
            return sampled
        }

        func needsRetry(_ page: ThreadSnapshot) -> Bool {
            guard sampled != reading.anchor else { return false }
            if let anchor = reading.anchor { return page.messages.first?.id != anchor }
            return page.hasNewer
        }
    }
}
#else
typealias ChatEditHandler = @MainActor (MessageRecord, String) -> Void
#endif

private struct ChatMessageEditActionKey: EnvironmentKey {
    static let defaultValue: ChatEditHandler? = nil
}
extension EnvironmentValues {
    var editChatMessage: ChatEditHandler? {
        get { self[ChatMessageEditActionKey.self] }
        set { self[ChatMessageEditActionKey.self] = newValue }
    }
}

// MARK: Snapshots (plain values read off the main actor)

struct ChannelSnapshot: Sendable, Equatable {
    var title = ""
    var posts: [FeedPost] = []
    var pending: [OutboxItem] = []
    var people = PeopleDirectory()
    var historyComplete = false
    var extras = MessageExtras()
    /// Tower thread titles by thread id, shown on thread roots whose title differs from their text.
    var threadTitles: [String: String] = [:]
    /// Posts that begin a new day (date separator above them), and the day of the newest post.
    var dayStarts: [String: ChatDay] = [:]
    var lastDay: ChatDay?
}

struct ThreadSnapshot: Sendable, Equatable {
    var order: [String] = []
    var windowStart = 0
    var hasEarlier = false
    var hasNewer = false
    var pageIdentity = 0
    var title = ""
    var sessions: [String: AgentSessionLink] = [:]
    var messages: [MessageRecord] = []
    var pending: [OutboxItem] = []
    var people = PeopleDirectory()
    var participants: [String] = []
    var archived = false
    var extras = MessageExtras()
    var dayStarts: [String: ChatDay] = [:]
    var lastDay: ChatDay?
    /// What the focused view's header menu acts on (the whole stored history, not just this page).
    var menu: ThreadMenuInput?
}

/// Reactions and unsent edits/deletes for the messages on screen.
struct MessageExtras: Sendable, Equatable {
    var reactions: [String: [ReactionRecord]] = [:]
    var writes: [String: [WriteItem]] = [:]

    func forMessage(_ id: String) -> Self {
        Self(reactions: reactions[id].map { [id: $0] } ?? [:], writes: writes[id].map { [id: $0] } ?? [:])
    }
}

/// Extras for `ids`. With the extras of an earlier read (`kept`) and no reaction or write change since, those are kept
/// and only messages that were not on screen then are read.
private func messageExtras(_ store: LocalStore, _ workspaceId: String, connectionId: String, ids: [String],
                           kept: (ids: [String], extras: MessageExtras)? = nil, refresh: ChatRefresh = ChatRefresh(nil)) async throws -> MessageExtras {
    guard let kept, !refresh.extras else { return try await readExtras(store, workspaceId, connectionId: connectionId, ids: ids) }
    if kept.ids == ids { return kept.extras }
    let known = Set(kept.ids), shown = Set(ids)
    let added = ids.filter { !known.contains($0) }
    var result = MessageExtras(reactions: kept.extras.reactions.filter { shown.contains($0.key) }, writes: kept.extras.writes.filter { shown.contains($0.key) })
    guard !added.isEmpty else { return result }
    let fresh = try await readExtras(store, workspaceId, connectionId: connectionId, ids: added)
    result.reactions.merge(fresh.reactions) { $1 }
    result.writes.merge(fresh.writes) { $1 }
    return result
}

private func readExtras(_ store: LocalStore, _ workspaceId: String, connectionId: String, ids: [String]) async throws -> MessageExtras {
    #if os(macOS)
    MacHangDiagnostics.shared.mark("chat.extras.read")
    #endif
    async let reactions = store.reader.reactions(workspaceId: workspaceId, targetIds: ids)
    async let writes = store.reader.writes(connectionId: connectionId, workspaceId: workspaceId)
    let wanted = Set(ids)
    let relevant = try await writes.filter { [.messageEdit, .messageDelete, .reactionAdd, .reactionRemove].contains($0.kind) && wanted.contains($0.targetId ?? "") }
    return MessageExtras(reactions: Dictionary(grouping: try await reactions, by: \.targetId), writes: Dictionary(grouping: relevant) { $0.targetId ?? "" })
}

/// Names and avatars for the people of a workspace (Tower directory, agents and cached public profiles).
private func people(_ store: LocalStore, _ target: ChatTarget) async throws -> PeopleDirectory {
    #if os(macOS)
    MacHangDiagnostics.shared.mark("chat.people.read")
    #endif
    return try await store.reader.people(connectionId: target.connectionId, workspaceId: target.workspaceId)
}

// MARK: Scroll following

/// Zero-height marker after the last row; reports whether the newest message is on screen.
private struct NewestSentinel: View {
    @Binding var visible: Bool
    var body: some View {
        Color.clear.frame(height: 1)
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .accessibilityHidden(true)
    }
}

/// Where the reader left each conversation, so closing and reopening it returns to the same message rather than the
/// newest. Kept for the app session, per connection, workspace and thread; a thread left at its newest message is not
/// kept and reopens at the newest.
@MainActor final class ReadingPositions {
    static let shared = ReadingPositions()
    private var anchors: [String: String] = [:]

    private static func key(_ target: ChatTarget) -> String? {
        "\(target.connectionId):\(target.workspaceId):\(target.threadId ?? "channel:" + target.channelId)"
    }

    func anchor(for target: ChatTarget) -> String? { Self.key(target).flatMap { anchors[$0] } }

    /// Records the first message on screen, or forgets the thread when the reader was at the newest message.
    func record(_ target: ChatTarget, firstVisible: String?) {
        guard let key = Self.key(target) else { return }
        anchors[key] = firstVisible
    }

    func removeAll() { anchors.removeAll() }
}

/// The rows currently on screen. A plain reference so scrolling never re-renders the list.
private final class VisibleRows {
    private(set) var ids = Set<String>()
    func set(_ id: String, _ visible: Bool) { if visible { ids.insert(id) } else { ids.remove(id) } }
}

/// Keeps the newest message in view when the user sends one, or when one arrives while they are already at the
/// bottom. Reading older messages is never interrupted.
private struct FollowLatest: ViewModifier {
    let lastId: String?
    let pendingCount: Int
    /// Whether the end of the list is on screen, reported by `NewestSentinel` (scroll geometry is unreliable here:
    /// LazyVStack revises its size estimates while the newest rows stay visible).
    let nearBottom: Bool
    /// A message to open at (top of the screen) instead of the newest: where the reader left a reopened thread.
    var resumeAt: String? = nil
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var lastPending = 0
    @State private var positioned = false
    /// The list was at the newest message when the keyboard started to hide (for example a context menu took focus).
    @State private var restoreOnKeyboard = false

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onKeyboard(willHide: { restoreOnKeyboard = nearBottom }, didShow: {
                // The keyboard came back (menu closed, composer refocused): return to the newest message if the user was
                // there, instead of leaving it hidden behind the composer.
                guard restoreOnKeyboard || nearBottom else { return }
                restoreOnKeyboard = false
                Task { @MainActor in withAnimation(.snappy) { position.scrollTo(edge: .bottom) } }
            })
            .onAppear { positionInitially(lastId) }
            .onChange(of: lastId) { _, id in
                // Rows usually arrive after the first (empty) layout: open at the newest message, once.
                guard positioned else { positionInitially(id); lastPending = pendingCount; return }
                let ownSend = pendingCount > lastPending
                lastPending = pendingCount
                guard id != nil, nearBottom || ownSend else { return }
                // Edge scrolling honours the composer and keyboard insets, unlike scrolling to a row id.
                Task { @MainActor in withAnimation(.snappy) { position.scrollTo(edge: .bottom) } }
            }
            .onChange(of: pendingCount) { _, count in if count < lastPending { lastPending = count } }
    }

    private func positionInitially(_ id: String?) {
        guard !positioned, id != nil else { return }
        positioned = true
        if let resumeAt {
            lastPending = pendingCount
            Task { @MainActor in position.scrollTo(id: resumeAt, anchor: .top) }
        } else {
            Task { @MainActor in position.scrollTo(edge: .bottom) }
        }
    }
}

// MARK: Channel

/// A job's last error, read in its own view so sync status changes do not re-render the surrounding list.
struct SyncErrorNote: View {
    @Environment(AppModel.self) private var model
    let key: String
    var body: some View {
        if let error = model.syncError(forKey: key) { SyncNote(text: error, tone: .warning) }
    }
}

/// Sync state for one channel, in its own view so status changes re-render only this note, never the message list.
private struct ChannelSyncNote: View {
    @Environment(AppModel.self) private var model
    let key: String
    let historyComplete: Bool

    var body: some View {
        if !historyComplete {
            SyncNote(text: model.syncError(forKey: key)
                     ?? (model.identity.npub != nil && model.canRead ? "Loading history…" : "Showing saved messages. Unlock to load history."))
        } else if let error = model.syncError(forKey: key) {
            SyncNote(text: error, tone: .warning)
        }
    }
}

/// A channel's conversations (thread roots), newest at the bottom, with unsent messages inline and a composer
/// that starts a new conversation. Reads only the local store; opening it asks the sync engine for catch-up.
struct ChannelView: View {
    @Environment(AppModel.self) private var model
    let target: ChatTarget
    let workspace: WorkspaceRecord
    let store: LocalStore
    /// The sample-data label of a pushed screen; the Chat root shows the shell's banner instead.
    var pushed = true
    @State private var snapshot = LiveQuery<ChannelSnapshot>(initial: ChannelSnapshot())
    @State private var visibleRows = VisibleRows()
    @State private var limit = 150
    @State private var atNewest = true
    @State private var messageEdit: ChatMessageEdit?
    @State private var resumeAt: String?

    init(target: ChatTarget, workspace: WorkspaceRecord, store: LocalStore, pushed: Bool = true) {
        self.target = target; self.workspace = workspace; self.store = store; self.pushed = pushed
        _resumeAt = State(initialValue: ReadingPositions.shared.anchor(for: target))
    }

    // One Messages view: every conversation is a card here, and one with replies opens its real thread (the web's
    // separate Threads list showed the same conversations again).
    var body: some View {
        messages
        .tabletReadingWidth()
        .background(Amb.background)
        .modifier(PushedFixtureLabel(enabled: pushed))
        .navigationTitle(title)
        .inlineTitle()
        .onAppear { model.openChannel(target.channelId, in: workspace) }
        .onChange(of: model.identity) { _, state in if case .unlocked = state { model.openChannel(target.channelId, in: workspace) } }
    }

    /// The channel label from the sidebar (direct messages are named after their participants).
    private var title: String {
        if let channel = model.navigation.value.channel(target.channelId) {
            let label = model.navigation.value.label(channel)
            return SidebarNavigation.isDirectMessageChannel(channel) ? label : "#\(label)"
        }
        return snapshot.value.title.isEmpty ? "Conversation" : snapshot.value.title
    }

    private var messages: some View {
        VStack(spacing: 0) {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if snapshot.value.posts.count >= limit {
                    Button("Show earlier messages") { limit += 150 }
                        .font(.amb(.footnote).weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                if snapshot.loaded {
                    ChannelSyncNote(key: WorkspaceSync.messagesKey(workspace.id, target.channelId), historyComplete: snapshot.value.historyComplete)
                }
                // Each conversation is a card (sol `.channel-thread-card`); a date label starts each day.
                // One view per element (a lazy stack mis-lays rows whose element yields a varying number of views).
                ForEach(snapshot.value.posts) { post in
                    VStack(spacing: 0) {
                        if let day = snapshot.value.dayStarts[post.id] { DaySeparator(day: day) }
                        // Each row gets only its own reactions and pending writes, so a change to one message redraws one row.
                        PostRow(post: post, people: snapshot.value.people, workspace: workspace, extras: snapshot.value.extras.forMessage(post.id),
                                threadTitle: post.message.threadId.flatMap { snapshot.value.threadTitles[$0] })
                            .equatable()
                            .conversationCard()
                    }
                    .onScrollVisibilityChange(threshold: 0.3) { [visibleRows] in visibleRows.set(post.id, $0) }
                }
                ForEach(snapshot.value.pending) { item in
                    VStack(spacing: 0) {
                        if item.id == snapshot.value.pending.first?.id, snapshot.value.lastDay != ChatDay.today { DaySeparator(day: .today) }
                        OutboxRow(item: item, people: snapshot.value.people).conversationCard()
                    }
                }
                if snapshot.loaded && snapshot.value.posts.isEmpty && snapshot.value.pending.isEmpty && snapshot.value.historyComplete {
                    Text("No messages yet. Start a conversation below.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).frame(maxWidth: .infinity).padding(.vertical, 40)
                }
            }
            .padding(.bottom, 8)
            NewestSentinel(visible: $atNewest)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .modifier(FollowLatest(lastId: snapshot.value.pending.last?.id ?? snapshot.value.posts.last?.id,
                               pendingCount: snapshot.value.pending.count, nearBottom: atNewest, resumeAt: resumeAt))
        .scrollDismissesKeyboard(.interactively)
        .refreshable { model.openChannel(target.channelId, in: workspace, force: true) }
            // A stacked composer (not an inset) so keyboard avoidance shrinks the list itself and the newest
            // message stays visible above the composer.
            Composer(target: target, workspace: workspace, store: store,
                     placeholder: "Message \(title.trimmingCharacters(in: .whitespaces).isEmpty ? "#channel" : title)", editing: $messageEdit)
        }
        #if os(macOS)
        .modifier(MacEditAction(edit: $messageEdit, model: model) { [snapshot] id in
            (snapshot.value.posts.first { $0.message.id == id }?.message, snapshot.value.extras)
        })
        #else
        .environment(\.editChatMessage, { message, body in
            if messageEdit == nil { messageEdit = ChatMessageEdit(message: message, body: body) }
            else { model.notice = "Save or cancel the current edit first." }
        })
        #endif
        .task(id: limit) { start() }
        .onDisappear {
            let first = atNewest ? nil : snapshot.value.posts.first { visibleRows.ids.contains($0.id) }?.id
            ReadingPositions.shared.record(target, firstVisible: first)
            snapshot.pause()
        }
        .onChange(of: snapshot.value.posts.map(\.id)) { _, ids in model.refreshReactions(workspace, scope: target.channelId, messageIds: ids) }
    }

    private var isUnlocked: Bool { if case .unlocked = model.identity { true } else { false } }

    private func start() {
        let target = target, limit = limit, store = store, viewer = model.connection?.signerNpub, resumeAt = resumeAt
        #if os(macOS)
        snapshot.onLoad = { _ in MacHangDiagnostics.shared.mark("channel.query.loaded") }
        #endif
        // Resuming after the screen was out of sight keeps its rows until the fresh read (unless records were removed).
        snapshot.start(store: store, keepingValue: snapshot.loaded, matches: ChatInvalidation.channel(workspaceId: target.workspaceId, channelId: target.channelId)) { changes, previous in
            #if os(macOS)
            MacHangDiagnostics.shared.mark("channel.query.read")
            #endif
            // Only the parts the changes can affect are read again; the first read of a query reads everything.
            let refresh = ChatRefresh(changes)
            let kept = refresh.everything ? nil : previous
            var next = kept ?? ChannelSnapshot()
            if kept == nil || refresh.messages {
                let throughHit: Int
                if let resumeAt { throughHit = try await store.reader.channelFeedLimit(workspaceId: target.workspaceId, channelId: target.channelId, through: resumeAt) }
                else { throughHit = 0 }
                next.posts = try await store.reader.channelFeed(workspaceId: target.workspaceId, channelId: target.channelId, limit: max(limit, throughHit))
                next.historyComplete = try await store.reader.channelSync(workspaceId: target.workspaceId, channelId: target.channelId)?.complete ?? false
                MessageDisplayCache.shared.prepare(next.posts.map(\.message))
                let days = ChatDay.breaks(next.posts, id: \.id, time: \.message.createdAt)
                next.dayStarts = days.starts; next.lastDay = days.last
            }
            if kept == nil || refresh.outbox { next.pending = try await store.reader.outbox(target: target) }
            if kept == nil || refresh.people { next.people = try await people(store, target) }
            if kept == nil || refresh.threads { next.threadTitles = try await store.reader.threadTitles(workspaceId: target.workspaceId, channelId: target.channelId) }
            if kept == nil || refresh.channels || refresh.people {
                let channel = try await store.reader.channel(workspaceId: target.workspaceId, id: target.channelId)
                next.title = channel.map { SidebarNavigation.label($0, viewerNpub: viewer, names: next.people.names) } ?? "Conversation"
            }
            next.extras = try await messageExtras(store, target.workspaceId, connectionId: target.connectionId, ids: next.posts.map(\.id),
                                                  kept: kept.map { ($0.posts.map(\.id), $0.extras) }, refresh: refresh)
            return next
        }
    }
}

// MARK: Thread

struct ThreadView: View {
    /// Measured rows keep restored scroll positions exact. Bound Mac first-frame layout work;
    /// paging uses the same size so reducing the page never skips replies.
    static var renderPageSize: Int {
        #if os(macOS)
        #if DEBUG
        if Bundle.main.bundleIdentifier == "studio.otherstuff.ambulando.mac.test",
           let size = ProcessInfo.processInfo.environment["AMBULANDO_PERF_PAGE_SIZE"].flatMap(Int.init), [20, 50].contains(size) { return size }
        #endif
        return 20
        #else
        return 50
        #endif
    }
    @Environment(AppModel.self) private var model
    let target: ChatTarget
    let workspace: WorkspaceRecord
    let store: LocalStore
    var inlineHeader = false
    @State private var snapshot = LiveQuery<ThreadSnapshot>(initial: ThreadSnapshot())
    @State private var atNewest = true
    @State private var messageEdit: ChatMessageEdit?
    @State private var visibleRows = VisibleRows()
    #if os(macOS)
    @State private var reading: MacThreadReading
    private var windowAnchor: String? {
        get { reading.anchor }
        nonmutating set { reading.anchor = newValue }
    }
    #else
    @State private var windowAnchor: String?
    #endif
    @State private var pageIdentity = 0
    /// Where the reader left this thread last time it was open (nil: open at the newest message).
    @State private var resumeAt: String?
    /// The newest agent activity line shown at the end of the thread.
    @State private var session: AgentSessionLink?
    @State private var activityTail = ""

    init(target: ChatTarget, workspace: WorkspaceRecord, store: LocalStore, inlineHeader: Bool = false) {
        self.inlineHeader = inlineHeader
        self.target = target
        self.workspace = workspace
        self.store = store
        #if os(macOS)
        _artefacts = State(initialValue: MacThreadArtefacts.takeConfirmedDraft(for: target) ?? MacThreadArtefacts())
        #endif
        let saved = ReadingPositions.shared.anchor(for: target)
        _resumeAt = State(initialValue: saved)
        _atNewest = State(initialValue: saved == nil)
        #if os(macOS)
        _reading = State(initialValue: MacThreadReading(saved))
        #else
        _windowAnchor = State(initialValue: saved)
        #endif
    }

    #if os(macOS)
    @State private var artefacts: MacThreadArtefacts
    @Environment(\.macThreadArtefactsInParentHeader) private var artefactsInParentHeader
    #if DEBUG
    /// Counts thread screens whose state is alive (the performance check reports how many closed popouts keep theirs).
    @State private var lifetime = LiveInstance(.thread)
    #endif
    var body: some View {
        MacThreadArtefactLayout(state: artefacts, target: target, workspace: workspace, store: store) { conversation(artefacts: artefacts) }
    }
    #else
    @Environment(\.macThreadArtefactsInParentHeader) private var artefactsInParentHeader
    var body: some View {
        PhoneThreadArtefactHost(target: target, workspace: workspace, store: store) { state in conversation(artefacts: state) }
            .id([target.connectionId, target.workspaceId, target.channelId, target.threadId ?? "", model.selectedWorkspaceBoundary?.id ?? "unbound"].joined(separator: ":"))
    }
    #endif

    @ViewBuilder private func conversation(artefacts: MacThreadArtefacts) -> some View {
        #if os(macOS)
        let _ = MacHangDiagnostics.shared.mark("thread.body")
        #endif
        VStack(spacing: 0) {
        HStack(spacing: 8) {
            Text(model.navigation.value.channel(target.channelId).map { model.navigation.value.label($0) } ?? "Conversation")
                .font(.amb(.subheadline).weight(.semibold))
            if inlineHeader { Text(snapshot.value.title).font(.amb(.subheadline)).lineLimit(1) }
            Spacer()
            ForEach(Array(snapshot.value.participants.prefix(5)), id: \.self) { npub in
                ChatProfileAvatar(person: snapshot.value.people.person(npub), workspace: workspace, sourceId: target.threadId ?? target.channelId).frame(width: 24, height: 24).clipped()
            }
            if let thread = target.threadId {
                if inlineHeader {
                    AddToGoalMenu(source: GoalSource(type: .chat, recordId: thread, channelId: target.channelId, workspace: workspace))
                    PinToggleButton(type: .thread, id: thread, workspace: workspace)
                }
                #if os(macOS)
                if !artefactsInParentHeader { MacThreadArtefactsButton(state: artefacts) }
                if !artefacts.shown, artefacts.tabs.contains(where: \.open) {
                    Button("Artefacts", systemImage: "sidebar.right") { artefacts.shown = true }
                        .accessibilityIdentifier("thread.artefacts.reopen")
                }
                #else
                if !artefactsInParentHeader { PhoneThreadArtefactsButton(state: artefacts) }
                #endif
                if inlineHeader { ThreadHeaderMenu(context: snapshot.value.menu, workspace: workspace, title: snapshot.value.title) }
            }
        }.padding(.horizontal, 16).padding(.vertical, 8).background(Amb.card)
        if artefacts.membershipPending {
            ProgressView("Updating thread attachments…").controlSize(.small).padding(6)
                .accessibilityIdentifier("thread.artefacts.pending")
        }
        if let failure = artefacts.failure, !artefacts.shown {
            HStack {
                Text(failure).font(.amb(.caption)).foregroundStyle(Amb.warning)
                Button("Dismiss") { artefacts.failure = nil }
            }.padding(8).accessibilityIdentifier("thread.artefacts.failure")
        }
        Divider()
        ScrollView {
            ThreadMessageStack {
                if snapshot.value.hasEarlier { pageButton(earlier: true) }
                if let threadId = target.threadId { SyncErrorNote(key: WorkspaceSync.threadKey(workspace.id, threadId)) }
                if snapshot.value.archived { SyncNote(text: "This thread is archived. Replying reopens it.") }
                // The first message, a labelled rule, then the replies; a date label starts each day. No line between replies.
                ForEach(Array(snapshot.value.messages.enumerated()), id: \.element.id) { index, message in
                    VStack(spacing: 0) {
                        if let day = snapshot.value.dayStarts[message.id] { DaySeparator(day: day) }
                        #if os(macOS)
                        // A faint line shows where one message ends and the next begins (not under the replies rule).
                        if index > 0 && !(index == 1 && snapshot.value.messages[0].isThreadRoot) { Rectangle().fill(Amb.border.opacity(0.45)).frame(height: 1).padding(.horizontal, 24) }
                        #endif
                        #if os(macOS)
                        MessageCell(message: message, people: snapshot.value.people, workspace: workspace,
                                    extras: snapshot.value.extras.forMessage(message.id), effectiveThreadId: target.threadId,
                                    directoryViewer: model.identity.npub, sessionLink: snapshot.value.sessions[message.id], inspectSession: $session).equatable()
                        #else
                        MessageCell(message: message, people: snapshot.value.people, workspace: workspace, extras: snapshot.value.extras.forMessage(message.id), effectiveThreadId: target.threadId, sessionLink: snapshot.value.sessions[message.id], inspectSession: $session).equatable()
                        #endif
                        // The root, or the first message of a thread stored without its source id.
                        if (message.isThreadRoot || (index == 0 && snapshot.value.windowStart == 0)) && snapshot.value.order.count > 1 {
                            RepliesRule(count: snapshot.value.order.count - 1)
                        }
                    }
                    .onScrollVisibilityChange(threshold: 0.3) { [visibleRows] in visibleRows.set(message.id, $0) }
                }
                ForEach(snapshot.value.hasNewer ? [] : snapshot.value.pending) { item in
                    VStack(spacing: 0) {
                        if item.id == snapshot.value.pending.first?.id, !snapshot.value.messages.isEmpty, snapshot.value.lastDay != ChatDay.today {
                            DaySeparator(day: .today)
                        }
                        OutboxRow(item: item, people: snapshot.value.people)
                    }
                }
                if snapshot.loaded && snapshot.value.messages.isEmpty {
                    SyncNote(text: isUnlocked ? "Loading thread…" : "This thread is not saved on this \(Device.name) yet. Unlock to load it.")
                }
                // Live agent activity belongs at the newest end of the conversation, after the replies.
                if !snapshot.value.hasNewer {
                    ThreadActivityStrip(target: target, workspace: workspace, store: store, inspect: { session = $0 }) { activityTail = $0 }
                }
                if snapshot.value.hasNewer { pageButton(earlier: false) }
            }
            .padding(.bottom, 8)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        #if os(macOS)
        // Keep the first and last lines clear of the header rule and the composer instead of sliced against them.
        .contentMargins(.vertical, 8, for: .scrollContent)
        #endif
        // New public commentary is followed like a new message: only when the reader is already at the newest one.
        .sheet(item: $session) { key in
            AgentSessionSheet(key: key, target: target, store: store, messages: snapshot.value.messages, sessions: snapshot.value.sessions)
        }
        .modifier(FollowLatest(lastId: (snapshot.value.pending.last?.id ?? snapshot.value.messages.last?.id).map { activityTail.isEmpty ? $0 : "\($0)|\(activityTail)" },
                               pendingCount: snapshot.value.pending.count, nearBottom: atNewest && !snapshot.value.hasNewer,
                               resumeAt: (pageIdentity > 0 ? windowAnchor : resumeAt).flatMap { id in snapshot.value.messages.contains { $0.id == id } ? id : nil }))
        // Directly measured pages have accurate geometry; a newly inserted visibility sentinel can miss its
        // first callback after page replacement, leaving a latest page incorrectly marked as older reading.
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height <= 80
        } action: { _, newest in
            atNewest = newest && !snapshot.value.hasNewer
        }
        .onScrollPhaseChange { _, phase in
            #if os(macOS)
            guard snapshot.value.pageIdentity == pageIdentity else { return }
            #endif
            if phase == .interacting, windowAnchor == nil, snapshot.loaded {
                windowAnchor = snapshot.value.messages.first?.id
            }
            if phase == .idle, snapshot.loaded, atNewest, !snapshot.value.hasNewer { windowAnchor = nil }
        }
        .id(snapshot.value.pageIdentity)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { if let thread = target.threadId { model.openThread(thread, channelId: target.channelId, in: workspace) } }
            Composer(target: target, workspace: workspace, store: store, placeholder: "Reply", editing: $messageEdit, onEnqueued: { _ in
                if windowAnchor != nil { windowAnchor = nil; pageIdentity += 1 }
            })
        }
        #if os(macOS)
        .modifier(MacEditAction(edit: $messageEdit, model: model) { [snapshot] id in
            (snapshot.value.messages.first { $0.id == id }, snapshot.value.extras)
        })
        #else
        .environment(\.editChatMessage, { message, body in
            if messageEdit == nil { messageEdit = ChatMessageEdit(message: message, body: body) }
            else { model.notice = "Save or cancel the current edit first." }
        })
        #endif
        .tabletReadingWidth()
        .background(Amb.background)
        .fixtureLabel()
        .navigationTitle(snapshot.value.title.isEmpty ? "Thread" : snapshot.value.title)
        .inlineTitle()
        .preference(key: ThreadTitleKey.self, value: snapshot.value.title)
        .preference(key: ThreadMenuKey.self, value: snapshot.value.menu)
        #if os(macOS)
        .task(id: pageIdentity) { start() }
        #else
        .task(id: windowAnchor) { start() }
        #endif
        .onAppear {
            if let thread = target.threadId {
                model.openThread(thread, channelId: target.channelId, in: workspace)
                model.markViewed(.thread, thread, in: workspace)
            }
        }
        .onChange(of: snapshot.value.messages.map(\.id)) { _, ids in
            if let thread = target.threadId { model.refreshReactions(workspace, scope: thread, messageIds: ids) }
        }
        .onDisappear {
            let first = atNewest && !snapshot.value.hasNewer ? nil : snapshot.value.messages.first { visibleRows.ids.contains($0.id) }?.id
            ReadingPositions.shared.record(target, firstVisible: first)
            // A screen out of sight must not keep reading. SwiftUI keeps a closed Mac popout's state alive (its platform-view
            // cache holds closures that capture this view), and that state used to re-read its thread, people and extras on
            // every change. Paused rows stay for a screen that comes back (`.task` resumes the query on appear).
            snapshot.pause()
        }
    }

    private func pageButton(earlier: Bool) -> some View {
        Button(earlier ? "Earlier replies" : "Newer replies") {
            let value = snapshot.value
            let size = Self.renderPageSize
            let next = earlier ? max(0, value.windowStart - size) : value.windowStart + size
            windowAnchor = !earlier && next >= max(0, value.order.count - size) ? nil : value.order.indices.contains(next) ? value.order[next] : nil
            atNewest = false
            pageIdentity += 1
        }
        .accessibilityIdentifier(earlier ? "thread.earlier" : "thread.newer")
        .font(.amb(.footnote).weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
        .accessibilityHint("Messages \(snapshot.value.windowStart + 1) through \(snapshot.value.windowStart + snapshot.value.messages.count) of \(snapshot.value.order.count)")
    }

    private var isUnlocked: Bool { if case .unlocked = model.identity { true } else { false } }

    private func start() {
        guard let threadId = target.threadId else { return }
        let target = target, store = store, anchor = windowAnchor, page = pageIdentity, pageSize = Self.renderPageSize
        let selectedStart = anchor.flatMap { snapshot.value.order.firstIndex(of: $0) }
        let fallbackStart = selectedStart ?? snapshot.value.windowStart
        let fallback = selectedStart.map { Array(snapshot.value.order.dropFirst($0)) } ?? snapshot.value.messages.map(\.id)
        #if os(macOS)
        let read = MacThreadReading.Read(reading)
        snapshot.retryBeforePublishing = read.needsRetry
        MacHangDiagnostics.shared.mark("thread.query.start")
        snapshot.onLoad = { value in
            MacHangDiagnostics.shared.mark("thread.query.loaded")
            MacHangDiagnostics.shared.gauge("thread.materializedRows", value.messages.count)
            MacHangDiagnostics.shared.gauge("thread.historyRows", value.order.count)
        }
        #endif
        snapshot.start(store: store, keepingValue: true, matches: ChatInvalidation.thread(workspaceId: target.workspaceId, channelId: target.channelId, threadId: threadId)) { changes, previous in
            #if os(macOS)
            let anchor = await read.sample()
            MacHangDiagnostics.shared.mark("thread.query.read")
            #endif
            // Only the parts the changes can affect are read again; the first read of a query reads everything. A kept
            // page always belongs to this query: paging restarts the query.
            let refresh = ChatRefresh(changes)
            let kept = refresh.everything ? nil : previous
            var next = kept ?? ThreadSnapshot()
            if kept == nil || refresh.messages || refresh.threads {
                #if os(macOS)
                let window = try await store.reader.threadMessagePage(workspaceId: target.workspaceId, threadId: threadId,
                    anchor: anchor, fallback: previous?.messages.map(\.id) ?? fallback,
                    fallbackStart: previous?.windowStart ?? fallbackStart, size: pageSize)
                #else
                let window = try await store.reader.threadMessagePage(workspaceId: target.workspaceId, threadId: threadId, anchor: anchor,
                                                                     fallback: fallback, fallbackStart: fallbackStart, size: pageSize)
                #endif
                let record = try await store.reader.thread(workspaceId: target.workspaceId, id: threadId)
                MessageDisplayCache.shared.prepare(window.messages)
                #if os(macOS)
                var title = record?.title.map(MentionCodec.plain) ?? ""
                if record?.title == nil, let id = ThreadMenuContext.titleMessageID(in: window.order) {
                    if let visible = window.messages.first(where: { $0.id == id }) {
                        title = MentionCodec.plain(visible.body)
                    } else if let row = try await store.reader.message(workspaceId: target.workspaceId, id: id), !row.deleted {
                        title = MentionCodec.plain(row.body)
                    }
                }
                #else
                let history = try await store.reader.threadMessages(workspaceId: target.workspaceId, threadId: threadId,
                                                                     limit: ThreadMenuContext.historyLimit)
                let title = record?.title.map(MentionCodec.plain) ?? history.first.map { MentionCodec.plain($0.body) } ?? ""
                #endif
                let days = ChatDay.breaks(window.messages, id: \.id, time: \.createdAt)
                next.order = window.order; next.windowStart = window.start; next.hasEarlier = window.hasEarlier; next.hasNewer = window.hasNewer
                next.sessions = [:]
                for message in window.messages where message.threadId == threadId && message.channelId == target.channelId {
                    next.sessions[message.id] = AgentSessionLink.reply(message)
                }
                next.title = String(title.prefix(60)); next.messages = window.messages; next.archived = record?.archived ?? false
                next.participants = try await store.reader.threadParticipantNpubs(workspaceId: target.workspaceId, threadId: threadId)
                next.dayStarts = days.starts; next.lastDay = days.last
                #if os(macOS)
                next.menu = ThreadMenuInput(store: store, workspaceId: target.workspaceId, threadId: threadId, channelId: target.channelId)
                #else
                next.menu = ThreadMenuContext(threadId: threadId, channelId: target.channelId, record: record, history: history,
                                              historyComplete: history.count < ThreadMenuContext.historyLimit)
                #endif
            }
            next.pageIdentity = page
            if kept == nil || refresh.outbox { next.pending = try await store.reader.outbox(target: target) }
            if kept == nil || refresh.people { next.people = try await people(store, target) }
            next.extras = try await messageExtras(store, target.workspaceId, connectionId: target.connectionId, ids: next.messages.map(\.id),
                                                  kept: kept.map { ($0.messages.map(\.id), $0.extras) }, refresh: refresh)
            return next
        }
    }
}

#if DEBUG && os(macOS)
/// Live-instance counter for screen state (Debug/Test diagnostics only). The performance check reports how many closed
/// thread popouts still hold their state (`MacThreadRegression.performanceCheck`).
final class LiveInstance {
    enum Kind { case thread, composer, panel }
    private let kind: Kind
    init(_ kind: Kind) { self.kind = kind; Self.adjust(kind, 1) }
    deinit { Self.adjust(kind, -1) }
    private static func adjust(_ kind: Kind, _ delta: Int) {
        switch kind {
        case .thread: MacHangDiagnostics.shared.adjust("live.threadState", by: delta)
        case .composer: MacHangDiagnostics.shared.adjust("live.composerState", by: delta)
        case .panel: MacHangDiagnostics.shared.adjust("live.panelState", by: delta)
        }
    }
}
#endif

/// A thread renders a bounded page of its complete local history (20 on Mac, 50 on iOS), with explicit older/newer navigation, as a plain
/// (measured) stack. Lazy row estimates kept invalidating native text layout on the Mac while sync changed the content,
/// and on the iPhone and iPad they placed a reopened thread at estimated offsets: rows came back a few messages away
/// from where the reader left, or not at all until a scroll (an empty screen). Measured rows put the reader exactly
/// where they were. Channel history remains lazy and paginated.
private struct ThreadMessageStack<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { VStack(alignment: .leading, spacing: 0, content: content) }
}

// MARK: Rows

struct PostRow: View, Equatable {
    @Environment(AppModel.self) private var model
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.post == rhs.post && lhs.people == rhs.people && lhs.workspace == rhs.workspace && lhs.extras == rhs.extras && lhs.threadTitle == rhs.threadTitle
    }
    let post: FeedPost
    let people: PeopleDirectory
    let workspace: WorkspaceRecord
    let extras: MessageExtras
    var threadTitle: String? = nil

    var body: some View {
        if let thread = post.message.threadId {
            // Only the message opens the thread; reactions and status lines below it stay separately tappable.
            MessageCell(message: post.message, people: people, workspace: workspace, extras: extras,
                        route: ChatRoute.thread(workspaceId: workspace.id, channelId: post.message.channelId, threadId: thread),
                        replyCount: post.replyCount, lastReplyAt: post.lastReplyAt, threadTitle: threadTitle)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                MessageCell(message: post.message, people: people, workspace: workspace, extras: extras)
                Button("Open thread") {
                    model.openLegacyConversation(messageId: post.message.id, channelId: post.message.channelId, in: workspace)
                }
                .buttonStyle(.plain).foregroundStyle(Amb.info)
                .padding(.horizontal, 24)
                .accessibilityIdentifier("chat.adoptThread.\(post.message.id)")
            }
        }
    }
}

struct MessageRow: View {
    @State private var expandedMessage: MessageDisplayCache.Record?
    @Environment(AppModel.self) private var model
    let message: MessageRecord
    let people: PeopleDirectory
    var bodyOverride: String?
    var workspace: WorkspaceRecord?

    var route: ChatRoute? = nil
    var replyCount = 0

    /// Resolved from the store with the snapshot: workspace name, Tower's label, public profile, else the short npub.
    private var sender: PersonDisplay { people.person(message.senderNpub, senderLabel: message.senderLabel) }

    private var messageHeaderSpacing: CGFloat {
        #if os(macOS)
        6 * ChatTypography.scale
        #else
        3
        #endif
    }

    var body: some View {
        // Keep the avatar and rich content controls independently reachable to keyboard/VoiceOver.
        let sender = sender
        let mine = message.senderNpub != nil && message.senderNpub == model.identity.npub
        HStack(alignment: .top, spacing: 10) {
            if mine { Spacer(minLength: 40) }
            if !mine { ChatProfileAvatar(person: sender, workspace: workspace, sourceId: message.id) }
            if let route {
                ThreadRouteLink(route: route) { bubbled(messageContent, mine: mine) }
                    .accessibilityHint(replyCount > 0 ? "Opens the thread" : "")
                    .accessibilityIdentifier("thread.\(replyCount)")
                    .ownBubbleWidth(mine)
            } else { bubbled(messageContent, mine: mine).ownBubbleWidth(mine) }
            if mine { ChatProfileAvatar(person: sender, workspace: workspace, sourceId: message.id) }
            if !mine { Spacer(minLength: 40) }
        }
        #if os(macOS)
        // Desktop messages get room to breathe; the iPhone keeps its compact rows.
        // Own rows leave a gutter right of the avatar for the status dot and actions menu so they never overlap it.
        .padding(.leading, 24).padding(.trailing, mine ? 62 : 24).padding(.vertical, 14)
        #else
        .padding(.horizontal, 16).padding(.vertical, 8)
        #endif
        // Keep blank row space opening the thread without nesting the independent avatar button.
        .background {
            if let route { ThreadRouteLink(route: route) { Color.clear }.accessibilityHidden(true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message")
    }

    /// Your own messages sit on the right in a bubble on the Mac (the focused thread's convention); everyone else's stay a
    /// flat column. The iPhone keeps its existing rows.
    @ViewBuilder private func bubbled(_ content: some View, mine: Bool) -> some View {
        #if os(macOS)
        if mine {
            content
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Amb.accent, in: RoundedRectangle(cornerRadius: Amb.radiusControl * 2, style: .continuous))
        } else { content }
        #else
        content
        #endif
    }

    private var messageContent: some View {
        let display = MessageDisplayCache.shared.display(message)
        return VStack(alignment: .leading, spacing: messageHeaderSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(sender.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                    .accessibilityIdentifier("message.author")
                Text(display.time).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            }
            .richLayoutFrame("metadata")
            if let bodyOverride {
                if !bodyOverride.isEmpty { MessageBody(text: bodyOverride, muted: true) }
            } else if !message.body.isEmpty {
                let key = MessageDisplayCache.Record(workspace: message.workspaceId, id: message.id)
                let expanded = expandedMessage == key
                if let preview = display.preview, !expanded {
                    RichBlocksView(blocks: preview, workspace: workspace)
                } else if let blocks = display.blocks {
                    RichBlocksView(blocks: blocks, workspace: workspace)
                } else {
                    MessageBody(plain: message.body)
                }
                if display.preview != nil {
                    Button(expanded ? "See less" : "See more…") {
                        expandedMessage = expanded ? nil : key
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("message.toggleFullBody")
                }
            }
            if let workspace {
                ForEach(display.attachments, id: \.storageObjectId) { attachment in
                    if attachment.textAttachment != nil {
                        SentTextAttachmentCard(message: message, attachment: attachment, workspace: workspace)
                    } else {
                        AttachmentView(attachment: attachment, workspace: workspace)
                    }
                }
            }
        }
    }
}

/// Message, comment or description text as the web renders it: Markdown with mentions (`@[Label](mention:type:npub)`)
/// as styled, tappable names. Plain text skips parsing.
struct MessageBody: View {
    private let blocks: [RenderBlock]?
    private let plain: String
    var muted = false
    var workspace: WorkspaceRecord?

    init(text: String, muted: Bool = false, workspace: WorkspaceRecord? = nil) {
        blocks = MessageText.cachedBlocks(text); plain = text
        self.muted = muted
        self.workspace = workspace
    }
    init(plain: String, muted: Bool = false) { blocks = nil; self.plain = plain; self.muted = muted }

    var body: some View {
        if let blocks {
            RichBlocksView(blocks: blocks, muted: muted, workspace: workspace)
        } else {
            Text(verbatim: plain).font(.amb(.body).weight(.regular)).foregroundStyle(muted ? Amb.mutedForeground : Amb.foreground)
                .textSelection(.enabled)
                .lineSpacing(ChatTypography.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: ChatTypography.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Initials only, for rows that know a name but not the person (task and document comments, mention suggestions).
struct Avatar: View {
    let name: String
    var body: some View { InitialsAvatar(initials: PersonInitials.of(name)) }
}

/// An unsent message, shown where it will appear, with its delivery state and the actions that apply to it.
struct OutboxRow: View {
    @Environment(AppModel.self) private var model
    let item: OutboxItem
    let people: PeopleDirectory
    @State private var confirmingDiscard = false

    private var status: (text: String, icon: String, tone: Color) {
        switch item.state {
        case .awaitingSignature:
            if case .unlocked = model.identity { return ("Sending…", "arrow.up.circle", Amb.mutedForeground) }
            return ("Waiting for unlock to sign and send", "lock", Amb.info)
        case .queued where item.lastCode == OutboxSender.waitingCode:
            return (item.lastError ?? OutboxSender.waitingMessage, "clock.arrow.circlepath", Amb.warning)
        case .queued, .sending: return ("Sending…", "arrow.up.circle", Amb.mutedForeground)
        case .retrying: return (item.lastError ?? "Will retry automatically", "arrow.clockwise.circle", Amb.warning)
        case .failed: return ("Not sent. " + (item.lastError ?? "Tower rejected the message."), "exclamationmark.circle", Amb.destructive)
        }
    }

    var body: some View {
        let me = people.person(item.signerNpub)
        HStack(alignment: .top, spacing: 10) {
            ChatProfileAvatar(person: me, workspace: model.connection?.id == item.connectionId && model.selectedWorkspaceId == item.workspaceId ? model.selectedWorkspace : nil, sourceId: item.id)
            VStack(alignment: .leading, spacing: 4) {
                Text(me.nameSource == .npub ? "You" : me.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                if !item.body.isEmpty { MessageBody(text: item.body, muted: true) }
                if !item.attachments.isEmpty {
                    Label("\(item.attachments.count) \(item.attachments.count == 1 ? "photo" : "photos")" + (item.attachments.allSatisfy(\.complete) ? "" : " (uploading)"),
                          systemImage: "photo").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
                Label(status.text, systemImage: status.icon).font(.amb(.caption)).foregroundStyle(status.tone)
                    .accessibilityIdentifier("outbox.status")
                HStack(spacing: 16) {
                    if item.state == .failed || item.state == .retrying {
                        Button(item.state == .failed ? "Retry" : "Retry now") { retry() }
                            .accessibilityIdentifier("outbox.retry")
                    }
                    if item.canRestoreDraft {
                        Button("Edit") { remove(restoreDraft: true) }.accessibilityIdentifier("outbox.edit")
                    }
                    if item.canDiscard {
                        Button("Discard", role: .destructive) { confirmingDiscard = true }
                    }
                }
                .font(.amb(.caption).weight(.semibold))
                .buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
            SyncDot(state: item.state == .failed ? .failed : .pending).padding(.top, 4)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(item.state == .failed ? Amb.destructiveBackground.opacity(0.5) : Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("outbox.row")
        .confirmationDialog("Discard this saved send?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { remove(restoreDraft: false) }
        }
    }

    private func remove(restoreDraft: Bool) {
        guard let outbox = model.outbox, model.connection?.id == item.connectionId,
              model.selectedWorkspaceId == item.workspaceId else { return }
        Task {
            do { try await outbox.discard(item.id, restoreDraft: restoreDraft) }
            catch { model.notice = error.localizedDescription }
        }
    }

    private func retry() {
        guard let outbox = model.outbox, let connection = model.connection, connection.id == item.connectionId else { return }
        Task { try? await outbox.retry(item.id, connection: connection) }
    }
}

struct SyncNote: View {
    let text: String
    var tone: Notice.Tone = .info
    var body: some View { Notice(tone: tone, text: text).padding(.horizontal, 16).padding(.vertical, 6) }
}

enum ChatTime {
    nonisolated(unsafe) private static let parser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain = ISO8601DateFormatter()

    /// Labels are memoised per calendar day (list rows ask for them on every layout pass).
    nonisolated(unsafe) private static var labels: [String: String] = [:]
    nonisolated(unsafe) private static var labelsDay = 0
    private static let lock = NSLock()

    static func dayStamp() -> Int { Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 / 86_400) }

    /// The instant of a Tower timestamp (with or without fractional seconds).
    static func date(_ iso: String) -> Date? { lock.withLock { parser.date(from: iso) ?? plain.date(from: iso) } }

    static func label(_ iso: String) -> String {
        let day = dayStamp()
        if let hit = lock.withLock({ () -> String? in
            if labelsDay != day { labels.removeAll(); labelsDay = day }
            return labels[iso]
        }) { return hit }
        let made = compute(iso)
        lock.withLock { if labels.count > 5000 { labels.removeAll() }; labels[iso] = made }
        return made
    }

    private static func compute(_ iso: String) -> String {
        guard let date = lock.withLock({ parser.date(from: iso) ?? plain.date(from: iso) }) else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}

// MARK: Composer

/// Composer state for one target. Typing only changes in-memory text; the durable draft is written on a short
/// debounce through the store writer (off the main actor), and every write or send is chained so a late draft
/// save can never resurrect text that was just sent.
@MainActor
@Observable
final class ComposerModel {
    var text = "" { didSet { if text != oldValue { edited = true; changedAt = Date(); editGeneration += 1; scheduleSave() } } }
    private(set) var mentions: [Mention] = [] { didSet { if mentions != oldValue { editGeneration += 1 } } }
    /// Counts every change to the field's text, mentions or attachments. A send compares the value captured at the
    /// press, not the text: typing away and back to identical text is still a newer draft that must not be cleared.
    @ObservationIgnored private var editGeneration = 0
    private(set) var persistenceFailure: String?
    @ObservationIgnored let target: ChatTarget
    @ObservationIgnored private let store: LocalStore
    @ObservationIgnored private var edited = false
    /// Local edits, including clearing the field, take precedence over a draft read that started earlier.
    @ObservationIgnored private var changedAt = Date.distantPast
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?
    /// Set by `send`: a draft read before the send cleared it can still arrive from the store and must not put the sent
    /// text back. Only drafts written after the send (an Edit restore of a rejected message) are adopted.
    @ObservationIgnored private var sentAt: Date?

    /// A send captured when Send was pressed: exactly this text, these mentions and attachments are sent, whatever is
    /// typed while its thread artefacts are prepared. The field stays usable; typing after the press is newer draft text.
    /// Its pending, cancelled or committing phase lives in the store's send gate, shared with every composer of the
    /// conversation (other windows, or this one recreated after navigation).
    struct PendingSend: Equatable {
        let id: UUID
        let text: String
        let mentions: [Mention]
        let attachments: [PendingAttachment]
        /// The composer's edit generation at the press.
        let generation: Int
    }
    private(set) var pendingSend: PendingSend?
    /// Why the last send did not reach the outbox (shown on this composer; the text stays in the draft).
    private(set) var sendNotice: String?
    /// The draft revision the pending send's press-time text was saved as (nil when that save failed).
    @ObservationIgnored private var pendingRevision: Task<Int64?, Never>?

    @ObservationIgnored let canonicalRevision: Bool
    @ObservationIgnored private var finished = false
    init(target: ChatTarget, store: LocalStore, revisionBody: String? = nil) {
        self.target = target; self.store = store
        canonicalRevision = revisionBody != nil
        text = revisionBody ?? ""
    }

    /// Finish all prior draft writes before clearing a revision. No delayed debounce may resurrect Cancel.
    func discardRevision() async throws {
        debounce?.cancel(); debounce = nil
        finished = true
        await tail?.value
        do { try await store.writer.saveDraft(target, Draft(text: "", mentions: [])) }
        catch { finished = false; throw error }
    }

    func restore() async {
        guard let draft = try? await store.reader.draft(target), !edited else { return }
        mentions = draft.mentions
        text = draft.text
        attachments = draft.attachments
        edited = false
    }

    /// A draft written to the store by someone other than this composer (for example "Edit" on a message that was
    /// not sent) is adopted when the composer is empty, so the text appears where the user is looking.
    func adopt(_ draft: Draft?) {
        // Another composer of this conversation sent the stored draft (Send, then navigation before it was queued):
        // an untouched copy of the sent text must not stay here to be sent twice.
        if draft == nil, !edited, pendingSend == nil, !text.isEmpty || !attachments.isEmpty {
            text = ""; mentions = []; attachments = []
            edited = false
            return
        }
        guard let draft, text.isEmpty, attachments.isEmpty, !draft.text.isEmpty || !draft.attachments.isEmpty else { return }
        // An empty field can be an intentional local edit. A delayed read of its previous saved text must
        // not resurrect that text. A genuinely newer external draft (Edit on a rejected send) still restores.
        if edited, (draft.updatedAt ?? .distantPast) <= changedAt.addingTimeInterval(0.001) { return }
        // Stored times are rounded to milliseconds, so anything within 1 ms of the send counts as before it.
        if let sentAt, (draft.updatedAt ?? .distantPast) <= sentAt.addingTimeInterval(0.001) { return }
        mentions = draft.mentions
        text = draft.text
        attachments = draft.attachments
        edited = false
    }

    /// What the field shows: the whole draft, including the Markdown of uploaded images and files where they were
    /// inserted, so it can be moved or edited like the web's composer (the thumbnails above are only a preview).
    var visibleText: String {
        get { text }
        set {
            // Backspace inside a picked name removes the whole name, as a pill is removed.
            let typed = canonicalRevision ? newValue : (MentionCodec.wholeMentionDeletion(old: text, new: newValue, mentions: mentions) ?? newValue)
            if typed != text { text = typed }
        }
    }

    /// Picked people and agents still named in the text: shown as pills above the field.
    var presentMentions: [Mention] { MentionCodec.present(mentions, in: text) }

    func removeMention(_ mention: Mention) {
        text = MentionCodec.removing(mention, from: text)
        mentions.removeAll { $0 == mention }
    }

    func removeUploaded(_ objectId: String) { text = StorageMarkdown.removingInline(objectId: objectId, from: text) }

    #if os(macOS)
    func pick(_ mention: Mention, at selection: NSRange) -> NSRange? {
        guard let next = MacDraftMentions.complete(text, selection: selection, excluding: mentions, with: mention)
        else { return nil }
        if !mentions.contains(mention) { mentions.append(mention) }
        if text == next.text {
            // Exact visible matches still change the structured draft.
            edited = true
            changedAt = Date()
            scheduleSave()
        } else {
            text = next.text
        }
        return next.caret
    }
    #endif

    func pick(_ mention: Mention) {
        if !mentions.contains(mention) { mentions.append(mention) }
        visibleText = MentionCodec.complete(visibleText, with: mention)
    }

    private func chain(_ operation: @escaping @Sendable () async -> Void) {
        let previous = tail
        tail = Task { await previous?.value; await operation() }
    }

    /// Hold a desktop editor barrier through the durable outbox insertion or draft restoration.
    func waitForPendingSend() async { await tail?.value }

    private func scheduleSave() {
        guard !finished else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private var currentDraft: Draft {
        Draft(text: text, mentions: canonicalRevision ? CommentMentions.actors(in: text) : mentions.filter { text.contains($0.visible) }, attachments: attachments)
    }

    func saveNow() {
        guard !finished else { return }
        debounce?.cancel()
        debounce = nil
        let draft = currentDraft, target = target, store = store
        chain { [weak self] in
            do { try await store.writer.saveDraft(target, draft); await MainActor.run { self?.persistenceFailure = nil } }
            catch { await MainActor.run { self?.persistenceFailure = "This draft could not be saved on this device. Keep it open and retry before closing." } }
        }
    }

    /// Replace the draft metadata only after SQLite accepted it. The old staged bytes remain recoverable on failure.
    func commitAttachment(_ replacement: PendingAttachment) async throws {
        debounce?.cancel(); debounce = nil
        await tail?.value
        var next = attachments
        guard let index = next.firstIndex(where: { $0.id == replacement.id }) else { throw TextAttachmentError.missing }
        next[index] = replacement
        try await store.writer.saveDraft(target, Draft(text: text, mentions: mentions.filter { text.contains($0.visible) }, attachments: next))
        attachments = next
    }

    /// Photos and pasted text files chosen for the next message, already staged on the device. They are part of the
    /// durable draft, so they survive relaunch and a change of conversation.
    var attachments: [PendingAttachment] = [] { didSet { if attachments != oldValue { edited = true; changedAt = Date(); editGeneration += 1; scheduleSave() } } }

    /// Captures the message at press time and saves exactly that as the durable draft, so the enqueue can tell later
    /// typing from the sent text by revision. One send per conversation is pending at a time.
    func captureSend() -> PendingSend? {
        guard pendingSend == nil, !finished, let id = store.sends.begin(target) else { return nil }
        debounce?.cancel()
        debounce = nil
        let snapshot = PendingSend(id: id, text: text, mentions: mentions, attachments: attachments, generation: editGeneration)
        let draft = currentDraft, target = target, store = store, previous = tail
        let saved = Task<Int64?, Never> { await previous?.value; return try? await store.writer.saveDraft(target, draft) }
        tail = Task { _ = await saved.value }
        pendingRevision = saved
        pendingSend = snapshot
        sendNotice = nil
        return snapshot
    }

    /// This conversation's pending send, from any of its composers.
    var conversationSend: ComposerSendGate.Entry? { store.sends.entry(target) }

    /// Cancel stops the conversation's pending send from being queued, if it has not reached its commit point.
    /// Preparation already under way finishes (an artefact save whose acceptance is uncertain is never abandoned);
    /// the draft keeps the text.
    func cancelSend() { store.sends.cancel(target) }

    var sendCancelled: Bool { pendingSend.map { store.sends.isCancelled($0.id, target) } ?? true }

    /// Ends a pending send that will not be queued. The draft was never touched.
    func abandonSend(_ snapshot: PendingSend, notice: String? = nil) {
        store.sends.end(snapshot.id, target)
        guard pendingSend?.id == snapshot.id else { return }
        pendingSend = nil; pendingRevision = nil
        sendNotice = notice
    }

    /// Hands the press-time snapshot to the outbox. The stored draft is cleared in the same transaction only if it is
    /// still the press-time revision; newer typing is kept, without the attachments this message now owns.
    ///
    /// The commit point comes after every local wait (earlier draft writes and the press-time save): only then is
    /// Cancel checked for the last time, and `admit` asked whether the send is still allowed (lock, identity,
    /// workspace). Cancel cannot succeed after it.
    func send(_ snapshot: PendingSend, with outbox: OutboxSender, connection: ConnectionRecord, workspace: WorkspaceRecord,
              onEnqueued: (@MainActor @Sendable (String) -> Void)? = nil, artefactContext: Data? = nil,
              admit: @escaping @MainActor () -> String? = { nil }) {
        guard pendingSend?.id == snapshot.id, let saved = pendingRevision else { store.sends.end(snapshot.id, target); return }
        let target = target, gate = store.sends
        chain { [weak self] in
            let outcome = await gate.finish(snapshot.id, target, saved: saved, admit: admit) { revision in
                try await outbox.send(text: snapshot.text, mentions: snapshot.mentions, target: target, connection: connection, workspace: workspace,
                                      attachments: snapshot.attachments, artefactContext: artefactContext, draftRevision: revision)
            }
            switch outcome {
            case .queued(let item):
                await self?.queued(snapshot)
                if let item { await onEnqueued?(item.id) }
            case .cancelled:
                await self?.abandonSend(snapshot)
            case .refused(let reason):
                await self?.abandonSend(snapshot, notice: reason)
            case .unsaved:
                await self?.abandonSend(snapshot, notice: "This message could not be saved on this device, so it was not sent. Its text is still here.")
            case .failed:
                // The outbox write failed (for example, storage full): nothing was removed from the draft or the field.
                await self?.abandonSend(snapshot, notice: "The message could not be queued. Its text and attachments are still in this draft.")
            }
        }
    }

    /// Captures and queues at once (no preparation step between the press and the enqueue).
    func send(with outbox: OutboxSender, connection: ConnectionRecord, workspace: WorkspaceRecord,
              onEnqueued: (@MainActor @Sendable (String) -> Void)? = nil) {
        guard let snapshot = captureSend() else { return }
        send(snapshot, with: outbox, connection: connection, workspace: workspace, onEnqueued: onEnqueued)
    }

    private func queued(_ snapshot: PendingSend) {
        guard pendingSend?.id == snapshot.id else { return }
        sentAt = Date()
        // Untouched since the press: the field clears as before. The enqueue already removed the stored draft, so no
        // save is scheduled (a late save of the empty field must not delete a draft written elsewhere meanwhile).
        if editGeneration == snapshot.generation {
            text = ""
            mentions = []
            attachments = []
            debounce?.cancel(); debounce = nil
            edited = false
        } else {
            // Edited since the press, even back to identical text: that is the newer draft. Only the attachments the
            // queued message took leave it (the store already dropped them from the newer draft).
            let sent = Set(snapshot.attachments.map(\.id))
            attachments.removeAll { sent.contains($0.id) }
        }
        pendingSend = nil; pendingRevision = nil
    }
}

/// Pasted uploads finish into this composer while it shows their target (otherwise into the stored draft).
extension ComposerModel: UploadTokenHost {
    var uploadTarget: ChatTarget { target }
    var uploadText: String { text }

    func replaceUploadToken(_ token: String, with replacement: String) -> Bool {
        guard let next = ComposerText.replacing(token, with: replacement, in: text, selection: nil) else { return false }
        text = next.text   // saved on the usual debounce; the text view keeps the caret
        return true
    }
}

struct Composer: View {
    @Environment(\.macThreadArtefacts) private var artefacts
    /// A pending send shows its status only once preparation is noticeably slow (no flash on ordinary sends).
    @State private var pendingShown = false
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let target: ChatTarget
    let workspace: WorkspaceRecord
    let store: LocalStore
    let placeholder: String
    @Binding var editing: ChatMessageEdit?
    var onEnqueued: (@MainActor @Sendable (String) -> Void)? = nil
    @State private var replyComposer: ComposerModel?
    @State private var revisionComposer: ComposerModel?
    @State private var savingRevision = false
    #if os(macOS)
    @State private var completionCaret: NSRange?
    #endif
    private var observedSelection: Binding<NSRange>? {
        #if os(macOS)
        $selection
        #else
        editing == nil ? nil : $selection
        #endif
    }
    @State private var selection = NSRange(location: 0, length: 0)
    private var composer: ComposerModel? { editing == nil ? replyComposer : revisionComposer }

    init(target: ChatTarget, workspace: WorkspaceRecord, store: LocalStore, placeholder: String,
         editing: Binding<ChatMessageEdit?> = .constant(nil), onEnqueued: (@MainActor @Sendable (String) -> Void)? = nil) {
        self.target = target; self.workspace = workspace; self.store = store; self.placeholder = placeholder
        _editing = editing; self.onEnqueued = onEnqueued
    }
    @State private var members = LiveQuery<[MentionCandidate]>(initial: [])
    @State private var storedDraft = LiveQuery<Draft?>(initial: nil)
    #if DEBUG && os(macOS)
    @State private var lifetime = LiveInstance(.composer)
    #endif
    @State private var photos: [PhotosPickerItem] = []
    /// Upload placeholders of picked photos, put in at the caret like a paste (then replaced by their Markdown).
    @State private var insertion: String?
    @State private var openAttachment: TextAttachmentSubject?
    @State private var pasteNotice: String?
    @State private var focused = false
    @State private var search = MentionSearchState()
    @State private var mentionRevision = LiveQuery<String>(initial: "")
    /// The row of the mention list that Return or Tab picks (Up and Down move it).
    @State private var highlighted = 0
    /// Escape closes the list for the text as it stands; typing more opens it again.
    @State private var dismissedAt: String?
    @State private var attachingFiles = false
    @State private var backupMode = false
    @State private var publishingAudio = false
    #if os(macOS)
    @State private var showingVoice = false
    @State private var voice = MacVoiceRecorder()
    @State private var voiceOrigin: MacVoiceAuthority?
    @State private var voiceTarget: ChatTarget?
    private var voiceAuthority: MacVoiceAuthority {
        MacVoiceAuthority(connection: model.connection?.id, workspace: model.selectedWorkspaceId,
                          app: workspace.appNpub, signer: model.identity.npub, unlocked: model.isUnlocked)
    }
    private var voiceAllowed: Bool {
        editing == nil && model.isUnlocked && model.uploads != nil && composer?.target == target &&
        model.connection?.id == target.connectionId && workspace.id == target.workspaceId &&
        model.selectedWorkspaceId == workspace.id && model.identity.npub == model.connection?.signerNpub
    }
    #elseif os(iOS)
    @State private var showingVoice = false
    @State private var voice = PhoneVoiceRecorder()
    @State private var voiceOrigin: PhoneVoiceAuthority?
    @State private var voiceTarget: ChatTarget?
    private var voiceAuthority: PhoneVoiceAuthority {
        PhoneVoiceAuthority(connection: model.connection?.id, workspace: model.selectedWorkspaceId,
                          app: workspace.appNpub, signer: model.identity.npub, unlocked: model.isUnlocked)
    }
    private var voiceAllowed: Bool {
        editing == nil && model.isUnlocked && model.uploads != nil && composer?.target == target &&
        model.connection?.id == target.connectionId && workspace.id == target.workspaceId &&
        model.selectedWorkspaceId == workspace.id && model.identity.npub == model.connection?.signerNpub
    }
    #endif

    private func attachVoice(_ url: URL) async -> Bool {
        guard voiceAllowed, voiceOrigin == voiceAuthority, voiceTarget == target,
              let composer, composer.target == voiceTarget, let uploads = model.uploads else { return false }
        publishingAudio = true
        defer { publishingAudio = false }
        do {
            let id = try await uploads.stageRecording(url, target: target, appNpub: workspace.appNpub)
            guard model.uploads === uploads, voiceOrigin == voiceAuthority, voiceTarget == target, voice.clip == url,
                  let token = uploads.startRecordingUpload(id) else { uploads.remove(id); return false }
            composer.text += "\n" + token + "\n"
            showingVoice = false
            return true
        } catch {
            voice.notice = "Could not save the recording for upload. Your clip is still here."
            return false
        }
    }

    /// The `@` lookahead as on the web: people and agents from the directory, and documents, tasks, conversations,
    /// channels and scopes from the local store, filtered by the name typed so far (a `doc:` style prefix narrows it).
    private var suggestions: [MentionSuggestion] {
        guard model.isUnlocked, model.connection?.id == target.connectionId,
              model.selectedWorkspace?.id == target.workspaceId,
              let composer, composer.visibleText != dismissedAt, let typed = activeQuery else { return [] }
        return search.suggestions(typed: typed, members: members.value, boundary: model.selectedWorkspaceBoundary, revision: mentionRevision.value,
                                  includeRecords: editing == nil, requireValidActors: editing != nil)
    }

    /// The `@` being typed, none once a name from the list has been picked (the list closes and stays closed as typing goes on).
    private var activeQuery: String? {
        guard let composer else { return nil }
        if editing != nil { return focused ? CommentMentions.query(in: composer.text, selection: selection)?.text : nil }
        #if os(macOS)
        return MacDraftMentions.query(in: composer.visibleText, selection: selection, excluding: composer.mentions)?.text
        #else
        return MentionCodec.activeQuery(in: composer.visibleText, excluding: composer.mentions)
        #endif
    }

    /// Records matching the active `@` query, read off the main actor as it changes.
    private func lookUpRecords(_ typed: String?) async {
        search.reset()
        guard editing == nil, let typed else { return }
        let connectionId = target.connectionId, workspaceId = target.workspaceId
        await search.lookUp(typed: typed, model: model, workspace: workspace, workspaceId: workspaceId, channelId: target.channelId,
                            revision: mentionRevision.value) { [model] in
            model.isUnlocked && model.connection?.id == connectionId && model.selectedWorkspace?.id == workspaceId
        }
    }

    /// Keys from the text field while the mention list is open. Returns whether the key was used.
    private func mentionKey(_ key: ComposerKey) -> Bool {
        let list = suggestions
        guard !list.isEmpty, let composer else { return false }
        let index = min(highlighted, list.count - 1)
        switch key {
        case .up: highlighted = (index - 1 + list.count) % list.count
        case .down: highlighted = (index + 1) % list.count
        case .enter, .tab: pick(list[index].mention); highlighted = 0
        case .escape: dismissedAt = composer.visibleText
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceComposerContext(workspace: workspace, connectionId: target.connectionId)
            #if os(iOS)
            if editing == nil, let artefacts { PhoneThreadArtefactTarget(state: artefacts) }
            #endif
            if let editing {
                HStack {
                    Label("Editing message", systemImage: "pencil")
                    Spacer()
                    Button("Cancel") { finishRevision(save: false) }.accessibilityIdentifier("editmessage.cancel")
                    Button("Save") { finishRevision(save: true) }.disabled(!canSend).accessibilityIdentifier("editmessage.save")
                }.font(.amb(.subheadline)).padding(.horizontal, 14).padding(.vertical, 8)
                Text("Existing attachments are kept. Edits are signed with your identity.")
                    .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).padding(.horizontal, 14)
                    .accessibilityIdentifier("editmessage.notice.\(editing.message.id)")
            }
            if let goalMentionStatus = search.goalStatus, activeQuery != nil, search.boundary == model.selectedWorkspaceBoundary {
                Text(goalMentionStatus).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .accessibilityIdentifier("mention.goals.status")
            }
            if !suggestions.isEmpty {
                MentionPicker(suggestions: suggestions, people: members.value, highlighted: min(highlighted, suggestions.count - 1)) { pick($0.mention) }
            }
            Divider().overlay(Amb.border)
            if showingVoice, editing == nil {
                Group {
                    if backupMode, let queue = model.transferQueue, queue.supportsAudioNotes,
                       voiceAllowed, voiceOrigin == voiceAuthority, voiceTarget == target {
                        BackupRecordingView(queue: queue, target: target) {
                            backupMode = false
                        }.id(target)
                    } else {
                        if voice.phase == .idle, let queue = model.transferQueue, queue.supportsAudioNotes {
                            Button(queue.liveDraft(for: target) == nil ? "Record with private backup…" : "Review private recording…") {
                                #if os(iOS)
                                voice.suspend()
                                #endif
                                backupMode = true
                            }
                        }
                        #if os(macOS)
                        MacVoiceRecorderView(recorder: voice, attach: attachVoice)
                        #else
                        PhoneVoiceRecorderView(recorder: voice, attach: attachVoice)
                        #endif
                        if voice.phase == .review, let clip = voice.clip, let queue = model.transferQueue, queue.supportsAudioNotes {
                            Button("Publish audio note and request transcription") {
                                guard voiceAllowed, voiceOrigin == voiceAuthority, voiceTarget == target else { return }
                                publishingAudio = true
                                Task {
                                    defer { publishingAudio = false }
                                    do {
                                        try await queue.publishRecording(clip, target: target, duration: voice.elapsed)
                                        if voice.clip == clip { voice.discard(); showingVoice = false }
                                    } catch { voice.notice = "Could not save the audio note. Your recording is still here." }
                                }
                            }
                            Text("Publishes directly to this conversation. Check upload and transcription in Transfers.").font(.caption)
                        }
                        Button("Cancel recording") { voice.discard(); showingVoice = false }.padding(.bottom, 8)
                    }
                }.disabled(publishingAudio)
            }
            if let composer, editing == nil {
                @Bindable var composer = composer
                ComposerAttachmentStrip(mentions: composer.presentMentions, people: members.value, removeMention: { composer.removeMention($0) },
                                        attachments: $composer.attachments, staging: model.staging, text: composer.text,
                                        workspace: workspace, removeUploaded: { composer.removeUploaded($0) })
                ComposerTextCards(attachments: $composer.attachments, staging: model.staging) { openAttachment = .draft($0) }
                if let left = TextAttachmentPolicy.remaining(codePoints: TextAttachmentPolicy.codePoints(composer.visibleText)) {
                    Text(left >= 0 ? "\(left) characters left" : "\(-left) characters over")
                        .font(.amb(.caption)).foregroundStyle(left > 100 ? Amb.mutedForeground : Amb.destructive)
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.horizontal, 14).padding(.top, 4)
                        .accessibilityIdentifier("composer.counter")
                }
                if let notice = composer.sendNotice {
                    Text(notice).font(.amb(.caption)).foregroundStyle(Amb.destructive).padding(.horizontal, 14).padding(.top, 4)
                        .accessibilityIdentifier("composer.send.notice")
                }
                if let error = composer.persistenceFailure {
                    Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive).padding(.horizontal, 14).padding(.top, 4)
                        .accessibilityIdentifier("composer.persistence.error")
                    Button("Retry saving draft") { composer.saveNow() }.font(.amb(.caption))
                }
                if let pasteNotice {
                    Text(pasteNotice).font(.amb(.caption)).foregroundStyle(Amb.destructive).padding(.horizontal, 14).padding(.top, 4)
                        .accessibilityIdentifier("composer.paste.notice")
                }
                if let uploads = model.uploads {
                    ComposerPastedUploads(uploads: uploads, target: target, text: composer.text)
                }
            }
            HStack(alignment: .bottom, spacing: 6) {
                // The tools stack in a column on the left so the text box gets the row's width; the box is at least as
                // tall as the column, so a long draft shows more lines rather than the column wasting the height.
                #if os(macOS)
                // A wide desktop window has the width for a single row; stacking the tools made even an empty composer five lines tall.
                HStack(spacing: 0) { composerTools }
                #else
                VStack(spacing: 0) { composerTools }
                #endif
                ComposerTextView(text: Binding(get: { composer?.visibleText ?? "" }, set: { composer?.visibleText = $0; fixtureTyping() }),
                                 focused: $focused, placeholder: placeholder, plainKeyboard: model.fixture?.plainKeyboard == true,
                                 onPasteItems: pasteItems, onSubmit: send, onPickerKey: mentionKey, pickerOpen: !suggestions.isEmpty,
                                 mentionTokens: composer?.presentMentions.map(\.visible) ?? [], onPasteText: pasteText, limitsInline: true,
                                 insertion: $insertion, selection: observedSelection)
                    #if os(macOS)
                    .completionCaret($completionCaret)
                    #endif
                    .id(editing?.id) // A revision has its own undo history; Undo cannot pull in an unsent reply.
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Amb.muted)
                            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .onTapGesture { focused = true }
                        #if os(macOS)
                        ComposerBlankFocusTarget { focused = true }
                        #endif
                    }
                composerEnd {
                    // While typing the on-screen keyboard covers the section bar: this button puts it away. Its place above
                    // Send is kept when it is hidden: a composer that changed height as the keyboard appeared stopped the
                    // list following its newest message (measured: the newest row left the screen on focus and after Send).
                    #if os(iOS)
                    Button { focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32)
                    }
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("composer.hideKeyboard")
                    .iconButton()
                    .opacity(focused ? 1 : 0)
                    .disabled(!focused)
                    .accessibilityHidden(!focused)
                    #endif
                    Button { send() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)).foregroundStyle(canSend ? Amb.primaryText : Amb.border)
                    }
                    .disabled(!canSend)
                    .accessibilityLabel(editing == nil ? "Send" : "Save edit")
                    .accessibilityIdentifier(editing == nil ? "composer.send" : "editmessage.submit")
                        .iconButton()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .disabled(savingRevision)
        .background(Amb.card)
        // Floats above the composer: its height stays constant, so the list keeps following its newest message.
        .overlay(alignment: .top) { pendingSendStatus.alignmentGuide(.top) { $0[.bottom] + 4 } }
        .task(id: replyComposer?.conversationSend?.id) {
            pendingShown = false
            guard replyComposer?.conversationSend != nil else { return }
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { pendingShown = true }
        }
        // Reserve the compose controls and suggestion viewport before the history takes remaining space.
        .layoutPriority(1)
        .task(id: target) {
            if let previous = replyComposer { model.uploads?.detach(previous); previous.saveNow() }
            let composerModel = ComposerModel(target: target, store: store)
            replyComposer = composerModel
            await composerModel.restore()
            #if os(macOS)
            if !Task.isCancelled, editing == nil, let (boundary, recipient, text) = model.routineDraft,
               boundary == model.selectedWorkspaceBoundary, target == recipient, replyComposer === composerModel {
                model.routineDraft = nil
                composerModel.text += (composerModel.text.isEmpty ? "" : "\n") + text
                focused = true
            }
            #endif
            // After the draft is back: finished uploads land in it and interrupted ones can be retried.
            model.uploads?.attach(composerModel)
            let workspaceId = target.workspaceId
            mentionRevision.start(store: store, matches: {
                $0.table == .access || ($0.workspaceId == workspaceId && [.files, .docs, .tasks, .threads, .channels, .scopes].contains($0.table))
            }) {
                String(store.changes.revisions.value(of: [.access, .files, .docs, .tasks, .threads, .channels, .scopes]))
            }
            members.start(store: store, matches: { ([.members, .agents].contains($0.table) && $0.workspaceId == workspaceId) || $0.table == .profiles }) {
                async let people = store.reader.people(workspaceId: workspaceId)
                let members = try await store.reader.directoryMembers(workspaceId: workspaceId)
                let directory = try await people
                return members.map { MentionCandidate(member: $0, person: directory.person($0.npub)) }
            }
            let target = target
            storedDraft.start(store: store, matches: { $0.table == .drafts && $0.workspaceId == workspaceId }) {
                try await store.reader.draft(target)
            }
        }
        .onChange(of: artefacts?.tagRequest) { _, request in
            guard editing == nil, let request else { return }
            // Use the native insertion path: selection/caret, suffix and undo are preserved.
            insertion = " " + request.token + " "
            focused = true
        }
        .task(id: editing?.id) {
            #if os(macOS) || os(iOS)
            if editing != nil { voice.discard(); showingVoice = false }
            #endif
            guard let editing else { revisionComposer = nil; return }
            if let pending = insertion { replyComposer?.text += pending; insertion = nil }
            replyComposer?.saveNow()
            let message = editing.message
            let draftTarget = ChatTarget(connectionId: target.connectionId, workspaceId: target.workspaceId,
                                         channelId: "content-" + MessageRevisionDraft.field(messageId: message.id, rowVersion: message.rowVersion))
            let revision = ComposerModel(target: draftTarget, store: store, revisionBody: editing.body)
            revisionComposer = revision
            await revision.restore()
            guard !Task.isCancelled else { return }
            dismissedAt = nil; highlighted = 0; focused = true
        }
        .onChange(of: target) { _, _ in
            #if os(macOS) || os(iOS)
            voice.discard(); showingVoice = false
            #endif
            revisionComposer?.saveNow()
            editing = nil
        }
        #if os(macOS) || os(iOS)
        .onChange(of: voiceAuthority) { _, _ in voice.discard(); showingVoice = false }
        .onChange(of: voiceAllowed) { _, allowed in
            if !allowed { voice.discard(); showingVoice = false }
        }
        #endif
        .onChange(of: storedDraft.value) { _, draft in replyComposer?.adopt(draft) }
        // Out of sight, the composer's lookups stop reading; `.task(id: target)` starts them again on appear.
        .onDisappear { members.pause(); storedDraft.pause(); mentionRevision.pause() }
        .textAttachmentModal(item: $openAttachment) { subject in
            TextAttachmentModal(subject: subject, workspace: workspace) { next in
                guard let composer else { throw TextAttachmentError.missing }; try await composer.commitAttachment(next)
            }
        }
        .onChange(of: activeQuery) { _, _ in highlighted = 0 }
        .task(id: "\(model.selectedWorkspaceBoundary?.id ?? "")|\(model.isUnlocked)|\(activeQuery ?? "")|\(mentionRevision.value)") { await lookUpRecords(activeQuery) }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            if editing != nil, let replyComposer, let uploads = model.uploads {
                let tokens = uploads.paste(items.map(PendingAttachment.provider), target: target, appNpub: workspace.appNpub,
                                           context: target.threadId == nil ? "message" : "thread")
                if !tokens.isEmpty { replyComposer.text += "\n" + tokens.joined(separator: "\n") + "\n" }
                return
            }
            // Picked photos go in at the caret as their Markdown (as the web inserts them), so they can be moved
            // in the text; the upload strips location and camera metadata as for a paste.
            let tokens = pasteItems(items.map(PendingAttachment.provider))
            if !tokens.isEmpty {
                let text = composer?.text ?? ""
                let lead = text.isEmpty || text.last?.isNewline == true ? "" : "\n"
                insertion = lead + tokens.joined(separator: "\n") + "\n"
                focused = true
                return
            }
            // No upload service for this composer (not connected here): stage them for the message as before.
            guard let staging = model.staging else { return }
            Task {
                for item in items { if let staged = await PendingAttachment.fromPicker(item, staging: staging) { composer?.attachments.append(staged) } }
            }
        }
        .onDisappear {
            #if os(macOS)
            voice.discard()
            #elseif os(iOS)
            voice.suspend()
            #endif
            if let replyComposer { model.uploads?.detach(replyComposer); replyComposer.saveNow() }
            revisionComposer?.saveNow()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { composer?.saveNow() }
            #if os(iOS)
            if phase == .background { voice.suspend() }
            #endif
        }
        .onChange(of: model.chatPath) { _, _ in composer?.saveNow() }
    }

    /// Sample-data mode only: the responsiveness check starts its sync storm on the first keystroke so the storm
    /// overlaps typing.
    private func fixtureTyping() {
        guard let fixture = model.fixture, let store = model.store else { return }
        fixture.startStormIfRequested(store: store, workspaceId: target.workspaceId)
    }

    /// Photos, files (Mac) and mention, one above the other.
    /// Send (and, on iPhone and iPad, hide-keyboard) beside the text box: a column on touch devices, one row on the Mac.
    private func composerEnd<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(macOS)
        let layout = AnyLayout(HStackLayout(spacing: 0))
        #else
        let layout = AnyLayout(VStackLayout(spacing: 0))
        #endif
        return layout { content() }
    }

    #if os(macOS)
    @State private var routineChat: ChatTarget?
    #endif

    @ViewBuilder private var composerTools: some View {
        if editing == nil {
        #if os(macOS)
        Button { routineChat = target } label: {
            Image(systemName: "repeat").frame(width: 34, height: 32)
        }
        .iconButton().help("Review Routine proposals in this channel")
        .accessibilityLabel("Review Routine proposals")
        .sheet(isPresented: Binding(get: { routineChat != nil }, set: { if !$0 { routineChat = nil } })) {
            if let chat = routineChat, chat == target {
                MacRoutines(chat: chat) { request in
                    guard chat == target, editing == nil else { return }
                    insertion = request
                    routineChat = nil
                    focused = true
                }
                .id(model.selectedWorkspaceBoundary?.id)
                .frame(minWidth: 600, idealWidth: 720, minHeight: 500, idealHeight: 660)
            } else {
                Button("Close") { routineChat = nil }
            }
        }
        #endif
        PhotosPicker(selection: $photos, maxSelectionCount: 4, matching: .images) {
            Image(systemName: "photo").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32)
        }
        .accessibilityLabel("Attach photos")
        .accessibilityIdentifier("composer.photo")
        .iconButton()
        #if os(iOS)
        Button {
            showingVoice.toggle()
            if showingVoice { backupMode = false; voiceOrigin = voiceAuthority; voiceTarget = target }
            else { voice.suspend() }
        } label: {
            Image(systemName: "mic").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32)
        }
        .accessibilityLabel("Record voice")
        .accessibilityIdentifier("composer.voice")
        .disabled(!voiceAllowed || model.uploads?.uploads(for: target).contains(where: \.isActive) == true)
        .iconButton()
        #endif
        #if os(macOS)
        Button {
            showingVoice.toggle()
            if showingVoice { backupMode = false; voiceOrigin = voiceAuthority; voiceTarget = target }
            else { voice.discard() }
        } label: {
            Image(systemName: "mic").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32)
        }
        .accessibilityLabel("Record voice")
        .accessibilityIdentifier("composer.voice")
        .disabled(!voiceAllowed || model.uploads?.uploads(for: target).contains(where: \.isActive) == true)
        .iconButton()
        #endif
        Button { attachingFiles = true } label: {
            Image(systemName: "paperclip").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32)
        }
        .accessibilityLabel("Attach files")
        .accessibilityIdentifier("composer.files")
        .iconButton()
        .fileImporter(isPresented: $attachingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, let composer else { return }
            guard editing == nil, let uploads = model.uploads, model.connection?.id == target.connectionId else { return }
            let tokens = uploads.pick(urls, target: target, appNpub: workspace.appNpub, context: "message")
            guard !tokens.isEmpty else { return }
            if !(composer.text.last.map { $0.isWhitespace } ?? true), !composer.text.isEmpty { composer.text += " " }
            composer.text += tokens.joined()
        }
        }
        Button {
            guard let composer else { return }
            if observedSelection != nil {
                // Use the native text input path at the caret, preserving any suffix and undo.
                let prefix = (composer.text as NSString).substring(to: min(selection.location, (composer.text as NSString).length))
                insertion = (prefix.last.map { $0.isWhitespace } ?? true) ? "@" : " @"
            } else {
                if !(composer.visibleText.last.map { $0.isWhitespace } ?? true) { composer.visibleText += " " }
                composer.visibleText += "@"
            }
            focused = true
            model.refreshDirectory(workspace)
        } label: { Image(systemName: "at").font(.amb(.body).weight(.semibold)).frame(width: 34, height: 32) }
            .accessibilityLabel("Mention someone")
            .accessibilityIdentifier("composer.mention")
            .iconButton()
    }

    private var canSend: Bool {
        guard !voice.busy, let composer, composer.conversationSend == nil else { return false }
        // A pasted item still uploading (or failed) holds its placeholder in the text: nothing is sent until it is resolved.
        guard !UploadToken.contains(in: composer.text) else { return false }
        return !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composer.attachments.isEmpty
    }

    /// An explicit Paste of images or files: uploads start for this composer's own target and their placeholders go
    /// in at the caret. Nothing to upload (or no workspace connection) leaves it an ordinary text paste.
    private func pasteItems(_ providers: [NSItemProvider]) -> [String] {
        guard editing == nil, let uploads = model.uploads, model.connection?.id == target.connectionId, workspace.id == target.workspaceId else { return [] }
        return uploads.paste(providers, target: target, appNpub: workspace.appNpub, context: target.threadId == nil ? "message" : "thread")
    }

    /// A paste of text: over 2,500 characters, or enough to push the field past 10,000, becomes a `.txt` attachment with
    /// the complete bytes. The field's text and selection stay as they were. Anything shorter is an ordinary paste.
    private func pasteText(_ string: String, selection: NSRange) -> TextPasteResult? {
        guard editing == nil, let composer, let staging = model.staging, model.connection?.id == target.connectionId, workspace.id == target.workspaceId else { return nil }
        let current = composer.visibleText as NSString
        let remaining = selection.location != NSNotFound && NSMaxRange(selection) <= current.length
            ? current.replacingCharacters(in: selection, with: "") : current as String
        guard TextAttachmentPolicy.decide(paste: string, existingCodePoints: TextAttachmentPolicy.codePoints(remaining),
                                          existingUTF8Bytes: remaining.utf8.count) == .file else { return nil }
        pasteNotice = nil
        guard string.utf8.count <= ComposerUploads.maxBytes else {
            pasteNotice = "That text is over 100 MB and cannot be attached."
            return TextPasteResult(undo: {}, redo: {})
        }
        do {
            let attachment = try TextAttachmentStaging.stage(text: string, name: TextAttachmentStaging.nextName(among: composer.attachments),
                                                             source: .paste, in: staging)
            composer.attachments.append(attachment)
            composer.saveNow()
            return TextPasteResult(
                undo: { composer.attachments.removeAll { $0.id == attachment.id } },
                redo: { if !composer.attachments.contains(where: { $0.id == attachment.id }) { composer.attachments.append(attachment) } })
        } catch {
            pasteNotice = (error as? LocalizedError)?.errorDescription ?? "The pasted text could not be saved on this device."
            return TextPasteResult(undo: {}, redo: {})
        }
    }

    private func pick(_ mention: Mention) {
        guard let composer else { return }
        if editing != nil {
            guard let next = CommentMentions.complete(composer.text, selection: selection, with: mention) else { return }
            composer.text = next
        } else {
            #if os(macOS)
            guard let caret = composer.pick(mention, at: selection) else { return }
            selection = caret
            completionCaret = caret
            #else
            composer.pick(mention)
            #endif
        }
        focused = true
    }

    private func finishRevision(save: Bool) {
        guard !savingRevision, let editing, let revisionComposer else { return }
        let message = editing.message
        let revision = MessageRevisionDraft(body: revisionComposer.text)
        guard !save || (!revision.body.isEmpty && !UploadToken.contains(in: revision.body)) else { return }
        savingRevision = true
        Task {
            defer { savingRevision = false }
            do {
                if save, revision.body != editing.body {
                    guard let writes = model.writes, let connection = model.connection,
                          connection.id == target.connectionId, model.selectedWorkspace?.id == workspace.id,
                          message.senderNpub == model.identity.npub, !message.deleted else {
                        model.notice = "Unlock the message author's identity in this workspace to save the edit."
                        return
                    }
                    try await writes.submit(WriteIntent(kind: .messageEdit, targetId: message.id, payload: [
                        "channel_id": message.channelId, "thread_id": message.threadId ?? "", "body": revision.body,
                        "row_version": message.rowVersion, "mentions": revision.mentions.map(\.requestObject)]),
                        connection: connection, workspace: workspace)
                }
                try await revisionComposer.discardRevision()
                self.editing = nil
                self.revisionComposer = nil
                focused = true
            } catch { model.notice = error.localizedDescription }
        }
    }

    /// The message is captured when Send is pressed. Thread artefact preparation may wait on the network; the field
    /// stays usable meanwhile and the enqueue goes to the captured workspace's own outbox, never the selected one.
    private func send() {
        if editing != nil { finishRevision(save: true); return }
        guard canSend, let composer, let outbox = model.outbox, let connection = model.connection,
              connection.id == target.connectionId, workspace.id == target.workspaceId,
              model.selectedWorkspaceId == workspace.id, let boundary = model.selectedWorkspaceBoundary,
              let snapshot = composer.captureSend() else { return }
        let target = target, workspace = workspace, artefacts = artefacts, onEnqueued = onEnqueued, model = model
        Task { @MainActor in
            let context: Data?
            do { context = try await artefacts?.prepare(target: target, holdForEnqueue: true) }
            catch {
                // The conversation's artefact strip shows the actionable failure; the draft is untouched.
                composer.abandonSend(snapshot); return
            }
            // A successful preparation holds the artefact tabs until the message is durable.
            defer { artefacts?.busy = false }
            guard !composer.sendCancelled else { composer.abandonSend(snapshot); return }
            // Checked again at the commit point, after the local draft writes the enqueue waits for.
            composer.send(snapshot, with: outbox, connection: connection, workspace: workspace, onEnqueued: onEnqueued, artefactContext: context) {
                guard model.isUnlocked, model.identity.npub == connection.signerNpub,
                      model.workspaceEntries.contains(where: { $0.boundary == boundary && $0.enabled }) else {
                    let notice = "Send paused: this workspace is locked or disabled. Your message is kept in its draft; press Send again when it is available."
                    artefacts?.failure = notice
                    return notice
                }
                return nil
            }
            await composer.waitForPendingSend()
        }
    }

    private static func status(_ phase: ComposerSendGate.Phase) -> String {
        switch phase {
        case .pending: "Sending once thread artefacts are checked. Keep typing: new text stays in this draft."
        case .cancelled: "Cancelling — the artefact check finishes first. Nothing will be sent."
        case .committing: "Queuing the message on this device…"
        }
    }

    @ViewBuilder private var pendingSendStatus: some View {
        if pendingShown, editing == nil, let composer, let pending = composer.conversationSend {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(Self.status(pending.phase))
                    .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("composer.pending.status")
                Spacer(minLength: 0)
                if pending.phase == .pending {
                    Button("Cancel send") { composer.cancelSend() }.font(.amb(.caption))
                        .accessibilityIdentifier("composer.pending.cancel")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Amb.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Amb.border))
            .padding(.horizontal, 10)
            .accessibilityElement(children: .contain)
        }
    }
}

/// A member offered in the mention picker: the directory entry (its `label` is the shown name) and how they look.
struct MentionCandidate: Identifiable, Equatable, Sendable {
    let member: MemberRecord
    let person: PersonDisplay
    var id: String { member.npub }
}

struct MentionPicker: View {
    let suggestions: [MentionSuggestion]
    /// Directory entries, for the avatars of people and agents.
    let people: [MentionCandidate]
    var highlighted = 0
    let pick: (MentionSuggestion) -> Void
    /// One row's height, growing with the text size so the cap below always shows whole rows.
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = 46

    /// The list shows at most this many rows and scrolls for the rest, so the composer and the message above it stay
    /// visible with the keyboard up (the iPhone's list had taken over the screen).
    static var visibleRows: Int {
        #if os(iOS)
        7
        #else
        8
        #endif
    }

    var body: some View {
        let current = suggestions[min(highlighted, suggestions.count - 1)].id
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(suggestions) { suggestion in
                        let selected = suggestion.id == current
                        Button { pick(suggestion) } label: {
                            HStack(spacing: 10) {
                                MentionIcon(mention: suggestion.mention, people: people)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(suggestion.mention.label).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                                    Text(suggestion.detail).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: rowHeight)
                            .background(selected ? Amb.selectedFill : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(suggestion.id)
                        .accessibilityLabel("\(suggestion.mention.label), \(suggestion.detail)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("mention.\(suggestion.mention.label)")
                    }
                }
            }
            // Seven is a ceiling: yield vertical space to the composer/keyboard on short phones.
            .frame(idealHeight: min(CGFloat(suggestions.count), CGFloat(Self.visibleRows)) * rowHeight,
                   maxHeight: min(CGFloat(suggestions.count), CGFloat(Self.visibleRows)) * rowHeight)
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: current) { _, id in withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
        }
        .padding(.vertical, 4)
        .background(Amb.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mention.list")
    }
}

/// A person's or agent's avatar, or the record kind's symbol (document, task, conversation, channel, scope).
struct MentionIcon: View {
    let mention: Mention
    let people: [MentionCandidate]
    var size: CGFloat = 32

    static func symbol(_ type: MentionType) -> String {
        switch type {
        case .agent, .person: "person.crop.circle"
        case .doc: "doc.text"
        case .task: "checkmark.circle"
        case .chat: "bubble.left.and.text.bubble.right"
        case .channel: "number"
        case .scope: "square.stack.3d.up"
        case .file: "target"
        case .routine: "repeat"
        }
    }

    var body: some View {
        if mention.type.isActor, let person = people.first(where: { $0.member.npub == mention.npub })?.person {
            PersonAvatar(person: person).scaleEffect(size / 32).frame(width: size, height: size)
        } else {
            Image(systemName: Self.symbol(mention.type))
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(Amb.primaryText)
                .frame(width: size, height: size)
                .background(Amb.muted, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// The sample-data label under the navigation bar of a pushed screen only (a root already shows the shell banner).
struct PushedFixtureLabel: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.fixtureLabel() } else { content }
    }
}

/// People, agents and records picked for this message, as pills in the composer's strip (as on the web). Each is removable here,
/// or with Backspace in the field. The visible `@Name` and the structured mention are kept together by the composer.
struct ComposerMentionPills: View {
    let mentions: [Mention]
    let people: [MentionCandidate]
    let remove: (Mention) -> Void

    var body: some View {
        ForEach(mentions, id: \.self) { mention in
            HStack(spacing: 2) {
                MentionIcon(mention: mention, people: people, size: 20)
                Text(mention.label).font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                    .padding(.leading, 4)
                Button { remove(mention) } label: {
                    Image(systemName: "xmark").font(.amb(.caption2).weight(.bold)).foregroundStyle(Amb.mutedForeground)
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(mention.label)")
                .accessibilityIdentifier("composer.mention.remove")
            }
            .padding(.leading, 6)
            .background(Amb.card, in: Capsule())
            .overlay(Capsule().stroke(Amb.border, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Mentioning \(mention.label)")
            .accessibilityIdentifier("composer.mention.pill")
        }
    }
}

private extension View {
    /// Caps your own Mac bubble's width outside any thread link around it, so the bubble always sits against its avatar.
    @ViewBuilder func ownBubbleWidth(_ mine: Bool) -> some View {
        #if os(macOS)
        if mine { frame(maxWidth: 640 * ChatTypography.scale, alignment: .trailing) } else { self }
        #else
        self
        #endif
    }
}

private struct BackupRecordingView: View {
    let queue: TransferQueue
    let target: ChatTarget
    let close: () -> Void
    @Environment(\.scenePhase) private var scene
    @State private var capture: BackupCapture?
    @State private var player: AVAudioPlayer?
    @State private var notice: String?
    @State private var saving = false
    @State private var started: Date?
    @State private var localBytes = 0
    @State private var discard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let capture {
                if let started {
                    Text("Recording · \(started, style: .timer)")
                    if let item = queue.liveDraft(for: target) {
                        Text("\(localBytes / 1048576) MiB local · \(item.confirmed / 1048576) MiB backed up")
                        if let issue = item.issue { Text(issue).font(.caption) }
                        if item.state == .failed { Button("Retry backup") { queue.resume(item.id) } }
                    }
                } else { Text("Checking microphone and recording format…") }
                Button("Stop and keep locally") { stop() }
                    .task {
                        do {
                            #if os(iOS)
                            guard await PhoneAudioCapture.permission() else { throw CocoaError(.userCancelled) }
                            #else
                            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CocoaError(.userCancelled) }
                            #endif
                            try Task.checkCancellation()
                            guard self.capture === capture else { return }
                            try await capture.start(target: target)
                            #if os(iOS)
                            guard scene == .active else { stop(); return }
                            #endif
                            started = Date()
                            while !Task.isCancelled {
                                try await Task.sleep(for: .seconds(2))
                                try capture.checkpoint()
                                if let item = queue.liveDraft(for: target), let url = queue.recordingCopy(item) {
                                    localBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? localBytes
                                }
                            }
                        } catch {
                            if self.capture === capture {
                                notice = "Recording stopped. Check microphone access and use a 44.1 or 48 kHz input. Any saved audio stays here."
                                stop()
                            }
                        }
                    }
            } else if let item = queue.liveDraft(for: target), let url = queue.recordingCopy(item) {
                Text("Private recording · \(item.confirmed / 1048576) MiB backed up")
                Text("Publishing shares the recording with this conversation and requests transcription.").font(.caption)
                HStack {
                    Button("Play") {
                        do {
                            player = try AVAudioPlayer(contentsOf: url)
                            if player?.play() != true { throw CocoaError(.fileReadCorruptFile) }
                        } catch { notice = "Could not play the local recording." }
                    }
                    Button("Publish audio note") {
                        player?.stop()
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await queue.confirmBackup(item.id, target: target); close() }
                            catch { notice = "Could not prepare this recording. The local file is still in Transfers." }
                        }
                    }
                    Button("Discard", role: .destructive) { discard = true }
                        .confirmationDialog("Delete this recording and cancel its private backup?", isPresented: $discard) {
                            Button("Delete recording", role: .destructive) { player?.stop(); queue.cancel(item.id); close() }
                        }
                }.disabled(saving || queue.activeRecording == item.id)
            } else {
                Text("Use the current system input. Full 8 MiB parts can upload privately before you publish. Keep the local copy. Leaving this view stops recording.")
                Button("Start recording with private backup") {
                    notice = nil
                    localBytes = 0
                    capture = BackupCapture(queue: queue)
                }.disabled(queue.activeRecording != nil)
            }
            if let notice { Text(notice).font(.caption) }
            if capture == nil { Button("Back") { close() }.disabled(saving) }
        }
        .padding(10)
        .onDisappear { stop() }
        #if os(iOS)
        .onChange(of: scene) { _, phase in if phase != .active, started != nil { stop() } }
        #endif
    }

    private func stop() {
        player?.stop()
        capture?.stop()
        capture = nil
        started = nil
    }
}

struct RoutineMessageActions: View {
    @Environment(AppModel.self) private var model
    let link: RoutineRunLink
    @State private var showingRun = false

    var body: some View {
        HStack(spacing: 6) {
            Button("Routine", systemImage: "repeat") { Self.open(link, model: model, edit: false) }
                .accessibilityIdentifier("routine.pill")
            Button("Run", systemImage: "clock") { showingRun = true }
                .accessibilityIdentifier("routine.runPill")
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
        .sheet(isPresented: $showingRun) {
            LinkedRoutineRun(link: link, boundary: model.selectedWorkspaceBoundary)
                .environment(model)
        }
    }

    static func open(_ link: RoutineRunLink, model: AppModel, edit: Bool) {
        guard model.canRead, model.selectedWorkspaceBoundary?.workspaceId == link.workspace,
          model.navigation.value.groups.contains(where: {
            $0.id == link.scope && $0.channels.contains(where: { $0.id == link.channel })
          }) else { model.notice = "Routine channel unavailable. Check workspace and access."; return }
        #if os(macOS)
        model.pendingRoutineTarget = .init(workspaceId: link.workspace, routineId: link.routine, edit: edit)
        #else
        model.phoneRoutineID = link.routine
        model.phoneEditRoutine = edit
        #endif
        model.openLoops()
    }
}

struct LinkedRoutineRun: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let link: RoutineRunLink
    let boundary: WorkspaceBoundary?
    @State private var run: RoutineLedgerRun?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Run details").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.accessibilityIdentifier("routine.closeRun")
            }
            if failed || boundary != model.selectedWorkspaceBoundary || !model.isUnlocked {
                Text("Run unavailable. Check the original channel, access and connection.")
            } else if let run {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(run.displayState + " · " + run.recordedAt).bold()
                        Text(run.occurrenceId).font(.caption.monospaced())
                        if let error = run.error { Text(verbatim: error).foregroundStyle(.red) }
                        ForEach(run.steps) { step in
                            Divider()
                            Text(step.stepKey + " · " + step.state).bold()
                            Text([step.startedAt, step.finishedAt].compactMap { $0 }.joined(separator: " – "))
                            if let inputs = step.inputsJSON { Text(verbatim: "Inputs  " + inputs) }
                            if let result = step.result { Text(verbatim: "Output  " + result) }
                            if let data = step.dataJSON { Text(verbatim: data) }
                            if let ref = step.stepData {
                                SavedRoutineStep(boundary: boundary, link: link, step: step.stepKey, reference: ref)
                            }
                            if let error = step.error { Text(verbatim: error).foregroundStyle(.red) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.accessibilityIdentifier("routine.exact." + run.occurrenceId)
            } else { ProgressView("Finding run…") }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
        .task {
            guard let boundary, boundary.workspaceId == link.workspace,
              let target = model.personalInboxTarget(workspaceId: link.workspace),
              target.boundary == boundary, target.isCurrent, let runtime = target.typed,
              model.navigation.value.groups.contains(where: {
                $0.id == link.scope && $0.channels.contains(where: { $0.id == link.channel })
              }) else { failed = true; return }
            do {
                var cursor: String?
                var seen = Set<String>()
                repeat {
                    try Task.checkCancellation()
                    let page = try await runtime.routineHistory(channel: link.channel, cursor: cursor)
                    guard target.isCurrent, model.selectedWorkspaceBoundary == boundary else { break }
                    if let item = page["items"]?.values?.first(where: link.matches),
                       let parsed = RoutineLedgerRun.parse(item) {
                        run = parsed
                        return
                    }
                    guard let next = page["next_cursor"]?.text, seen.insert(next).inserted else { break }
                    cursor = next
                } while true
            } catch {}
            failed = true
        }
    }
}

private struct SavedRoutineStep: View {
    @Environment(AppModel.self) private var model
    let boundary: WorkspaceBoundary?
    let link: RoutineRunLink
    let step: String
    let reference: RoutineStepDataRef
    @State private var loaded: String?
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        DisclosureGroup("Saved data · revision \(reference.revision)") {
            if let loaded {
                Text(verbatim: loaded).font(.caption.monospaced()).textSelection(.enabled)
            } else if loading {
                ProgressView()
            } else {
                Button(failed ? "Retry loading saved data" : "Load saved data") {
                    Task { await load() }
                }
                if failed { Text("Could not verify this revision. Check access and the workspace schema.") }
            }
        }
    }

    private func load() async {
        guard let boundary, model.selectedWorkspaceBoundary == boundary,
              let target = model.personalInboxTarget(workspaceId: link.workspace),
              target.boundary == boundary, target.isCurrent, let runtime = target.typed else { return }
        loading = true
        defer { loading = false }
        let request = link, key = step, ref = reference
        do {
            let result = try await target.runtime.engine.perform("routine-data-\(request.occurrence)-\(key)-\(ref.attemptId)", priority: .user) {
                try await runtime.routineStepDataRead(channel: request.channel, subjectId: request.routine,
                    occurrenceId: request.occurrence, stepKey: key, reference: ref)
            }
            guard target.isCurrent, model.selectedWorkspaceBoundary == boundary, model.isUnlocked else { return }
            guard result.current?.revision == ref.revision, result.current?.dataSHA256 == ref.dataSHA256
            else { failed = true; return }
            loaded = result.rawJSON
        } catch { failed = true }
    }
}
