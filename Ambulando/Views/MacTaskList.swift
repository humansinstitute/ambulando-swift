import AmbulandoCore
import SwiftUI

#if os(macOS)
/// How the Mac task table orders rows inside a group. Manual (drag) ordering is not offered: Tower keeps no task order.
enum MacTaskSort: String, CaseIterable {
    case updated, size, title
    var label: String { rawValue.capitalized }
}

enum MacTaskGrouping: String, CaseIterable {
    case status, size, assignee, channel, none
    var label: String { self == .none ? "None" : rawValue.capitalized }
}

/// One group in the task table.
struct MacTaskGroup: Identifiable {
    let id: String
    let title: String
    var rows: [TaskRow]
    /// The status a task started from this group gets (status grouping only).
    var state: TaskState? = nil
    var kind: MacTaskGrouping
}

/// Search, sort and grouping as pure functions of the loaded rows, so they can be checked without a view.
enum MacTaskTable {
    static func sizeRank(_ priority: String) -> Int {
        ["rock": 0, "urgent": 0, "high": 0, "pebble": 1, "normal": 1, "sand": 2, "low": 2][priority] ?? 3
    }

    private static func matches(_ row: TaskRow, query q: String, snapshot: TasksSnapshot, me: String?) -> Bool {
        if row.title.lowercased().contains(q) || row.task.description?.lowercased().contains(q) == true { return true }
        let channel = snapshot.choice.channelLabels[row.task.channelId] ?? snapshot.choice.channelName(row.task.channelId)
        if channel?.lowercased().contains(q) == true { return true }
        guard let person = row.assignee else { return false }
        return displayName(person, snapshot.names, me: me).lowercased().contains(q)
    }

    static func sorted(_ rows: [TaskRow], by sort: MacTaskSort) -> [TaskRow] {
        switch sort {
        case .title: rows.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .updated: rows.sorted { $0.task.updatedAt > $1.task.updatedAt }
        case .size: rows.enumerated().sorted { (sizeRank($0.element.priority), $0.offset) < (sizeRank($1.element.priority), $1.offset) }.map(\.element)
        }
    }

    static func groups(_ snapshot: TasksSnapshot, query: String, sort: MacTaskSort, grouping: MacTaskGrouping, me: String?) -> [MacTaskGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rows = q.isEmpty ? snapshot.rows : snapshot.rows.filter { matches($0, query: q, snapshot: snapshot, me: me) }
        let made: [MacTaskGroup]
        switch grouping {
        case .status:
            let byState = Dictionary(grouping: rows) { $0.taskState ?? .new }
            made = ([.backlog] + TaskState.board).compactMap { state in
                guard let rows = byState[state], !rows.isEmpty else { return nil }
                return MacTaskGroup(id: state.rawValue, title: state.label, rows: rows, state: state, kind: .status)
            }
        case .size:
            let order = ["rock", "pebble", "sand"]
            let bySize = Dictionary(grouping: rows) { order.contains($0.priority) ? $0.priority : "other" }
            made = (order + ["other"]).compactMap { size in
                guard let rows = bySize[size], !rows.isEmpty else { return nil }
                return MacTaskGroup(id: size, title: TaskPriority(rawValue: size)?.label ?? "Other", rows: rows, kind: .size)
            }
        case .assignee:
            func name(_ npub: String) -> String { displayName(npub, snapshot.names, me: me) }
            let byPerson = Dictionary(grouping: rows) { $0.assignee ?? "" }
            let people = byPerson.keys.filter { !$0.isEmpty }.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
            made = (people + [""]).compactMap { npub in
                guard let rows = byPerson[npub], !rows.isEmpty else { return nil }
                return MacTaskGroup(id: npub.isEmpty ? "unassigned" : npub, title: npub.isEmpty ? "Unassigned" : name(npub), rows: rows, kind: .assignee)
            }
        case .channel:
            let byChannel = Dictionary(grouping: rows) { $0.task.channelId }
            let ids = byChannel.keys.sorted { (snapshot.choice.channelName($0) ?? "") < (snapshot.choice.channelName($1) ?? "") }
            made = ids.map { id in
                MacTaskGroup(id: id, title: snapshot.choice.channelName(id).map { "#\($0)" } ?? "Channel", rows: byChannel[id] ?? [], kind: .channel)
            }
        case .none:
            made = rows.isEmpty ? [] : [MacTaskGroup(id: "all", title: "All tasks", rows: rows, kind: .none)]
        }
        return made.map { group in var g = group; g.rows = sorted(g.rows, by: sort); return g }
    }
}

