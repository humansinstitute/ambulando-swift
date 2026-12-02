import AmbulandoCore
import SwiftUI

struct RemindersSnapshot: Sendable, Equatable {
    var rows: [TaskRow] = []
    var viewer: MemberRecord?
    var board: ChannelRecord?
    var refreshed = false
}

struct RemindersView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var snapshot = LiveQuery<RemindersSnapshot>(initial: RemindersSnapshot())
    @State private var showCompleted = false
    private var readable: Bool { model.isUnlocked && model.selectedWorkspace?.id == workspace.id }
    private var rows: [TaskRow] { snapshot.value.rows.filter { Reminders.listsPersonalState($0.state, showCompleted: showCompleted) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Note to Self").font(Amb.editorial)
                    Text("Your task list · \(workspace.label)")
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
                Spacer()
                Button("Refresh") { refresh(force: true) }
                    .disabled(!readable || snapshot.value.board == nil)
                    .accessibilityIdentifier("reminders.refresh")
            }.padding(16)
            if !readable {
                EmptyNote(title: "Reminders locked", systemImage: "lock", detail: "Unlock to show your saved tasks.")
            } else if let error = snapshot.error {
                SyncNote(text: error, tone: .warning)
            } else if !snapshot.loaded {
                ProgressView("Loading saved tasks…").padding()
            } else if snapshot.value.viewer == nil {
                SyncNote(text: "Note to Self requires your signed-in human workspace identity. Connect to refresh membership.", tone: .warning)
            } else if snapshot.value.board == nil {
                SyncNote(text: "Your private Note to Self list is unavailable. Open your existing Note to Self conversation to refresh it.", tone: .warning)
            } else {
                Toggle("Show completed", isOn: $showCompleted)
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #endif
                    .padding(.horizontal, 16).accessibilityIdentifier("reminders.completed")
                list
            }
        }
        .navigationTitle("Reminders")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reminders.destination")
        .task(id: readable) { if readable { start() } else { snapshot.stop() } }
        .task(id: snapshot.value.board?.id) { if readable { refresh() } }
        .onDisappear { snapshot.stop() }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if !snapshot.value.refreshed { SyncNote(text: "Showing saved tasks. Updates load when connected.") }
                if let error = refreshError { SyncNote(text: "Saved tasks shown. \(error)", tone: .warning) }
                if rows.isEmpty {
                    Text(showCompleted ? "No saved tasks in Note to Self." : "No saved open tasks in Note to Self.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("reminders.empty")
                }
                ForEach(rows) { row in
                    NavigationLink(value: WorkRoute.task(workspaceId: workspace.id, taskId: row.id)) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(row.title).font(.amb(.body).weight(.semibold))
                                Spacer()
                                TaskStatusBadge(state: row.state)
                            }
                            ForEach(row.pending) { WriteStatusLine(item: $0, label: "Task change") }
                        }.padding(12).background(Amb.card, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reminder.\(row.title)")
                }
                // Keep rejected completion/assignment feedback available even when its optimistic row was hidden.
                ForEach(snapshot.value.rows.filter { !Reminders.listsPersonalState($0.state, showCompleted: showCompleted) }) { row in
                    ForEach(row.pending.filter { !$0.isPending }) { WriteStatusLine(item: $0, label: "Task change") }
                }
            }.padding(16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reminders.list")
        .refreshable { refresh(force: true) }
    }

    private var refreshError: String? {
        snapshot.value.board.flatMap { model.syncError(forKey: WorkspaceSync.tasksKey(workspace.id, $0.id)) }
    }

    private func refresh(force: Bool = false) {
        model.withWorkspace(workspace) { sync, c in await sync.refreshPersonalTasks(c, workspace, force: force) }
    }

    private func start() {
        let w = workspace.id, store = store, connection = model.connection, signer = model.connection?.signerNpub ?? ""
        snapshot.start(store: store, matches: {
            ($0.workspaceId == nil || $0.workspaceId == w) && [.tasks, .writes, .members, .channels, .scopes, .access, .appState].contains($0.table)
        }) {
            let viewer = Reminders.viewer(try await store.reader.members(workspaceId: w), workspace: w, signer: signer)
            let board = try await store.reader.personalTaskBoard(workspaceId: w, signer: signer)
            guard let viewer, let board, let connection else { return RemindersSnapshot(viewer: viewer, board: board) }
            let writes = try await store.reader.writes(connectionId: connection.id, workspaceId: w)
            let tasks = try await store.reader.personalTasks(workspaceId: w, signer: signer)
            let byTask = Dictionary(grouping: writes, by: { $0.targetId ?? "" })
            let rows = tasks.map { TaskRow(task: $0, writes: byTask[$0.id] ?? []) }
            let refreshed = try await store.reader.listSyncComplete(workspaceId: w, key: WorkspaceSync.tasksKey(w, board.id)) == true
            return RemindersSnapshot(rows: rows, viewer: viewer, board: board, refreshed: refreshed)
        }
    }
}
