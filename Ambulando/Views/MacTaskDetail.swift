import AmbulandoCore
import SwiftUI

#if os(macOS)
/// The Mac task screen reads top to bottom: title, description, subtasks, then the conversation, with the task's
/// properties in a rail at 900pt and wider (a grid under the title when narrower). Title and description are edited in
/// place; every change goes through the same version-checked writes as the Edit sheet and the property menus
/// (`TaskDetailView.patch/assign/submit`), so a concurrent change is detected, not overwritten. Subtasks keep the shared
/// relationship-cache view (partial/unavailable notes, cycle guard, refresh, add subtask, parent link); comments keep
/// mentions, pasted files and pending/unsent lines, now oldest first with the composer last.
struct MacTaskScreen: View {
    @Environment(AppModel.self) private var model
    let taskId: String
    let workspace: WorkspaceRecord
    let store: LocalStore
    let snapshot: TaskDetailSnapshot
    let loaded: Bool
    let patch: (TaskRow, [String: String]) -> Void
    let assign: (TaskRow, String?) -> Void
    let setState: (String) -> Void
    @State private var titleDraft = ""
    @State private var editingDescription = false
    @State private var descriptionDraft = ""
    @State private var comment = ""
    @State private var archiving = false
    @FocusState private var titleFocused: Bool