/// One entry per mounted list. Keep only data, never permission or action closures.
@MainActor
final class MacTaskTableCache {
    struct Projection {
        let groups: [MacTaskGroup]
        let selectable: Set<String>
    }
    private struct Key: Equatable {
        let rows: [TaskRow]
        let choice: ScopeChoice
        let names: [String: String]
        let query: String
        let sort: MacTaskSort
        let grouping: MacTaskGrouping
        let me: String?
    }
    private var entry: (Key, Projection)?
    private(set) var builds = 0

    // Single and bulk assignment sheets share the directory order.
    private var directory: (names: [String: String], me: String?, order: [String])?
    func people(_ names: [String: String], me: String?) -> [String] {
        if let directory, directory.names == names, directory.me == me { return directory.order }
        let order = names.keys.sorted {
            displayName($0, names, me: me).localizedStandardCompare(displayName($1, names, me: me)) == .orderedAscending
        }
        directory = (names, me, order)
        return order
    }

    func project(_ snapshot: TasksSnapshot, query: String, sort: MacTaskSort, grouping: MacTaskGrouping, me: String?) -> Projection {
        let key = Key(rows: snapshot.rows, choice: snapshot.choice, names: snapshot.names,
                      query: query, sort: sort, grouping: grouping, me: me)
        if let entry, entry.0 == key { return entry.1 }
        let groups = MacTaskTable.groups(snapshot, query: query, sort: sort, grouping: grouping, me: me)
        let ids = snapshot.selectable.intersection(groups.lazy.flatMap(\.rows).map(\.id))
        let result = Projection(groups: groups, selectable: ids)
        builds += 1
        entry = (key, result)
        return result
    }
}

