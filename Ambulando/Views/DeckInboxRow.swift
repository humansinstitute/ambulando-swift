import AmbulandoCore
import SwiftUI

extension DeckActivity.Item {
    /// The view state this card's read and inbox state live in. A file has one only where Tower keeps file state (otherwise no controls).
    var viewStateType: ViewStateRecord.ResourceType? {
        switch kind {
        case .chat: .thread
        case .task: .task
        case .document: .document
        case .file: .file
        }
    }
}

/// Done / Mark unread for the cards of one Inbox read (Deck and Home share it). A card offers them only when Tower keeps the
/// viewer's inbox state for it (an `inbox_version` on its view state); a file has one only where Tower keeps file state.
@MainActor struct InboxCardActions {
    let workspace: WorkspaceRecord
    let viewStates: [String: ViewStateRecord]
    let model: AppModel
    /// Done and Mark unread are for the Inbox; Activity (the full history) offers neither.
    var offersInbox = true
    /// Called with the card just dismissed, for the Undo notice.
    let onDismissed: (DeckActivity.Item) -> Void

    func viewState(_ item: DeckActivity.Item) -> ViewStateRecord? {
        item.viewStateType.flatMap { viewStates["\($0.rawValue):\(item.recordId)"] }
    }

    private func inboxState(_ item: DeckActivity.Item) -> ViewStateRecord? { viewState(item).flatMap { $0.supportsInbox ? $0 : nil } }

    func done(_ item: DeckActivity.Item) -> (() -> Void)? {
        guard offersInbox, let state = inboxState(item), !item.isDismissed else { return nil }
        if item.kind == .chat, let channel = model.context.channelId {
            return {
                guard model.isUnlocked, let connection = model.connection, let writes = model.writes,
                      model.selectedWorkspace?.id == workspace.id, model.selectedWorkspace?.appNpub == workspace.appNpub,
                      let boundary = model.selectedWorkspaceBoundary else {
                    model.notice = "Unlock this workspace to edit activity."
                    return
                }
                Task {
                    let failures = await writes.applyDeckAction(.done, rows: [item], states: [item.id: state],
                                                               history: false, connection: connection, workspace: workspace)
                    guard model.selectedWorkspaceBoundary == boundary, model.context.channelId == channel else { return }
                    if let reason = failures[item.id] { model.notice = reason }
                    else if let saved = try? await writes.store.reader.viewState(workspaceId: workspace.id, type: .thread, id: item.recordId),
                            saved.isInboxDismissed, model.selectedWorkspaceBoundary == boundary, model.context.channelId == channel {
                        onDismissed(item)
                    }
                }
            }
        }
        return { model.changeInbox(state, .dismiss(throughActivityVersion: state.activityVersion), in: workspace); onDismissed(item) }
    }

    func markUnread(_ item: DeckActivity.Item) -> (() -> Void)? {
        guard offersInbox, let state = inboxState(item), !item.isUnread || item.isDismissed else { return nil }
        return { model.changeInbox(state, .markUnread, in: workspace) }
    }

    /// Takes back a Done made a moment ago, leaving the card's read state as it was.
    func undo(_ item: DeckActivity.Item) {
        if let state = inboxState(item) { model.changeInbox(state, .restore, in: workspace) }
    }
}

/// One Inbox card (Deck's Inbox and Home's Latest updates): kind tile, source label and time, title, one-line update, and the
/// card's own actions.
struct DeckInboxRow: View {
    @Environment(AppModel.self) private var model
    let item: DeckActivity.Item
    let labels: [String: String]
    let workspace: WorkspaceRecord
    let actions: InboxCardActions
    /// Deck pins and marks review tasks done from its rows; Home's Latest updates offers neither.
    var showsDeckActions = true
    var identifier = "deck.inbox.item"
    @State private var deleteSource: MessageRecord?