    /// Under this width the rail folds into a grid under the title.
    static let railWidth: CGFloat = 900
    private var railColumn: CGFloat { 280 * min(TextScale.shared.factor, 1.3) }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= Self.railWidth
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    main(wide: wide)
                        .padding(.horizontal, 32).padding(.vertical, 20)
                        .frame(maxWidth: 760, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if wide, let row = snapshot.row {
                    Rectangle().fill(Amb.border).frame(width: 0.5)
                    ScrollView { rail(row).padding(20) }.frame(width: railColumn)
                        .accessibilityIdentifier("task.rail")
                }
            }
        }
        .confirmationDialog("Archive this task?", isPresented: $archiving) {
            Button("Archive", role: .destructive) { setState(TaskState.archive.rawValue) }
        }
        .onChange(of: snapshot.row?.title, initial: true) { _, title in if !titleFocused { titleDraft = title ?? "" } }
        .onChange(of: titleFocused) { _, focused in if !focused { saveTitle() } }
        .onDisappear { if titleFocused { saveTitle() } }
    }

    // MARK: Main column

    @ViewBuilder private func main(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if let row = snapshot.row {
                VStack(alignment: .leading, spacing: 8) {
                    if let channel = snapshot.choice.channelName(row.task.channelId) {
                        Text([snapshot.choice.scopeName(row.task.scopeId), "#\(channel)"].compactMap { $0 }.joined(separator: " · "))
                            .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    }
                    TextField("Task title", text: $titleDraft, axis: .vertical)
                        .textFieldStyle(.plain).font(Amb.editorial).foregroundStyle(Amb.foreground)
                        .focused($titleFocused)
                        .onSubmit { titleFocused = false }
                        .onExitCommand { titleDraft = row.title; titleFocused = false }
                        .accessibilityIdentifier("task.title")
                    ForEach(row.pending) { WriteStatusLine(item: $0, label: label(for: $0)) }
                }
                if !wide { grid(row) }
                description(row)
                TaskSubtasksView(taskId: taskId, workspace: workspace, store: store, ancestors: [taskId])
                activity(row)
            } else if loaded {
                SyncNote(text: model.isUnlocked ? "Loading task…" : "This task is not saved on this \(Device.name) yet. Unlock to load it.")
            }
            if let error = model.syncError(forKey: WorkspaceSync.taskKey(workspace.id, taskId)) { SyncNote(text: error, tone: .warning) }
        }
    }

    // MARK: Description

    @ViewBuilder private func description(_ row: TaskRow) -> some View {
        if editingDescription {
            VStack(alignment: .trailing, spacing: 8) {
                ContentTextEntry(text: $descriptionDraft, placeholder: "Add a description…", workspace: workspace,
                                 field: "task-description-\(row.task.id)", macEditorHeight: 140)
                    .padding(10)
                    .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.borderStrong))
                    .accessibilityIdentifier("edittask.description")
                HStack(spacing: 8) {
                    Button("Cancel") { editingDescription = false }.buttonStyle(.ambCompactGhost)
                        .keyboardShortcut(.escape, modifiers: [])
                        .accessibilityIdentifier("edittask.cancel")
                    Button("Save") { saveDescription(row) }.buttonStyle(.ambCompactPrimary)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("edittask.save")
                }
            }
        } else {
            Button {
                descriptionDraft = row.task.description ?? ""
                editingDescription = true
            } label: {
                Group {
                    if let text = row.task.description, !text.isEmpty {
                        MessageBody(text: text, workspace: workspace)
                    } else {
                        Text("Add a description…").font(.amb(.body)).foregroundStyle(Amb.mutedForeground)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to edit the description")
            .accessibilityLabel("Description")
            .accessibilityHint("Click to edit")
            .accessibilityIdentifier("task.description")
        }
    }

    // MARK: Properties

    private func rail(_ row: TaskRow) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Properties").font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            ForEach(Array(properties(row).enumerated()), id: \.offset) { _, property in
                HStack(alignment: .center, spacing: 10) {
                    Text(property.0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        .frame(width: 82 * min(TextScale.shared.factor, 1.3), alignment: .leading)
                    property.1
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func grid(_ row: TaskRow) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(Array(properties(row).prefix(3).enumerated()), id: \.offset) { _, property in
                GridRow {
                    Text(property.0).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    property.1
                }
            }
        }
    }

    /// Status, Size and Assignee are controls; the rest are shown.
    private func properties(_ row: TaskRow) -> [(String, AnyView)] {
        let names = snapshot.names, me = model.identity.npub
        let state = TaskState(rawValue: row.state) ?? .new
        var out: [(String, AnyView)] = [
            ("Status", AnyView(PropertyMenu(identifier: "task.state") {
                ForEach(TaskState.board + [.backlog], id: \.self) { value in
                    Button(value.label) { if row.state != value.rawValue { setState(value.rawValue) } }
                }
                Divider()
                Button("Archive…", role: .destructive) { archiving = true }
            } label: {
                HStack(spacing: 6) { TaskStatusRing(state: state); Text(state.label) }
            })),
            ("Size", AnyView(PropertyMenu(identifier: "task.priority") {
                ForEach(TaskPriority.editable, id: \.self) { size in
                    Button { patch(row, ["priority": size.rawValue]) } label: { Text(size.label); Text(size.meaning) }
                }
            } label: {
                TaskSizeLabel(priority: row.priority)
            })),
            ("Assignee", AnyView(TaskAssigneeControl(selected: row.assignee, members: snapshot.members, people: snapshot.people) { assign(row, $0) })),
        ]
        if let channel = snapshot.choice.channelName(row.task.channelId) {
            out.append(("Channel", AnyView(Text("#\(channel)").font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground))))
        }
        if let creator = row.task.createdByNpub {
            out.append(("Created by", AnyView(HStack(spacing: 6) {
                PersonAvatar(person: snapshot.people.person(creator), size: 18)
                Text(displayName(creator, names, me: me))
            }.font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground))))
        }
        out.append(("Created", AnyView(Text(ChatTime.label(row.task.createdAt)).font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground))))
        out.append(("Updated", AnyView(Text(ChatTime.label(row.task.updatedAt)).font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground))))
        return out
    }

    // MARK: Activity

    private func activity(_ row: TaskRow) -> some View {
        let count = snapshot.comments.count + snapshot.pendingComments.count
        return VStack(alignment: .leading, spacing: 14) {
            Rectangle().fill(Amb.border).frame(height: 0.5)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Activity").font(.amb(.headline)).foregroundStyle(Amb.itemHeading)
                Text(count == 1 ? "1 comment" : "\(count) comments").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            }
            if let creator = row.task.createdByNpub {
                HStack(spacing: 8) {
                    PersonAvatar(person: snapshot.people.person(creator), size: 18)
                    Text("\(displayName(creator, snapshot.names, me: model.identity.npub)) created the task · \(ChatTime.label(row.task.createdAt))")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
            }
            ForEach(snapshot.comments.sorted { $0.createdAt < $1.createdAt }) { c in
                CommentRow(comment: c, people: snapshot.people, workspace: workspace)
            }
            ForEach(snapshot.pendingComments) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.string("body") ?? "").font(.amb(.body)).foregroundStyle(Amb.secondaryForeground)
                    WriteStatusLine(item: item, label: "Comment")
                }
                .accessibilityIdentifier("comment.pending")
            }
            commentComposer
        }
    }

    private var commentComposer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ContentTextEntry(text: $comment, placeholder: "Leave a comment…", workspace: workspace, field: "task-comment-\(taskId)", actorMentions: true)
                .lineLimit(1...6)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel, style: .continuous).stroke(Amb.borderStrong))
                .accessibilityIdentifier("comment.field")
            Button { sendComment() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)) }
                .buttonStyle(.plain)
                .foregroundStyle(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Amb.mutedForeground : Amb.primaryText)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Send (⌘↵)")
                .accessibilityLabel("Send comment").accessibilityIdentifier("comment.send")
        }
    }

    // MARK: Writes

    private func saveTitle() {
        guard let row = snapshot.row else { return }
        let t = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { titleDraft = row.title; return }
        if t != row.task.title { patch(row, ["title": t]) }
    }

    private func saveDescription(_ row: TaskRow) {
        if descriptionDraft != (row.task.description ?? "") { patch(row, ["description": descriptionDraft]) }
        editingDescription = false
    }

    private func sendComment() {
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if model.submit(WriteIntent(kind: .taskComment, targetId: taskId, payload: ["body": text, "mentions": CommentMentions.actors(in: text).map(\.requestObject)]), in: workspace) { comment = "" }
    }

    private func label(for item: WriteItem) -> String {
        switch item.kind {
        case .taskState: "State change"
        case .taskPatch: "Edit"
        case .taskAssign: "Assignment"
        default: "Change"
        }
    }
}

/// A property's value as a quiet menu (plain text until hovered).
private struct PropertyMenu<Items: View, Label: View>: View {
    let identifier: String
    @ViewBuilder let items: () -> Items
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu { items() } label: {
            label().font(.amb(.footnote)).foregroundStyle(Amb.foreground)
                .padding(.horizontal, 6).padding(.vertical, 3).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .ambHover()
        .accessibilityIdentifier(identifier)
    }
}
#endif