/// Tasks as a table: toolbar controls live in `MacTaskListControls`; this is the labels row, groups, rows and the bulk
/// bar. The board is separate and unchanged. Bulk changes reuse the board's selection, leases and per-item failure
/// reporting (`TasksView.applyBulk`).
struct MacTaskList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.pushRoute) private var pushRoute
    let workspace: WorkspaceRecord
    let snapshot: TasksSnapshot
    let search: String
    let sort: MacTaskSort
    let grouping: MacTaskGrouping
    let me: String?
    @Binding var sortBinding: MacTaskSort
    @Binding var selected: Set<String>
    let current: (TaskRow) -> TaskRow?
    let canChange: (TaskRow) -> Bool
    /// A single task's own edits (allowed for parent tasks too).
    let canEdit: (TaskRow) -> Bool
    let busy: Bool
    let canWrite: Bool
    let defaultAgent: String?
    /// New task, with the status of the group it was started from.
    let newTask: (TaskState?) -> Void
    let setState: (TaskRow, TaskState) -> Void
    let edit: (TaskRow) -> Void
    let addSubtask: (TaskRow) -> Void
    /// Archive asks first, for the selection (a single task's menu selects just it).
    let archive: (Set<String>) -> Void
    /// One write per ticked task that needs it; failures are counted and those tasks stay ticked.
    let bulk: (@escaping (TaskRow) -> WriteIntent?) -> Void
    let boardAction: (TaskBoardAction) -> Void
    let chooseAgent: (String) -> Void
    @AppStorage("tasks.list.collapsed.v1") private var collapsedList = ""
    @State private var width: CGFloat = 0

    private var showsChannel: Bool { model.context.channelId == nil }

    enum Column: Hashable { case status, assignee, size, channel, updated }

    private var columns: Set<Column> {
        var all: [(Column, CGFloat)] = [(.status, Amb.ListLayout.statusColumn), (.assignee, Amb.ListLayout.personColumn), (.size, Amb.ListLayout.sizeColumn)]
        if showsChannel { all.append((.channel, Amb.ListLayout.placeColumn)) }
        all.append((.updated, Amb.ListLayout.timeColumn))
        // Grouped by status, the group row already says it; otherwise status matters more than when or where.
        let drop: [Column] = grouping == .status ? [.status, .updated, .channel, .assignee, .size] : [.updated, .channel, .assignee, .status, .size]
        return AmbTable.fitting(all, dropOrder: drop, width: width)
    }

    @State private var cache = MacTaskTableCache()
    @State private var assigning: TaskRow?
    @State private var bulkAssign = false
    @State private var agentSearch = false
    private var recipients: [MacRecipient] {
        people.map { key in
            MacRecipient(id: key, name: name(key), kind: snapshot.agents.contains { $0.npub == key } ? "Agent" : "Member")
        }
    }

    var body: some View {
        let projection = cache.project(snapshot, query: search, sort: sort, grouping: grouping, me: me)
        let groups = projection.groups
        VStack(spacing: 0) {
            columnLabels(canWrite && !busy ? projection.selectable : [])
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !snapshot.creating.isEmpty { creatingGroup }
                    ForEach(groups) { group in
                        if group.kind != .none { groupRow(group) }
                        if group.kind == .none || !collapsed.contains(key(group)) {
                            ForEach(group.rows) { row in taskRow(row).modifier(AmbTableRule(selected: selected.contains(row.id))) }
                        }
                    }
                    if groups.isEmpty, !search.isEmpty {
                        Text("No tasks match “\(search)”.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                }
                .padding(.bottom, selected.isEmpty ? Amb.Space.xl : 88 * TextScale.shared.factor)
            }
        }
        .overlay(alignment: .bottom) {
            if !selected.isEmpty { bulkBar.padding(.bottom, Amb.Space.lg).transition(.move(edge: .bottom).combined(with: .opacity)) }
        }
        .animation(.easeOut(duration: 0.18), value: selected.isEmpty)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .clipped()
        .sheet(item: $assigning) { row in
            MacIdentitySearch(label: "Assign task", choices: recipients, selected: row.assignee) { key in
                if let fresh = current(row), canEdit(fresh) {
                    send(fresh.assignIntent(key))
                }
                assigning = nil
            }.padding().frame(width: 380)
        }
        .sheet(isPresented: $bulkAssign) {
            MacIdentitySearch(label: "Assign selected tasks", choices: recipients) { key in
                bulk { $0.assignIntent(key) }
                bulkAssign = false
            }.padding().frame(width: 380)
        }
        .sheet(isPresented: $agentSearch) {
            MacIdentitySearch(label: "Default agent", choices: snapshot.agents.map {
                MacRecipient(id: $0.npub, name: name($0.npub), kind: "Agent")
            }, selected: defaultAgent) { key in chooseAgent(key); agentSearch = false }
                .padding().frame(width: 380)
        }
    }

    // MARK: Columns

    private func columnLabels(_ rows: Set<String>) -> some View {
        let ticked = selected.intersection(rows).count
        return HStack(spacing: Amb.ListLayout.rowGap) {
            HStack(spacing: 0) {
                AmbTableCheckbox(state: ticked == 0 ? .off : ticked == rows.count ? .on : .mixed, label: "Select all tasks") {
                    if ticked == rows.count { selected.subtract(rows) } else { selected.formUnion(rows) }
                }
                .disabled(rows.isEmpty)
                .accessibilityIdentifier("tasks.selectAll")
                Color.clear.frame(width: AmbTable.titleIndent, height: 1)
                sortLabel("Task", .title)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if columns.contains(.status) { Text("Status").frame(width: Amb.ListLayout.statusColumn, alignment: .leading) }
            if columns.contains(.assignee) { Text("Assignee").frame(width: Amb.ListLayout.personColumn, alignment: .leading) }
            if columns.contains(.size) { sortLabel("Size", .size).frame(width: Amb.ListLayout.sizeColumn, alignment: .leading) }
            if columns.contains(.channel) { Text("Channel").frame(width: Amb.ListLayout.placeColumn, alignment: .leading) }
            if columns.contains(.updated) {
                HStack(spacing: 0) { Spacer(minLength: 0); sortLabel("Updated", .updated) }.frame(width: Amb.ListLayout.timeColumn)
            }
            Color.clear.frame(width: Amb.ListLayout.actionColumn, height: 1)
        }
        .font(.amb(.footnote).weight(.medium)).foregroundStyle(Amb.mutedForeground)
        .padding(.leading, AmbTable.gutter).padding(.trailing, Amb.ListLayout.trailing)
        .frame(height: 32 * TextScale.shared.factor)
        .overlay(alignment: .bottom) { Rectangle().fill(Amb.border).frame(height: 1) }
    }

    /// A column label that sorts by it (again to return to the default, Updated).
    private func sortLabel(_ title: String, _ value: MacTaskSort) -> some View {
        Button { sortBinding = sort == value ? .updated : value } label: {
            HStack(spacing: 3) {
                Text(title)
                if sort == value { Image(systemName: value == .title ? "arrow.up" : "arrow.down").font(.amb(.caption2)) }
            }
            .foregroundStyle(sort == value ? Amb.foreground : Amb.mutedForeground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(title.lowercased())")
        .accessibilityLabel("Sort by \(title.lowercased())")
        .accessibilityIdentifier("tasks.sort.\(value.rawValue)")
    }

    // MARK: Groups

    @ViewBuilder private func groupMark(_ group: MacTaskGroup) -> some View {
        switch group.kind {
        case .status: TaskStatusRing(state: group.state ?? .new)
        case .size: TaskSizeDot(priority: group.id)
        case .assignee:
            if group.id == "unassigned" {
                Circle().strokeBorder(Amb.faint, style: StrokeStyle(lineWidth: 1, dash: [2, 2])).frame(width: 16, height: 16)
            } else { avatar(group.id) }
        case .channel, .none: EmptyView()
        }
    }

    private func groupRow(_ group: MacTaskGroup) -> some View {
        AmbTableGroupRow(id: group.id, title: group.title, count: group.rows.count, closed: collapsed.contains(key(group)),
                         toggle: { toggle(group) }, addHelp: group.state.map { "New task in \($0.label)" } ?? "New task",
                         add: canWrite ? { newTask(group.state) } : nil) { groupMark(group) }
    }

    private var creatingGroup: some View {
        VStack(alignment: .leading, spacing: 0) {
            AmbTableSectionLabel(title: "Creating", count: snapshot.creating.count)
            ForEach(snapshot.creating) { item in
                HStack(spacing: Amb.ListLayout.rowGap) {
                    Text(item.string("title") ?? "Task").font(.amb(.body)).lineLimit(1)
                    Spacer(minLength: 0)
                    WriteStatusLine(item: item, label: "New task")
                }
                .padding(.leading, AmbTable.gutter).padding(.trailing, Amb.ListLayout.trailing)
                .frame(minHeight: Amb.ListLayout.rowHeight)
                .modifier(AmbTableRule())
            }
        }
    }

    private var collapsed: Set<String> { Set(collapsedList.split(separator: ",").map(String.init)) }
    private func key(_ group: MacTaskGroup) -> String { "\(group.kind.rawValue):\(group.id)" }
    private func toggle(_ group: MacTaskGroup) {
        var set = collapsed
        if set.contains(key(group)) { set.remove(key(group)) } else { set.insert(key(group)) }
        collapsedList = set.sorted().joined(separator: ",")
    }

    // MARK: Rows

    private func taskRow(_ row: TaskRow) -> some View {
        let ticked = selected.contains(row.id)
        return HStack(spacing: 0) {
            Color.clear.frame(width: AmbTable.gutter, height: 1)
            AmbTableCheckbox(state: ticked ? .on : .off, label: "Select \(row.title)") {
                guard let fresh = current(row), canChange(fresh) else { return }
                if ticked { selected.remove(fresh.id) } else { selected.insert(fresh.id) }
            }
            .disabled(!canChange(row))
            .accessibilityIdentifier("task.select.\(row.title)")
            Color.clear.frame(width: AmbTable.titleIndent, height: 1)
            rowContent(row)
        }
        .padding(.trailing, Amb.ListLayout.trailing)
        .frame(minHeight: Amb.ListLayout.rowHeight)
        .contextMenu { RowMenu { actions(row) } }
    }

    private struct RowMenu: View {
        let actions: () -> [NativeMessageAction]
        var body: some View { AmbTableMenuItems(items: actions()) }
    }

    private func rowContent(_ row: TaskRow) -> some View {
        HStack(spacing: Amb.ListLayout.rowGap) {
            WorkRecordLink(route: WorkRoute.task(workspaceId: workspace.id, taskId: row.id)) {
                HStack(spacing: Amb.ListLayout.rowGap) {
                    title(row).frame(maxWidth: .infinity, alignment: .leading)
                    if columns.contains(.status) {
                        HStack(spacing: 6) {
                            TaskStatusRing(state: row.taskState ?? .new)
                            Text(row.taskState?.label ?? row.state.capitalized).lineLimit(1)
                        }
                        .frame(width: Amb.ListLayout.statusColumn, alignment: .leading)
                    }
                    if columns.contains(.assignee) { assignee(row).frame(width: Amb.ListLayout.personColumn, alignment: .leading) }
                    if columns.contains(.size) { TaskSizeLabel(priority: row.priority).frame(width: Amb.ListLayout.sizeColumn, alignment: .leading) }
                    if columns.contains(.channel) {
                        Text(snapshot.choice.channelName(row.task.channelId).map { "#\($0)" } ?? "")
                            .lineLimit(1).frame(width: Amb.ListLayout.placeColumn, alignment: .leading)
                    }
                    if columns.contains(.updated) {
                        HStack(spacing: 0) { Spacer(minLength: 0); Text(TableTime.label(row.task.updatedAt)).lineLimit(1) }.frame(width: Amb.ListLayout.timeColumn)
                    }
                }
                .font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground)
            }
            .accessibilityIdentifier("task.\(row.title)")
            NativeMessageActions(deferredItems: { actions(row) }, identifier: "task.actions.\(row.title)", label: "Task actions", help: "More actions")
                .frame(width: Amb.ListLayout.actionColumn, height: 24)
        }
    }

    private func title(_ row: TaskRow) -> some View {
        HStack(spacing: Amb.Space.sm) {
            Text(row.title).font(.amb(.body))
                .foregroundStyle(row.taskState?.isTerminal == true ? Amb.secondaryForeground : Amb.foreground).lineLimit(1)
            if let counts = snapshot.subtasks[row.id] {
                Label("\(counts.done)/\(counts.total)", systemImage: "checklist")
                    .font(.amb(.caption)).foregroundStyle(Amb.secondaryForeground).monospacedDigit()
                    .accessibilityLabel("\(counts.done) of \(counts.total) subtasks done")
            }
            if !row.pending.isEmpty {
                Image(systemName: "arrow.up.circle").foregroundStyle(Amb.secondaryForeground).accessibilityLabel("Change not sent yet")
            }
            if row.writes.contains(where: { !$0.isPending }) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Amb.destructive).accessibilityLabel("Change not saved")
            }
        }
    }

    @ViewBuilder private func assignee(_ row: TaskRow) -> some View {
        if let npub = row.assignee {
            HStack(spacing: 6) { avatar(npub); Text(name(npub)).lineLimit(1) }
        } else {
            Text("Unassigned").foregroundStyle(Amb.secondaryForeground)
        }
    }

    private func avatar(_ npub: String) -> some View {
        InitialsAvatar(initials: PersonInitials.of(name(npub)), size: 18 * min(TextScale.shared.factor, 1.3))
    }

    private func name(_ npub: String) -> String { displayName(npub, snapshot.names, me: me) }

    private var people: [String] { cache.people(snapshot.names, me: me) }

    /// Everything you can do to one task in its ••• and right-click menus. A tick marks the current value.
    private func actions(_ row: TaskRow) -> [NativeMessageAction] {
        func mark(_ current: Bool) -> String { current ? "checkmark" : "" }
        func action(_ title: String, _ symbol: String, requiresLeaf: Bool = false,
                    perform: @escaping (TaskRow) -> Void) -> NativeMessageAction {
            NativeMessageAction(title, symbol) {
                guard let fresh = current(row), requiresLeaf ? canChange(fresh) : canEdit(fresh) else { return }
                perform(fresh)
            }
        }
        var items = [NativeMessageAction("Open", "arrow.up.right.square") {
            guard let fresh = current(row) else { return }
            pushRoute(WorkRoute.task(workspaceId: workspace.id, taskId: fresh.id))
        }]
        guard canEdit(row) else { return items }
        items += [
            action("Edit title and description…", "pencil", perform: edit),
            NativeMessageAction("Status", "circle.dashed", children: TaskState.board.map { state in
                action(state.label, mark(row.state == state.rawValue)) { setState($0, state) }
            }),
            NativeMessageAction("Assignee", "person", children: [
                action("Unassigned", mark(row.assignee == nil)) { send($0.assignIntent(nil)) },
                action("Find assignee…", "magnifyingglass") { assigning = $0 }
            ]),
            NativeMessageAction("Size", "smallcircle.filled.circle", children: TaskPriority.editable.map { size in
                action(size.label, mark(row.priority == size.rawValue)) { send($0.sizeIntent(size.rawValue)) }
            }),
            action("Add subtask…", "plus", perform: addSubtask),
        ]
        if canChange(row) {
            let ticked = selected.contains(row.id)
            items += [
                action(ticked ? "Deselect" : "Select", "checkmark.square", requiresLeaf: true) { fresh in
                    if ticked { selected.remove(fresh.id) } else { selected.insert(fresh.id) }
                },
                action("Archive…", "archivebox", requiresLeaf: true) { archive([$0.id]) },
            ]
        }
        return items
    }

    private func send(_ intent: WriteIntent?) { if let intent { model.submit(intent, in: workspace) } }

    // MARK: Bulk changes

    private var bulkBar: some View {
        AmbBulkBar(count: selected.count, identifier: "tasks.bulk", clear: { selected.removeAll() }) {
            AmbBulkBarMenu(title: "Status", symbol: "circle.dashed", identifier: "tasks.bulk.status") {
                ForEach(TaskState.board, id: \.self) { state in
                    Button(state.label) { bulk { row in row.state == state.rawValue ? nil : WriteIntent(kind: .taskState, targetId: row.id, payload: ["state": state.rawValue]) } }
                }
            }
            AmbBulkBarMenu(title: "Assignee", symbol: "person", identifier: "tasks.bulk.assignee") {
                Button("Unassigned") { bulk { $0.assignIntent(nil) } }
                Divider()
                Button("Find assignee…") { bulkAssign = true }
            }
            AmbBulkBarMenu(title: "Size", symbol: "smallcircle.filled.circle", identifier: "tasks.bulk.size") {
                ForEach(TaskPriority.editable, id: \.self) { size in Button(size.label) { bulk { $0.sizeIntent(size.rawValue) } } }
            }
            AmbBulkBarMenu(title: "Board actions", symbol: "rectangle.split.3x1", identifier: "tasks.actions") {
                ForEach([TaskBoardAction.done, .blocked, .ready, .today], id: \.self) { action in
                    Button(action.label) { boardAction(action) }
                        .disabled(!canWrite || (action == .ready && defaultAgent == nil))
                        .accessibilityIdentifier("tasks.bulk.\(action.rawValue)")
                }
                Divider()
                Button("Default agent on this device…") { agentSearch = true }
                if defaultAgent == nil { Text("Choose a default agent to mark tasks ready.") }
            }
            AmbBulkBarButton(title: "Archive", symbol: "archivebox", identifier: "tasks.bulk.archive") { archive(selected) }
        }
        .disabled(busy)
    }
}