    var body: some View {
        let done = actions.done(item), markUnread = actions.markUnread(item)
        let source = DeckActivity.sourceLabel(item, channelLabels: labels)
        VStack(alignment: .leading, spacing: 8) {
            ConversationActivityLink(item: item, workspace: workspace, route: route) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: DeckInbox.icon(item.kind)).font(.amb(.subheadline)).foregroundStyle(DeckInbox.tint(item.kind))
                        .frame(width: 28, height: 28)
                        .background(DeckInbox.tint(item.kind).opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(source).font(.amb(.caption).weight(.semibold)).foregroundStyle(DeckInbox.tint(item.kind)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(ChatTime.label(item.activityAt)).font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground)
                        }
                        Text(item.title).font(.amb(.subheadline).weight(item.isUnread ? .semibold : .regular)).foregroundStyle(Amb.foreground)
                            .lineLimit(2).multilineTextAlignment(.leading)
                        Text(DeckActivity.updateLine(item)).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                        if item.workingUntil != nil { DeckWorkingLabel(until: item.workingUntil) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(source): \(item.title)\(item.isUnread ? ", unread" : "")\(item.isDismissed ? ", dismissed" : "")")
            .accessibilityIdentifier(identifier)
            .accessibilityActionIf(done != nil, named: "Done with this update") { done?() }
            .accessibilityActionIf(markUnread != nil, named: "Mark unread") { markUnread?() }
            HStack(spacing: 4) {
                if item.kind == .chat, !item.isThread, let channel = item.channelId {
                    Button("Open thread") { model.openLegacyConversation(messageId: item.recordId, channelId: channel, in: workspace) }
                        .buttonStyle(.plain).foregroundStyle(Amb.info)
                        .accessibilityIdentifier("deck.inbox.adoptThread")
                    InboxCardActionButton(title: "Delete message", symbol: "trash", identifier: "deck.inbox.deleteLegacy") {
                        Task {
                            do { deleteSource = try await model.legacyConversationForDeletion(messageId: item.recordId, channelId: channel, in: workspace) }
                            catch { model.notice = error.localizedDescription }
                        }
                    }
                }
                if actions.offersInbox, actions.viewState(item)?.supportsInbox == true {
                    InboxCardActionButton(title: "Done with this update", symbol: "checkmark.circle", identifier: "deck.inbox.dismiss") { done?() }
                        .disabled(done == nil)
                }
                if showsDeckActions, let type = pinType { PinButton(type: type, id: item.recordId, title: item.title, workspace: workspace) }
                if actions.offersInbox, actions.viewState(item)?.supportsInbox == true {
                    InboxCardActionButton(title: "Mark unread", symbol: "envelope.badge", identifier: "deck.inbox.unread") { markUnread?() }
                        .disabled(markUnread == nil)
                }
                if showsDeckActions, item.kind == .task, item.taskState == TaskState.review.rawValue, item.isUnread {
                    Button { markTaskDone() } label: { Image(systemName: "checkmark.square").frame(width: Amb.touchTarget, height: Amb.touchTarget).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Amb.success)
                        .help("Mark task done")
                        .accessibilityLabel("Mark task done").accessibilityIdentifier("deck.inbox.done")
                }
                if item.isUnread, let state = actions.viewState(item) {
                    Button { model.markRead([state], in: workspace) } label: { Image(systemName: "envelope.open").frame(width: Amb.touchTarget, height: Amb.touchTarget).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Amb.info)
                        .help("Mark read")
                        .accessibilityLabel("Mark read").accessibilityIdentifier("deck.inbox.read")
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .modifier(DeckRowStyle(unread: item.isUnread, tint: DeckInbox.tint(item.kind)))
        // A card restored from Dismissed keeps its accessibility element otherwise, and VoiceOver goes on reading "dismissed".
        .id("\(item.id)/\(item.isDismissed)")
        .sheet(item: $deleteSource) { source in LegacyConversationDeleteReview(source: source, workspace: workspace) }
    }

    private var route: WorkRoute {
        let w = workspace.id
        switch item.kind {
        case .chat:
            if item.isThread, let channel = item.channelId { return .thread(workspaceId: w, channelId: channel, threadId: item.recordId) }
            return .channel(workspaceId: w, channelId: item.channelId ?? item.recordId)
        case .task: return .task(workspaceId: w, taskId: item.recordId)
        case .document: return .doc(workspaceId: w, docId: item.recordId)
        case .file: return .file(workspaceId: w, fileId: item.recordId)
        }
    }

    private var pinType: PinRecord.ResourceType? {
        switch item.kind {
        case .chat: item.isThread ? .thread : nil
        case .task: .task
        case .document: .document
        case .file: nil
        }
    }

    /// Mark done on a review task (as the web Deck): its state changes and it is marked read.
    private func markTaskDone() {
        model.submit(WriteIntent(kind: .taskState, targetId: item.recordId, payload: ["state": TaskState.done.rawValue]), in: workspace)
        if let state = actions.viewState(item) { model.markRead([state], in: workspace) }
    }
}

/// Direct, independently focusable controls; the footer leaves card text its full width.
private struct InboxCardActionButton: View {
    let title: String
    let symbol: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: Amb.touchTarget, height: Amb.touchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Amb.mutedForeground)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

private extension View {
    @ViewBuilder func accessibilityActionIf(_ enabled: Bool, named name: String, _ action: @escaping () -> Void) -> some View {
        if enabled { accessibilityAction(named: Text(name), action) } else { self }
    }
}

extension View {
    /// Retires the Undo offer as soon as the card it undoes is no longer dismissed (Mark unread, a restore from anywhere, or newer
    /// activity resurfacing it), so the notice never claims a dismissal that is gone. A card that was never seen dismissed yet (the
    /// local change is still landing) keeps its offer; the timer still ends it a few seconds after Done.
    func retiresStaleUndo(_ undo: Binding<DeckActivity.Item?>, dismissed: Set<String>) -> some View {
        onChange(of: dismissed) { old, new in
            if let offered = undo.wrappedValue, old.contains(offered.id), !new.contains(offered.id) { undo.wrappedValue = nil }
        }
    }
}

/// "Dismissed from your inbox" with Undo for a few seconds after Done.
struct InboxUndoNotice: View {
    let item: DeckActivity.Item
    let onUndo: (DeckActivity.Item) -> Void
    let onExpire: () -> Void

    var body: some View {
        HStack {
            Text("Dismissed from your inbox").font(.amb(.footnote)).foregroundStyle(Amb.foreground)
            Spacer(minLength: 8)
            Button("Undo") { onUndo(item); onExpire() }
                .buttonStyle(.plain).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.primaryText)
                .frame(minHeight: Amb.touchTarget)
                .accessibilityIdentifier("deck.inbox.undo")
        }
        .padding(.horizontal, 12)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.inbox.undoBar")
        .task(id: item.id) {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { onExpire() }
        }
    }
}

/// The dismissed cards of the latest five days, kept one tap away so Mark unread can bring any of them back.
struct DismissedHeader: View {
    let count: Int
    let open: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Text("\(open ? "Hide dismissed" : "Dismissed") (\(count))").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: Amb.touchTarget).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "Shown" : "Hidden")
        .accessibilityIdentifier("deck.inbox.dismissedToggle")
    }
}

