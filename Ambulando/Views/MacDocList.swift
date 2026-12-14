import AmbulandoCore
import SwiftUI

#if os(macOS)
/// Docs as a table, the same as Tasks and Files: search, type, sort and group in the toolbar; a labels row; optional group
/// rows (by channel or by when it changed); one-line artefacts with their type icon, title (and any unsaved edits),
/// Type, Channel, Updated and •••. The list is the same mixed list as before: documents and whiteboard/HTML artefacts,
/// each opening its own native screen. There are no bulk or archive actions: Docs and Files have no existing archive
/// write, so none is offered. Pin and Copy reference sit in the ••• and right-click menus.
struct MacDocList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.pushRoute) private var pushRoute
    let workspace: WorkspaceRecord
    let snapshot: DocsSnapshot
    let search: String
    let type: ArtefactType?
    let sort: MacDocSort
    let grouping: MacDocGrouping
    @Binding var sortBinding: MacDocSort
    @AppStorage("docs.list.collapsed.v1") private var collapsedList = ""
    @State private var rename: ArtefactRename?
    @State private var width: CGFloat = 0

    private var showsChannel: Bool { model.context.channelId == nil }
    /// Titles sit past a group's name; with no groups, just clear of the gutter.
    private var titleIndent: CGFloat { grouping == .none ? Amb.Space.lg : 24 }

    private enum Column: Hashable { case type, channel, updated }
    private var columns: Set<Column> {
        var all: [(Column, CGFloat)] = [(.type, Amb.ListLayout.kindColumn)]
        if showsChannel { all.append((.channel, Amb.ListLayout.placeColumn)) }
        all.append((.updated, Amb.ListLayout.timeColumn))
        return AmbTable.fitting(all, dropOrder: [.channel, .type, .updated], width: width, titleIndent: max(titleIndent - 16, 0))
    }

    private var groups: [MacDocGroup] { MacDocTable.groups(snapshot, query: search, type: type, sort: sort, grouping: grouping) }

    var body: some View {
        let groups = groups
        VStack(spacing: 0) {
            columnLabels
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(snapshot.creating) { item in
                        HStack(spacing: Amb.ListLayout.rowGap) {
                            Text(item.string("title") ?? item.string("display_name") ?? "Artefact").font(.amb(.body)).lineLimit(1)
                            Spacer(minLength: 0)
                            WriteStatusLine(item: item, label: "New artefact")
                        }
                        .padding(.leading, AmbTable.gutter).padding(.trailing, Amb.ListLayout.trailing)
                        .frame(minHeight: Amb.ListLayout.rowHeight)
                        .modifier(AmbTableRule())
                    }
                    ForEach(groups) { group in
                        if grouping != .none {
                            AmbTableGroupRow(id: group.id, title: group.title, count: group.rows.count, closed: collapsed.contains(key(group)),
                                             toggle: { toggle(group) }) {
                                switch grouping {
                                case .channel: Text("#").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
                                case .updated: Image(systemName: "clock").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                                case .none: EmptyView()
                                }
                            }
                        }
                        if grouping == .none || !collapsed.contains(key(group)) {
                            ForEach(group.rows) { row in rowView(row).modifier(AmbTableRule()) }
                        }
                    }
                    if groups.isEmpty, !search.isEmpty {
                        Text("No artefacts match “\(search)”.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                }
                .padding(.bottom, Amb.Space.xl)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .clipped()
        .sheet(item: $rename) { target in
            MacRenameArtefact(workspace: workspace, target: target)
        }
    }

    // MARK: Columns

    private var columnLabels: some View {
        HStack(spacing: Amb.ListLayout.rowGap) {
            HStack(spacing: 0) {
                Color.clear.frame(width: titleIndent, height: 1)
                sortLabel("Title", .title)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if columns.contains(.type) { Text("Type").frame(width: Amb.ListLayout.kindColumn, alignment: .leading) }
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

    private func sortLabel(_ title: String, _ value: MacDocSort) -> some View {
        Button { sortBinding = value } label: {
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
        .accessibilityIdentifier("docs.sort.\(value.rawValue)")
    }

    private var collapsed: Set<String> { Set(collapsedList.split(separator: ",").map(String.init)) }
    private func key(_ group: MacDocGroup) -> String { "\(grouping.rawValue):\(group.id)" }
    private func toggle(_ group: MacDocGroup) {
        var set = collapsed
        if set.contains(key(group)) { set.remove(key(group)) } else { set.insert(key(group)) }
        collapsedList = set.sorted().joined(separator: ",")
    }

    // MARK: Rows

    private func rowView(_ row: MacDocRow) -> some View {
        HStack(spacing: Amb.ListLayout.rowGap) {
            WorkRecordLink(route: row.route(workspace.id)) {
                HStack(spacing: Amb.ListLayout.rowGap) {
                    title(row).frame(maxWidth: .infinity, alignment: .leading)
                    if columns.contains(.type) { Text(row.kind.singular).lineLimit(1).frame(width: Amb.ListLayout.kindColumn, alignment: .leading) }
                    if columns.contains(.channel) {
                        Text(snapshot.choice.channelName(row.channelId).map { "#\($0)" } ?? "")
                            .lineLimit(1).frame(width: Amb.ListLayout.placeColumn, alignment: .leading)
                    }
                    if columns.contains(.updated) {
                        HStack(spacing: 0) { Spacer(minLength: 0); Text(TableTime.label(row.updatedAt)).lineLimit(1) }.frame(width: Amb.ListLayout.timeColumn)
                    }
                }
                .font(.amb(.footnote)).foregroundStyle(Amb.secondaryForeground)
            }
            .accessibilityIdentifier(row.identifier)
            NativeMessageActions(items: actions(row), identifier: "doc.actions.\(row.title)", label: "Artefact actions", help: "More actions")
                .frame(width: Amb.ListLayout.actionColumn, height: 24)
        }
        .padding(.leading, AmbTable.gutter + titleIndent - 16).padding(.trailing, Amb.ListLayout.trailing)
        .frame(minHeight: Amb.ListLayout.rowHeight)
        .contextMenu { AmbTableMenuItems(items: actions(row)) }
    }

    private func title(_ row: MacDocRow) -> some View {
        HStack(spacing: Amb.Space.sm) {
            Image(systemName: row.kind.icon).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).frame(width: 18).accessibilityHidden(true)
            Text(row.title).font(.amb(.body)).foregroundStyle(Amb.foreground).lineLimit(1)
            if case .document(let doc) = row, snapshot.drafts.contains(doc.id) {
                Text("Unsaved edits").font(.amb(.caption).weight(.medium)).foregroundStyle(Amb.warning)
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .background(Amb.warningBackground, in: Capsule())
                    .fixedSize()
            }
        }
    }

    /// One artefact's ••• and right-click menu: what can be done without opening it.
    private func actions(_ row: MacDocRow) -> [NativeMessageAction] {
        let pinType: PinRecord.ResourceType = row.kind == .document ? .document : .file
        let pinned = model.pins.value.isPinned(pinType, row.id)
        var items = [
            NativeMessageAction("Open", "arrow.up.right.square") { pushRoute(row.route(workspace.id)) },
            NativeMessageAction("Copy reference", "link") { Pasteboard.copy(row.reference) },
            NativeMessageAction(pinned ? "Unpin" : "Pin", pinned ? "pin.slash" : "pin") {
                model.setPinned(!pinned, type: pinType, id: row.id, in: workspace)
            },
        ]
        let target: ArtefactRename = switch row {
        case .document(let doc): .document(doc)
        case .file(let file, _): .file(file)
        }
        if model.isUnlocked && target.editable(core: model.isFreshWorkspace) {
            items.insert(NativeMessageAction("Rename", "pencil") { rename = target }, at: 1)
        }
        return items
    }
}

private struct MacRenameArtefact: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let target: ArtefactRename
    @State private var title: String
    @State private var saving = false
    @State private var failure: String?

    init(workspace: WorkspaceRecord, target: ArtefactRename) {
        self.workspace = workspace
        self.target = target
        _title = State(initialValue: target.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename artefact").font(.headline)
            TextField("Title", text: $title).disabled(saving)
            if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save") {
                    saving = true
                    Task { await save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || target.changedTitle(title) == nil)
            }
        }
        .padding(20).frame(width: 400).interactiveDismissDisabled(saving)
    }

    private func save() async {
        defer { saving = false }
        guard model.selectedWorkspaceId == workspace.id, model.isUnlocked,
              let sync = model.sync, let connection = model.connection else {
            failure = "Unlock and reopen this workspace to rename."
            return
        }
        failure = nil
        do {
            try await sync.renameArtefact(connection, workspace, target: target, title: title)
            dismiss()
        } catch {
            let conflict: Bool = switch error {
            case TowerError.http(409, _, _): true
            case let e as FreshCoreError: e.status == 409
            default: false
            }
            failure = conflict ? "This item changed or is being edited. Cancel and reopen Rename after refreshing." :
                "Couldn’t confirm the rename. " + error.localizedDescription
        }
    }
}

/// A document or a whiteboard/HTML artefact, as one row.
enum MacDocRow: Identifiable {
    case document(DocRecord)
    case file(FileRecord, ArtefactType)

    var id: String { switch self { case .document(let d): d.id; case .file(let f, _): f.id } }
    var rowId: String { switch self { case .document(let d): "doc:" + d.id; case .file(let f, _): "file:" + f.id } }
    var title: String { switch self { case .document(let d): d.title; case .file(let f, _): f.displayName } }
    var updatedAt: String { switch self { case .document(let d): d.updatedAt; case .file(let f, _): f.updatedAt } }
    var channelId: String { switch self { case .document(let d): d.channelId; case .file(let f, _): f.channelId } }
    var kind: ArtefactType { switch self { case .document: .document; case .file(_, let t): t } }
    /// The identifiers the previous list used (UI checks and tests rely on them).
    var identifier: String { switch self { case .document(let d): "doc.\(d.title)"; case .file(let f, _): "artefact.\(f.id)" } }
    func route(_ workspaceId: String) -> WorkRoute {
        switch self {
        case .document(let d): .doc(workspaceId: workspaceId, docId: d.id)
        case .file(let f, _): .file(workspaceId: workspaceId, fileId: f.id)
        }
    }
    var reference: String {
        switch self {
        case .document(let d): DocumentActionText.reference(title: d.title, docId: d.id)
        case .file(let f, _): FileKind.reference(f)
        }
    }
}

extension ArtefactType {
    /// "Document", "Whiteboard", "HTML".
    var singular: String { switch self { case .document: "Document"; case .whiteboard: "Whiteboard"; case .html: "HTML" } }
}

struct MacDocGroup: Identifiable {
    let id: String
    let title: String
    let rows: [MacDocRow]
}

enum MacDocSort: String, CaseIterable {
    case updated, title
    var label: String { self == .updated ? "Updated" : "Title" }
}

enum MacDocGrouping: String, CaseIterable {
    case none, channel, updated
    var label: String { rawValue.capitalized }
}

/// Search, type filter, sort and grouping as pure functions of the loaded documents and artefact files.
enum MacDocTable {
    static func rows(_ snapshot: DocsSnapshot, query: String, type: ArtefactType?) -> [MacDocRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [MacDocRow] = []
        if type == nil || type == .document {
            out += snapshot.docs.filter { q.isEmpty || $0.title.localizedCaseInsensitiveContains(q) }.map(MacDocRow.document)
        }
        for file in snapshot.files {
            guard let kind = snapshot.fileTypes[file.id], type == nil || kind == type,
                  q.isEmpty || file.displayName.localizedCaseInsensitiveContains(q) else { continue }
            out.append(.file(file, kind))
        }
        return out
    }

    static func sorted(_ rows: [MacDocRow], by sort: MacDocSort) -> [MacDocRow] {
        rows.sorted {
            switch sort {
            case .updated: $0.updatedAt == $1.updatedAt ? $0.rowId < $1.rowId : $0.updatedAt > $1.updatedAt
            case .title: $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }

    static func groups(_ snapshot: DocsSnapshot, query: String, type: ArtefactType?, sort: MacDocSort, grouping: MacDocGrouping,
                       now: Date = Date(), calendar: Calendar = .current) -> [MacDocGroup] {
        let rows = sorted(rows(snapshot, query: query, type: type), by: sort)
        guard !rows.isEmpty else { return [] }
        switch grouping {
        case .none:
            return [MacDocGroup(id: "all", title: "All", rows: rows)]
        case .channel:
            let byChannel = Dictionary(grouping: rows, by: \.channelId)
            return byChannel.keys.sorted { (snapshot.choice.channelName($0) ?? "") < (snapshot.choice.channelName($1) ?? "") }.map { id in
                MacDocGroup(id: id, title: snapshot.choice.channelName(id).map { "#\($0)" } ?? "Channel", rows: byChannel[id] ?? [])
            }
        case .updated:
            func bucket(_ row: MacDocRow) -> Int {
                guard let date = ChatTime.date(row.updatedAt) else { return 2 }
                if calendar.isDate(date, inSameDayAs: now) { return 0 }
                return now.timeIntervalSince(date) < 7 * 86_400 ? 1 : 2
            }
            let byBucket = Dictionary(grouping: rows, by: bucket)
            return [(0, "Today"), (1, "This week"), (2, "Earlier")].compactMap { index, title in
                guard let rows = byBucket[index], !rows.isEmpty else { return nil }
                return MacDocGroup(id: "\(index)", title: title, rows: rows)
            }
        }
    }
}

/// The Docs toolbar: search, type, sort and group.
struct MacDocListControls: View {
    @Binding var search: String
    @Binding var type: ArtefactType?
    @Binding var sort: MacDocSort
    @Binding var grouping: MacDocGrouping

    var body: some View {
        HStack(spacing: Amb.Space.md) {
            AmbTableSearchField(prompt: "Search artefacts", text: $search, identifier: "docs.search")
            AmbTableToolbarMenu(symbol: "line.3.horizontal.decrease", title: "Type", values: [nil] + ArtefactType.allCases.map(Optional.some),
                                label: { $0?.label ?? "All" }, selection: $type, identifier: "artefacts.type")
            AmbTableToolbarMenu(symbol: "arrow.up.arrow.down", title: "Sort", values: MacDocSort.allCases, label: \.label, selection: $sort, identifier: "docs.sort")
            AmbTableToolbarMenu(symbol: "rectangle.grid.1x2", title: "Group", values: MacDocGrouping.allCases, label: \.label, selection: $grouping, identifier: "docs.group")
        }
    }
}
#endif
