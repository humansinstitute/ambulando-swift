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

    var body: some View {
        let done = actions.done(item), markUnread = actions.markUnread(item)
        let source = DeckActivity.sourceLabel(item, channelLabels: labels)
        HStack(alignment: .top, spacing: 8) {
            ThreadRouteLink(route: route) {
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
            VStack(spacing: 4) {
                if showsDeckActions, let type = pinType { PinButton(type: type, id: item.recordId, title: item.title, workspace: workspace) }
                if showsDeckActions, item.kind == .task, item.taskState == TaskState.review.rawValue, item.isUnread {
                    Button { markTaskDone() } label: { Image(systemName: "checkmark.square").frame(width: 28, height: 26) }
                        .buttonStyle(.plain).foregroundStyle(Amb.success)
                        .accessibilityLabel("Mark task done").accessibilityIdentifier("deck.inbox.done")
                }
                if item.isUnread, let state = actions.viewState(item) {
                    Button { model.markRead([state], in: workspace) } label: { Image(systemName: "envelope.open").frame(width: 28, height: 26) }
                        .buttonStyle(.plain).foregroundStyle(Amb.info)
                        .accessibilityLabel("Mark read").accessibilityIdentifier("deck.inbox.read")
                }
                if done != nil || markUnread != nil { InboxCardMenu(done: done, markUnread: markUnread) }
            }
        }
        .modifier(DeckRowStyle(unread: item.isUnread, tint: DeckInbox.tint(item.kind)))
        // A card restored from Dismissed keeps its accessibility element otherwise, and VoiceOver goes on reading "dismissed".
        .id("\(item.id)/\(item.isDismissed)")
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

/// The card's "…" menu: Done with this update and Mark unread (which also brings a dismissed card back).
private struct InboxCardMenu: View {
    let done: (() -> Void)?
    let markUnread: (() -> Void)?

    var body: some View {
        #if os(macOS)
        NativeMessageActions(items: [
            done.map { action in NativeMessageAction("Done with this update", "checkmark.circle") { action() } },
            markUnread.map { action in NativeMessageAction("Mark unread", "envelope.badge") { action() } },
        ].compactMap { $0 }, identifier: "deck.inbox.more", label: "Update actions", help: "Opens the actions for this update")
            .frame(width: 28, height: 26)
        #else
        Menu {
            if let done { Button("Done with this update", action: done) }
            if let markUnread { Button("Mark unread", action: markUnread) }
        } label: {
            Image(systemName: "ellipsis").frame(width: 28, height: 26)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(Amb.mutedForeground)
        .accessibilityLabel("Update actions").accessibilityIdentifier("deck.inbox.more")
        #endif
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