/// A legacy message is converted by an explicit action before normal thread navigation is offered.
private struct ConversationActivityLink<Label: View>: View {
    @Environment(AppModel.self) private var model
    let item: DeckActivity.Item
    let workspace: WorkspaceRecord
    let route: WorkRoute
    @ViewBuilder let label: () -> Label

    var body: some View {
        if item.kind == .chat, !item.isThread, let channel = item.channelId {
            Button { model.openLegacyConversation(messageId: item.recordId, channelId: channel, in: workspace) } label: { label() }
        } else {
            ThreadRouteLink(route: route) { label() }
        }
    }
}

/// Displays the exact saved body being confirmed; deletion retains its observed revision through the durable queue.
private struct LegacyConversationDeleteReview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: MessageRecord
    let workspace: WorkspaceRecord
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete message?").font(.headline)
            Text("This removes the message from the shared channel.").font(.subheadline)
            ScrollView { Text(source.body.isEmpty ? "[No text]" : source.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("deck.inbox.deleteLegacy.error") }
            HStack {
                Button("Cancel") { dismiss() }.disabled(saving)
                Spacer()
                Button("Delete", role: .destructive) {
                    saving = true
                    Task {
                        do { try await model.deleteLegacyConversation(source, in: workspace); dismiss() }
                        catch { self.error = error.localizedDescription; saving = false }
                    }
                }
                .disabled(saving)
                .accessibilityIdentifier("deck.inbox.deleteLegacy.confirm")
            }
        }
        .padding(20).frame(minWidth: 320, minHeight: 320)
    }
}