/// The table's toolbar controls: search, sort and group (the last two remembered per workspace).
struct MacTaskListControls: View {
    @Binding var search: String
    @Binding var sort: MacTaskSort
    @Binding var grouping: MacTaskGrouping

    var body: some View {
        HStack(spacing: Amb.Space.md) {
            AmbTableSearchField(prompt: "Search tasks", text: $search, identifier: "tasks.search")
            AmbTableToolbarMenu(symbol: "arrow.up.arrow.down", title: "Sort", values: MacTaskSort.allCases, label: \.label, selection: $sort, identifier: "tasks.sort")
            AmbTableToolbarMenu(symbol: "rectangle.grid.1x2", title: "Group", values: MacTaskGrouping.allCases, label: \.label, selection: $grouping, identifier: "tasks.group")
        }
    }
}

/// A task's status as a ring in its status colour: open for not started, half for under way, full when finished.
struct TaskStatusRing: View {
    let state: TaskState
    var size: CGFloat = 12

    var body: some View {
        let color = Amb.taskStatus(state.rawValue)
        ZStack {
            if state == .backlog { Circle().strokeBorder(color, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])) }
            else { Circle().strokeBorder(color, lineWidth: 1.75) }
            switch state {
            case .inProgress, .review: HalfDisc().fill(color).padding(3)
            case .done, .archive, .archived: Circle().fill(color)
            default: EmptyView()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct HalfDisc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: min(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// The size dot alone, scaled to the size; Rock uses the warning colour (not an orange brand tint).
struct TaskSizeDot: View {
    let priority: String
    var body: some View {
        let value = TaskPriority(rawValue: priority)
        let urgent = value == .rock || value == .urgent || value == .high
        Circle().frame(width: Self.diameter(value), height: Self.diameter(value)).frame(width: 10)
            .foregroundStyle(urgent ? Amb.warning : Amb.mutedForeground)
            .accessibilityHidden(true)
    }

    static func diameter(_ value: TaskPriority?) -> CGFloat {
        switch value {
        case .rock, .urgent, .high: 9
        case .pebble, .normal: 6
        default: 4
        }
    }
}

/// A task's size as a dot and a word (Rock, Pebble, Sand).
struct TaskSizeLabel: View {
    let priority: String
    var body: some View {
        let value = TaskPriority(rawValue: priority)
        let urgent = value == .rock || value == .urgent || value == .high
        HStack(spacing: 6) {
            TaskSizeDot(priority: priority)
            Text(value?.label ?? priority.capitalized).lineLimit(1)
        }
        .foregroundStyle(urgent ? Amb.warning : Amb.secondaryForeground)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Size: \(value?.label ?? priority)")
    }
}
#endif

extension TaskRow {
    /// A version-checked size change (wire field `priority`), nil when unchanged.
    func sizeIntent(_ size: String) -> WriteIntent? {
        guard priority != size else { return nil }
        let payload: [String: any Sendable] = ["base_row_version": task.rowVersion,
            "base": ["title": task.title, "description": task.description ?? "", "priority": task.priority],
            "patch": ["priority": size]]
        return WriteIntent(kind: .taskPatch, targetId: id, payload: payload)
    }

    /// A version-checked assignment, nil when unchanged.
    func assignIntent(_ npub: String?) -> WriteIntent? {
        guard assignee != npub else { return nil }
        return WriteIntent(kind: .taskAssign, targetId: id, payload: ["assigned_to_npub": npub ?? "", "base_row_version": task.rowVersion,
                                                                      "base_assigned_to_npub": task.assignedToNpub ?? ""])
    }
}
