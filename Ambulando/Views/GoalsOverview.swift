#if os(macOS)
import AmbulandoCore
import SwiftUI
import AppKit

/// The Mac Goals page: every goal as one of Home's goal cards in a grid that uses the window's width, with a plain
/// "New goal" button and the agents' access behind a secondary button. Active goals keep their focus order and can be
/// reordered from a card's menu or by drag, as on Home; Completed and Archived stay separate. Nothing is capped here.
struct GoalsOverview: View {
    @Environment(AppModel.self) private var model
    let goals: GoalsModel
    let workspace: WorkspaceRecord
    let newGoal: () -> Void
    @State private var filter = GoalBoardFilter.all
    @State private var mode = "Focus"
    @State private var hideCompleted = false
    @State private var fullBoardRequest = 0
    @State private var seenPlan = false
    @State private var selected: String?
    @State private var editing: GoalDocument?
    @State private var showArchived = false
    @State private var showAccess = false
    @State private var importing = false
    @State private var message: String?

    private var viewKey: String { "goals.view." + goals.boundary.id }

    private static let columns = [GridItem(.adaptive(minimum: 340, maximum: 620), spacing: 16, alignment: .top)]

    private var matches: [GoalDocument] {
        guard filter != .all else { return goals.goals }
        let graphs = Dictionary(grouping: goals.goals, by: { $0.file.channelId }).compactMapValues(planGraph)
        return goals.goals.filter { filter.matches($0.id, goal: $0.goal, graph: graphs[$0.file.channelId]) }
    }
    private var agents: [GoalsAgent] {
        if case .ready(_, let agents) = goals.space { return agents }
        return []
    }

    var body: some View {
        let results = matches.filter { !hideCompleted || $0.goal.status != .completed }
        let hasPlan = goals.goals.contains { $0.goal.extra[GoalTree.key] != nil }
        VStack(alignment: .leading, spacing: 10) {
            header
            HStack {
                Picker("View", selection: $mode) {
                    ForEach(["Focus", "Cards", "Table", "Split", "Tree"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 410)
                Button("Full board") { filter = .all; mode = "Tree"; fullBoardRequest += 1 }
                    .accessibilityIdentifier("goals.full")
                Toggle("Hide completed", isOn: $hideCompleted)
                    .accessibilityIdentifier("goals.hide")
            }
            .onAppear {
                if let saved = UserDefaults.standard.string(forKey: viewKey) { mode = saved }
            }
            .onChange(of: hasPlan, initial: true) { if hasPlan { seenPlan = true } }
            .onChange(of: mode) {
                if mode == "Focus" { filter = .all }
                UserDefaults.standard.set(mode, forKey: viewKey)
            }
            .onChange(of: filter) { if mode == "Focus", filter != .all { mode = "Table" } }
            ViewThatFits(in: .horizontal) {
                Picker("Filter goals", selection: $filter) {
                    ForEach(GoalBoardFilter.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Picker("Filter goals", selection: $filter) {
                    ForEach(GoalBoardFilter.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.menu)
            }
            if results.isEmpty && (filter != .all || hideCompleted) {
                HStack {
                    Text("No matching goals").foregroundStyle(.secondary)
                    Button("Show all") { filter = .all; hideCompleted = false }
                }
            }
            if let error = goals.error {
                HStack {
                    Notice(tone: .warning, text: error)
                    Button("Retry") { Task { await goals.refresh() } }.disabled(goals.loading)
                }
            }
            if let message { Notice(tone: .warning, text: message).accessibilityIdentifier("goals.message") }
            HStack(spacing: 12) {
                if mode == "Cards" || (mode == "Focus" && !hasPlan && !seenPlan) {
                    cards(results)
                } else {
                    PlanBoard(goals: goals, mode: mode, filter: filter, docs: results, selected: $selected, editing: $editing, hideCompleted: hideCompleted, fullBoardRequest: fullBoardRequest)
                }
                if let editing {
                    Divider()
                    let missing = goals.goal(editing.id) == nil
                    PlanInspector(goals: goals, doc: editing) { self.editing = nil }
                        .frame(width: 320).id(editing.id)
                        .opacity(missing ? 0 : 1).disabled(missing).accessibilityHidden(missing)
                        .overlay {
                            if missing {
                                VStack {
                                    Text("This goal is unavailable.")
                                    Button("Discard draft") { self.editing = nil }
                                }
                            }
                        }
                }
            }
        }
        .padding(18)
        .sheet(isPresented: $importing) {
            GoalPlanImportView(goals: goals, workspaceID: workspace.id,
                               selectedGoalID: mode == "Cards" ? nil : selected,
                               matchingGoals: results, filtered: filter != .all)
        }
        .sheet(isPresented: $showAccess) {
            if let channel = goals.channel { GoalsAccessSheet(goals: goals, channel: channel, agents: agents) }
        }
    }

    private func cards(_ results: [GoalDocument]) -> some View {
        let active = GoalFocus.order(results.filter { $0.goal.status == .active })
        let completed = results.filter { $0.goal.status == .completed }
        let archived = results.filter { $0.goal.status == .archived }
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if goals.goals.isEmpty && goals.unreadable.isEmpty { empty }
                if !active.isEmpty {
                    section("Active", count: active.count) { grid(active, reorder: filter == .all) }
                }
                if !completed.isEmpty {
                    section("Completed", count: completed.count) { grid(completed, reorder: false) }
                }
                if !archived.isEmpty {
                    DisclosureGroup(isExpanded: $showArchived) {
                        grid(archived, reorder: false).padding(.top, 12)
                    } label: {
                        Text("Archived (\(archived.count))").font(.amb(.headline)).foregroundStyle(Amb.itemHeading)
                    }
                    .accessibilityIdentifier("goals.archived")
                }
                if !goals.unreadable.isEmpty { unreadable }
            }
            .frame(maxWidth: 1480, alignment: .leading)
            .padding(.horizontal, 28).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Amb.background)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Goals").font(.amb(.title).weight(.semibold)).foregroundStyle(Amb.itemHeading).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("goals.list")
                if !goals.goals.isEmpty {
                    Text(summary).font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("goals.summary")
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if goals.channel != nil, !agents.isEmpty {
                Button { showAccess = true } label: { Label("Agent access", systemImage: "person.badge.key").labelStyle(.iconOnly) }
                    .help("Agent access: choose which agents can add to and edit your goals")
                    .accessibilityLabel("Agent access")
                    .accessibilityIdentifier("goals.access")
            }
            Button("Import plan…") { importing = true }.disabled(editing != nil)
            Button(action: newGoal) { Label("New goal", systemImage: "plus") }
                .buttonStyle(.borderedProminent).keyboardShortcut("n", modifiers: .command)
                .fixedSize()
                .accessibilityIdentifier("goals.new")
        }
    }

    private var summary: String {
        let active = goals.goals.filter { $0.goal.status == .active }
        let completed = goals.goals.filter { $0.goal.status == .completed }
        let archived = goals.goals.filter { $0.goal.status == .archived }
        var parts = ["\(active.count) active"]
        if !completed.isEmpty { parts.append("\(completed.count) completed") }
        if !archived.isEmpty { parts.append("\(archived.count) archived") }
        return parts.joined(separator: " · ")
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No goals yet", systemImage: "target")
                .accessibilityIdentifier("goals.empty")
        } description: {
            Text("A goal has a name, a few checkpoints and the chats, tasks and documents that move it forward.")
        } actions: {
            Button("New goal", action: newGoal).buttonStyle(.borderedProminent).accessibilityIdentifier("goals.empty.new")
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    private func section<Content: View>(_ title: String, count: Int, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(title) (\(count))").font(.amb(.headline)).foregroundStyle(Amb.itemHeading).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func grid(_ docs: [GoalDocument], reorder: Bool) -> some View {
        let graphs = Dictionary(grouping: goals.goals, by: { $0.file.channelId }).compactMapValues(planGraph)
        return LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 16) {
            ForEach(Array(docs.enumerated()), id: \.element.id) { index, doc in
                let card = HomeGoalCard(doc: doc, index: reorder ? index : 0, count: reorder ? docs.count : 1, busy: goals.moving,
                                        uniform: true, identifier: "goals.card",
                                        open: { model.push(.goal(workspaceId: doc.file.workspaceId, fileId: doc.id), in: model.mode) },
                                        move: { move(doc.id, to: $0) })
                VStack(alignment: .leading) {
                    HStack {
                        PlanStatus(doc: doc, graph: graphs[doc.file.channelId])
                        Spacer()
                        Button("Tree") { selected = doc.id; mode = "Tree" }
                            .accessibilityIdentifier("goals.tree")
                        GoalActions(goals: goals, doc: doc)
                        Button("Edit plan") { selected = doc.id; editing = doc }
                            .disabled(doc.storage != .relational || doc.goal.status == .archived)
                    }
                    if reorder {
                        card.draggable(doc.id)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first, id != doc.id, docs.contains(where: { $0.id == id }) else { return false }
                            move(id, to: index)
                            return true
                        }
                    } else { card }
                }
            }
        }
    }

    private var unreadable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Could not be opened").font(.amb(.headline)).foregroundStyle(Amb.itemHeading)
            ForEach(goals.unreadable) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.amb(.body))
                    Text(item.reason).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
            }
        }
    }

    private func move(_ id: String, to index: Int) {
        Task { message = await goals.move(id, toIndex: index) }
    }
}

/// The agents' access to the owner's goals, moved off the main page. The same switches as before; each saves at once.
private struct GoalsAccessSheet: View {
    let goals: GoalsModel
    let channel: ChannelRecord
    let agents: [GoalsAgent]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent access").font(.amb(.title3).weight(.semibold)).foregroundStyle(Amb.itemHeading)
                    .accessibilityIdentifier("goals.access.sheet")
                Text("Choose which of your agents can add to and edit your goals. Changes save immediately.")
                    .font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    GoalsAgentAccess(goals: goals, channel: channel, agents: agents)
                }
                .padding(.horizontal, 24).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("goals.access.done")
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 480).frame(minHeight: 280, maxHeight: 560)
        .background(Amb.background)
    }
}
#endif

#if os(macOS)
private func planGraph(_ docs: [GoalDocument]) -> GoalGraph? {
    try? GoalGraph(Dictionary(uniqueKeysWithValues: docs.filter { (try? GoalTree($0.goal)) != nil }.map { ($0.id, $0.goal) }))
}

private extension GoalTree.Phase {
    var tint: Color {
        switch self {
        case .waiting: .white
        case .blocked: .red
        case .underway: .orange
        case .done: .green
        }
    }
}

private struct PlanStatus: View {
    let doc: GoalDocument
    let graph: GoalGraph?
    var body: some View {
        if doc.goal.status == .archived {
            Label("Archived", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary)
        } else if let tree = graph?.nodes[doc.id] {
            Circle().fill(tree.phase.tint).overlay(Circle().stroke(.gray)).frame(width: 10, height: 10)
            Text(String(describing: tree.phase).capitalized).font(.caption)
            if graph?.ready(doc.id) == true {
                Text("Ready").font(.caption.bold()).foregroundStyle(.blue)
            }
        }
    }
}

struct PlanBoard: View {
    @Environment(AppModel.self) private var model
    @State private var links: LinkSelection?
    @State private var menuDoc: GoalDocument?
    @State private var removal: GoalDocument?

    private func open(_ doc: GoalDocument) {
        selected = doc.id
        model.push(.goal(workspaceId: doc.file.workspaceId, fileId: doc.id), in: model.mode)
    }

    let goals: GoalsModel
    let mode: String
    let filter: GoalBoardFilter
    let docs: [GoalDocument]
    @State private var compact = true
    @Binding var selected: String?
    @Binding var editing: GoalDocument?
    var hideCompleted = false
    var fullBoardRequest = 0
    @State private var maximumMagnification = 3.0
    @State private var magnification = 1.0
    @State private var focusedID: String?
    @State private var pan = CGSize.zero
    @State private var panning = CGSize.zero
    @State private var collapsed = false
    private struct Drag {
        let doc: GoalDocument
        let origin: CGPoint
        var translation: CGSize
    }
    @State private var drag: Drag?
    @State private var message: String?
    @State private var busy = false
    private struct Move {
        let id: String
        let from, to: GoalTree
    }
    @State private var undo = [Move]()
    @State private var redo = [Move]()
    private var context: [GoalDocument] { filter == .ready ? goals.goals.filter { !hideCompleted || $0.goal.status != .completed } : docs }
    private var focus: GoalDocument? { context.first { $0.id == selected } ?? docs.first }

    var body: some View {
        VStack(alignment: .leading) {
            if goals.goals.isEmpty { ContentUnavailableView("No goals", systemImage: "target") }
            if let message { Text(message).foregroundStyle(.red) }
            if mode == "Focus" {
                OutcomeView(goals: goals, hideCompleted: hideCompleted, editing: $editing, open: open)
                    .id(goals.boundary.id)
            } else if mode != "Table", !context.isEmpty {
                controls(focus)
                Text("→ Prerequisite     ⋯ Parent     Blue outline · Deliverable     Scroll or pinch to zoom · Drag space to pan").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if mode != "Tree" && mode != "Focus" { table.frame(maxWidth: mode == "Split" ? 280 : .infinity) }
                if mode != "Table" && mode != "Focus", !context.isEmpty {
                    let channels = Dictionary(grouping: goals.goals, by: { $0.file.channelId }).mapValues {
                        Dictionary(uniqueKeysWithValues: $0.map { ($0.id, $0.goal) })
                    }
                    let layout = GoalBoardLayout(channels: channels, focus: context.contains { $0.id == focusedID } ? focusedID : nil, collapsed: collapsed, compact: compact, visible: Set(context.map(\.id)))
                    board(layout, focus?.id)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $links) { LinkEditor(goals: goals, selection: $0) }
        .sheet(item: $menuDoc) { GoalFormSheet(goals: goals, existing: $0) }
        .sheet(item: $removal) { GoalRemoval(goals: goals, doc: $0) }
        .onChange(of: fullBoardRequest) { focusedID = nil; collapsed = false }
        .onChange(of: filter) { fitAll() }
        .onChange(of: mode) {
            drag = nil
            panning = .zero
            if mode == "Focus" { focusedID = nil; collapsed = false }
        }

    }

    private func select(_ id: String) {
        if focusedID != nil || collapsed { fitAll() }
        selected = id
    }

    private func fitAll() {
        drag = nil
        panning = .zero
        focusedID = nil
        collapsed = false
        magnification = 1
        pan = .zero
    }

    private func controls(_ focus: GoalDocument?) -> some View {
        ScrollView(.horizontal) {
            HStack {
                GoalSearchButton(title: focus?.goal.name ?? "Select a goal", rows: context.goalChoices, choose: select)
                    .frame(maxWidth: 200)
                if let focus { GoalActions(goals: goals, doc: focus) }
                Button("Edit & links") { selected = focus?.id; editing = focus }
                    .disabled(focus?.storage != .relational || focus?.goal.status == .archived)
                Toggle("Compact", isOn: $compact).toggleStyle(.button)
                    .help("Tighten spacing without changing saved positions")
                    .onChange(of: compact) { fitAll() }
                Button("Fit all") { fitAll() }
                Button("Focus selection") { fitAll(); focusedID = focus?.id }.disabled(focus == nil)
                if let focusedID, let pinned = goals.goal(focusedID) {
                    Text("Focused on " + pinned.goal.name).font(.caption)
                }
                Button(collapsed ? "Expand" : "Collapse") {
                    collapsed.toggle()
                    if collapsed, let focus, (try? GoalTree(focus.goal))?.parents.isEmpty == false,
                       focusedID != focus.id { selected = nil }
                    pan = .zero
                    magnification = 1
                }
                Button("−") { magnification = max(0.25, magnification / 1.2) }
                Button("Reset zoom") { magnification = 1; pan = .zero }
                Button("+") { magnification = min(maximumMagnification, magnification * 1.2) }
                Button("Undo") { if let move = undo.last { save(move, direction: -1) } }.disabled(undo.isEmpty || busy)
                Button("Redo") { if let move = redo.last { save(move, direction: 1) } }.disabled(redo.isEmpty || busy)
            }
        }
    }

    private var table: some View {
        let graphs = Dictionary(grouping: goals.goals, by: { $0.file.channelId }).compactMapValues(planGraph)
        return ScrollView {
            LazyVStack {
                ForEach(docs) { doc in
                    HStack {
                        Button {
                            open(doc)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(doc.goal.name).font(.headline)
                                HStack { PlanStatus(doc: doc, graph: graphs[doc.file.channelId]) }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if let date = doc.goal.targetDate { Text(date).font(.caption) }
                        GoalActions(goals: goals, doc: doc)
                        Button("Edit") { selected = doc.id; editing = doc }.disabled(doc.storage != .relational || doc.goal.status == .archived)
                    }.padding(8).background(focus?.id == doc.id ? Color.accentColor.opacity(0.12) : .clear)
                    Divider()
                }
            }
        }
    }

    private func board(_ plan: GoalBoardLayout, _ root: String?) -> some View {
        let matches = Set(docs.map(\.id))
        let visible = context.filter { plan.points[$0.id] != nil }
        return GeometryReader { proxy in
            let fit = plan.fit(proxy.size)
            let zoom = min(3, fit * magnification)
            let x = proxy.size.width / 2 - plan.bounds.midX * zoom + pan.width + panning.width
            let y = proxy.size.height / 2 - plan.bounds.midY * zoom + pan.height + panning.height
            let layout = positions(plan, zoom)
            ZStack(alignment: .topLeading) {
                Color.gray.opacity(0.06)
                Canvas { context, _ in
                    context.translateBy(x: x, y: y)
                    context.scaleBy(x: zoom, y: zoom)
                    for doc in visible {
                        guard let point = layout[doc.id], let graph = plan.graphs[doc.file.channelId],
                              let tree = graph.nodes[doc.id] else { continue }
                        for parent in [true, false] {
                            for source in (parent ? tree.parents : tree.predecessors) {
                                guard graph.nodes[source] != nil, let start = layout[source] else { continue }
                                var edgeContext = context
                                let incident = source == root || doc.id == root
                                if !incident && (!matches.contains(source) || !matches.contains(doc.id)) {
                                    edgeContext.opacity = 0.3
                                }
                                Self.edge(&edgeContext, start, point, parent, incident)
                            }
                        }
                    }
                }.allowsHitTesting(false)
                ZStack(alignment: .topLeading) {
                    ForEach(visible) { doc in
                        if let point = layout[doc.id], let graph = plan.graphs[doc.file.channelId], let tree = graph.nodes[doc.id] {
                            node(doc, tree, graph, root == doc.id)
                                .saturation(matches.contains(doc.id) ? 1 : 0)
                                .opacity(matches.contains(doc.id) ? 1 : 0.38)
                                .position(x: point.x + 88, y: point.y + 49)
                        } else if let point = layout[doc.id] {
                            Text(doc.goal.name + " · Unsupported plan").frame(width: 176, height: 98)
                                .position(x: point.x + 88, y: point.y + 49)
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                .scaleEffect(zoom, anchor: .topLeading)
                .offset(x: x, y: y)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .onChange(of: fit, initial: true) {
                maximumMagnification = 3 / fit
                magnification = min(magnification, maximumMagnification)
            }
            .clipped()
            .contentShape(Rectangle())
            .background {
                BoardInput(zoom: zoom, pan: pan, centers: {
                    layout.mapValues { CGPoint(x: ($0.x + 88) * zoom + x, y: ($0.y + 49) * zoom + y) }
                }) { factor, anchor in
                    drag = nil
                    panning = .zero
                    let zoom = min(3, fit * magnification)
                    let next = min(3, max(fit * 0.25, zoom * factor))
                    let ratio = next / zoom
                    let dx = anchor.x
                    let dy = anchor.y
                    pan = CGSize(width: dx - (dx - pan.width) * ratio,
                                 height: dy - (dy - pan.height) * ratio)
                    magnification = next / fit
                } click: { anchor in
                    let point = CGPoint(x: plan.bounds.midX + (anchor.x - pan.width) / zoom,
                                        y: plan.bounds.midY + (anchor.y - pan.height) / zoom)
                    if let doc = visible.last(where: { row in
                        layout[row.id].map { CGRect(origin: $0, size: CGSize(width: 176, height: 98)).contains(point) } == true
                    }) {
                        open(doc)
                        return
                    }
                    var hits = [GoalBoardLink]()
                    for doc in visible {
                        guard let end = layout[doc.id], let graph = plan.graphs[doc.file.channelId],
                              let tree = graph.nodes[doc.id] else { continue }
                        for parent in [true, false] {
                            for source in (parent ? tree.parents : tree.predecessors).sorted() {
                                guard graph.nodes[source] != nil, let start = layout[source],
                                      Self.edgePath(start, end, parent).strokedPath(StrokeStyle(
                                        lineWidth: 14 / zoom, lineCap: .round, lineJoin: .round)).contains(point)
                                else { continue }
                                hits.append(GoalBoardLink(source: source, target: doc.id, parent: parent))
                            }
                        }
                    }
                    if !hits.isEmpty { links = LinkSelection(hits: hits, baseline: goals.goals) }
                } move: { start, delta, ended in
                    movePointer(start, delta, ended, plan: plan, visible: visible, zoom: zoom)
                }
            }
        }
    }

    // Resolve the press against the unmodified layout, in the same coordinate
    // system used for drawing. Moving across another card cannot retarget a drag.
    private func movePointer(_ start: CGPoint, _ delta: CGSize, _ ended: Bool,
                             plan: GoalBoardLayout, visible: [GoalDocument], zoom: CGFloat) {
        let point = CGPoint(x: plan.bounds.midX + (start.x - pan.width) / zoom,
                            y: plan.bounds.midY + (start.y - pan.height) / zoom)
        let hit = visible.last { doc in
            guard let origin = plan.points[doc.id] else { return false }
            return CGRect(origin: origin, size: CGSize(width: 176, height: 98)).contains(point)
        }
        if drag == nil && hit == nil {
            panning = ended ? .zero : delta
            if ended {
                pan.width += delta.width
                pan.height += delta.height
            }
            return
        }
        if drag == nil, let doc = hit, !busy, doc.storage == .relational, doc.goal.status != .archived,
           let origin = plan.localPoints[doc.id], plan.graphs[doc.file.channelId]?.nodes[doc.id] != nil {
            selected = doc.id
            drag = Drag(doc: doc, origin: origin, translation: delta)
        }
        guard let move = drag, !busy else { return }
        drag?.translation = delta
        guard ended else { return }
        let doc = move.doc
        guard goals.goal(doc.id)?.versionId == doc.versionId, let tree = try? GoalTree(doc.goal) else {
            drag = nil
            message = "This goal changed during the move. Try again."
            return
        }
        var next = tree
        let target = plan.moved(move.origin, by: delta, zoom: zoom)
        next.x = target.x
        next.y = target.y
        save(Move(id: doc.id, from: tree, to: next), direction: 0)
    }

    private func positions(_ plan: GoalBoardLayout, _ zoom: CGFloat) -> [String: CGPoint] {
        var points = plan.points
        if let drag, let point = points[drag.doc.id] {
            points[drag.doc.id] = CGPoint(x: point.x + drag.translation.width / zoom,
                                         y: point.y + drag.translation.height / zoom)
        }
        return points
    }

    private static func edge(_ context: inout GraphicsContext, _ source: CGPoint, _ target: CGPoint, _ parent: Bool, _ incident: Bool) {
        context.stroke(edgePath(source, target, parent), with: .color(parent ? .gray : .accentColor),
                       style: StrokeStyle(lineWidth: incident ? 4 : 2, dash: parent ? [4, 5] : []))
    }

    static func edgePath(_ source: CGPoint, _ target: CGPoint, _ parent: Bool) -> Path {
        let dx = target.x - source.x, dy = target.y - source.y
        let scale = max(abs(dx) / 88, abs(dy) / 49)
        guard scale > 0 else { return Path() }
        let tip = CGPoint(x: target.x + 88 - dx / scale, y: target.y + 49 - dy / scale)
        var path = Path()
        path.move(to: CGPoint(x: source.x + 88, y: source.y + 49))
        if parent {
            // A child can also be a prerequisite. Keep the dashed relation off the arrow.
            path.addQuadCurve(to: tip, control: CGPoint(x: source.x + 88 + dx / 2 - dy / scale * 0.6,
                                                       y: source.y + 49 + dy / 2 + dx / scale * 0.6))
        } else {
            path.addLine(to: tip)
            for angle in [atan2(dy, dx) - 0.5, atan2(dy, dx) + 0.5] {
                path.move(to: tip)
                path.addLine(to: CGPoint(x: tip.x - 10 * cos(angle), y: tip.y - 10 * sin(angle)))
            }
        }
        return path
    }

    private func node(_ doc: GoalDocument, _ tree: GoalTree, _ graph: GoalGraph, _ focused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(doc.goal.name).font(.headline).lineLimit(2)
            HStack { PlanStatus(doc: doc, graph: graph) }
            Text(tree.phase == .blocked ? tree.blocker : doc.goal.targetDate ?? "").font(.caption).lineLimit(1)
        }.padding(8).frame(width: 176, height: 98, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(tree.deliverable ? .blue : .gray, lineWidth: focused ? 4 : 1))
        .overlay(alignment: .topTrailing) {
            if focused {
                Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor).background(.background, in: Circle())
                    .offset(x: 5, y: -5).accessibilityLabel("Selected")
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(doc) }
        .accessibilityAction(named: "Edit goal") { if doc.goal.status != .archived { menuDoc = doc } }
        .accessibilityAction(named: "Delete goal") { removal = doc }
        .contextMenu {
            Button("Open goal") { open(doc) }
            Button("Edit goal…") { menuDoc = doc }.disabled(doc.goal.status == .archived)
            Button("Edit plan") { selected = doc.id; editing = doc }.disabled(doc.storage != .relational || doc.goal.status == .archived)
            Button("Delete goal…", role: .destructive) { removal = doc }
        }
    }

    private func save(_ move: Move, direction: Int) {
        guard !busy, let doc = goals.goal(move.id), doc.goal.status != .archived, (try? GoalTree(doc.goal)) == (direction < 0 ? move.to : move.from) else {
            drag = nil
            message = "The position changed elsewhere. Move the goal again."
            return
        }
        busy = true
        Task {
            defer { busy = false; drag = nil }
            do {
                let goal = try (direction < 0 ? move.from : move.to).applying(to: doc.goal)
                try await goals.saveTree([doc.id: goal], baseline: [doc], channel: doc.file.channelId)
                if direction < 0 { redo.append(undo.removeLast()) }
                else if direction > 0 { undo.append(redo.removeLast()) }
                else { undo.append(move); redo.removeAll() }
                message = nil
            } catch { message = GoalsModel.message(error); await goals.refresh() }
        }
    }
}

/// Listen before SwiftUI routes wheel events to a surrounding scroll view.
/// The background view never takes mouse hits away from cards or the pan gesture.
private struct BoardInput: NSViewRepresentable {
    let zoom: CGFloat
    let pan: CGSize
    let centers: () -> [String: CGPoint]
    let adjust: (CGFloat, CGPoint) -> Void
    let click: (CGPoint) -> Void
    let move: (CGPoint, CGSize, Bool) -> Void

    func makeNSView(context: Context) -> GoalBoardEventView { GoalBoardEventView() }
    func updateNSView(_ view: GoalBoardEventView, context: Context) {
        #if DEBUG
        view.centers = centers
        #endif
        view.zoom = zoom
        view.pan = pan
        view.adjust = adjust
        view.click = click
        view.move = move
    }

    static func dismantleNSView(_ view: GoalBoardEventView, coordinator: ()) { view.stop() }
}

final class GoalBoardEventView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #if DEBUG
    var centers: (() -> [String: CGPoint])?
    #endif
    var zoom: CGFloat = 1
    var pan = CGSize.zero
    var adjust: ((CGFloat, CGPoint) -> Void)?
    var click: ((CGPoint) -> Void)?
    var move: ((CGPoint, CGSize, Bool) -> Void)?
    private var press: CGPoint?
    private var dragging = false
    private var monitor: Any?
    private var pinching = false

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        press = nil
        pinching = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.attachedSheet == nil, !self.isHiddenOrHasHiddenAncestor else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            if event.type == .magnify && (event.phase == .ended || event.phase == .cancelled) {
                self.pinching = false
            }
            let anchor = CGPoint(x: point.x - self.bounds.midX, y: point.y - self.bounds.midY)
            if event.type == .leftMouseDragged || event.type == .leftMouseUp {
                guard let start = self.press else { return event }
                let delta = CGSize(width: anchor.x - start.x, height: anchor.y - start.y)
                let ended = event.type == .leftMouseUp
                if ended { self.press = nil }
                if !ended && hypot(delta.width, delta.height) >= 8 { self.dragging = true }
                if self.dragging { self.move?(start, delta, ended) }
                else if ended && hypot(delta.width, delta.height) < 8 && self.visibleRect.contains(point) {
                    self.click?(start)
                }
                return nil
            }
            if event.type == .leftMouseDown {
                self.dragging = false
                self.press = self.visibleRect.contains(point) && !self.pinching &&
                    !event.modifierFlags.contains(.control) ? anchor : nil
                // The board owns this sequence. Letting AppKit also track the
                // down event can intercept the corresponding drag or click.
                return self.press == nil ? event : nil
            }
            guard self.visibleRect.contains(point) || (self.press != nil && event.type == .magnify) else { return event }
            switch event.type {
            case .magnify:
                self.press = nil
                self.pinching = event.phase == .began || event.phase == .changed
                self.adjust?(max(0.1, 1 + event.magnification), anchor)
            case .scrollWheel:
                guard event.scrollingDeltaY != 0 else { return event }
                if self.press != nil {
                    if !self.dragging { self.press = nil }
                    return nil
                }
                let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.009 : 0.16)
                self.adjust?(exp(max(-0.6, min(0.6, delta))), anchor)
            default: return event
            }
            return nil
        }
    }
}

struct GoalChoice: Identifiable {
    let id, label: String
}

extension Array where Element == GoalDocument {
    var goalChoices: [GoalChoice] {
        let names = Dictionary(grouping: self, by: { $0.goal.name.lowercased() })
        let byID = Dictionary(grouping: self, by: \.id)
        var after = [String: String]()
        for doc in self {
            for id in (try? GoalTree(doc.goal))?.predecessors ?? [] { after[id] = doc.goal.name }
        }
        return map { row in
            let name = row.goal.name
            guard names[name.lowercased()]?.count != 1 else { return GoalChoice(id: row.id, label: name) }
            let before = (try? GoalTree(row.goal))?.predecessors.sorted().first.flatMap { byID[$0]?.first?.goal.name }
            let context = [before, name, after[row.id]].compactMap { $0 }.joined(separator: " → ")
            return GoalChoice(id: row.id, label: context + " · " + row.id.prefix(8))
        }
    }
}

struct GoalSearchButton: View {
    let title: String
    let rows: [GoalChoice]
    var icon = "magnifyingglass"
    let choose: (String) -> Void
    @State private var showing = false
    @State private var query = ""
    @FocusState private var focused: Bool

    static func matches(_ rows: [GoalChoice], _ term: String) -> [GoalChoice] {
        guard !term.isEmpty else { return rows }
        let hits = rows.filter { $0.label.localizedCaseInsensitiveContains(term) }
        let prefix = term.lowercased()
        return hits.filter { $0.label.lowercased().hasPrefix(prefix) } +
            hits.filter { !$0.label.lowercased().hasPrefix(prefix) }
    }

    var body: some View {
        Button { query = ""; showing = true } label: {
            Label(title, systemImage: icon).lineLimit(1)
        }.popover(isPresented: $showing) {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let results = Self.matches(rows, term)
            VStack(alignment: .leading, spacing: 10) {
                TextField("Search goals", text: $query).focused($focused).textFieldStyle(.roundedBorder)
                if results.isEmpty { Text("No matching goals").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { row in
                            Button {
                                showing = false
                                choose(row.id)
                            } label: {
                                Text(row.label).multilineTextAlignment(.leading).padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }
                }.frame(maxHeight: 270)
                Button("Cancel") { showing = false }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 350).onAppear { focused = true }
        }
    }
}

private struct LinkSelection: Identifiable {
    let id = UUID()
    let hits: [GoalBoardLink]
    let baseline: [GoalDocument]
}

private struct LinkEditor: View {
    let goals: GoalsModel
    let selection: LinkSelection
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: GoalBoardLink?
    @State private var source = ""
    @State private var target = ""
    @State private var error: String?
    @State private var busy = false

    private func select(_ link: GoalBoardLink) {
        chosen = link
        source = link.source
        target = link.target
        error = nil
    }

    var body: some View {
        let labels = selection.baseline.goalChoices
        let names = Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0.label) })
        VStack(alignment: .leading, spacing: 16) {
            if let link = chosen, let channel = selection.baseline.first(where: { $0.id == link.target })?.file.channelId {
                fields(link, channel, labels, names)
            } else {
                chooser(names)
            }
            if let error { Text(error).foregroundStyle(.red) }
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(24).frame(width: 480).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { if selection.hits.count == 1 { select(selection.hits[0]) } }
    }

    private func summary(_ link: GoalBoardLink, _ names: [String: String]) -> String {
        let from = names[link.source] ?? ""
        let to = names[link.target] ?? ""
        return from + " → " + to
    }

    @ViewBuilder private func fields(_ link: GoalBoardLink, _ channel: String, _ labels: [GoalChoice], _ names: [String: String]) -> some View {
        let baseline = selection.baseline.filter { $0.file.channelId == channel }
        let choices = candidates(link, baseline, labels)
        let next = GoalBoardLink(source: source, target: target, parent: link.parent)
        Text(link.parent ? "Edit parent link" : "Edit prerequisite").font(.title2)
        Text(summary(link, names))
        Text(link.parent ? "Parent" : "Prerequisite").font(.headline)
        GoalSearchButton(title: names[source] ?? "", rows: choices.sources) { source = $0 }
        Text(link.parent ? "Child" : "Dependent goal").font(.headline)
        GoalSearchButton(title: names[target] ?? "", rows: choices.targets) { target = $0 }
        HStack {
            Button("Remove link", role: .destructive) { save(link, nil, baseline, channel) }
                .accessibilityIdentifier("goals.link.remove")
            Spacer()
            Button("Save") { save(link, next, baseline, channel) }.disabled(next == link)
        }
    }

    @ViewBuilder private func chooser(_ names: [String: String]) -> some View {
        Text("Choose a link").font(.title2)
        ScrollView {
            ForEach(selection.hits, id: \.self) { link in
                let kind = link.parent ? "Parent" : "Prerequisite"
                Button(kind + " · " + summary(link, names)) { select(link) }
                    .accessibilityIdentifier("goals.link.choice")
            }
        }.frame(maxHeight: 280)
    }

    // Remove the original edge before testing replacement endpoints.
    // Descendants cannot be prerequisites, ancestors cannot be dependants.
    private func candidates(_ link: GoalBoardLink, _ baseline: [GoalDocument], _ labels: [GoalChoice])
        -> (sources: [GoalChoice], targets: [GoalChoice]) {
        var forward = [String: Set<String>](), reverse = [String: Set<String>]()
        var eligible = Set<String>()
        for row in baseline {
            guard let tree = try? GoalTree(row.goal) else { continue }
            if row.goal.status != .archived && row.storage == .relational { eligible.insert(row.id) }
            for id in link.parent ? tree.parents : tree.predecessors {
                if row.id == link.target && id == link.source { continue }
                forward[id, default: []].insert(row.id)
                reverse[row.id, default: []].insert(id)
            }
        }
        func options(_ root: String, _ adjacency: [String: Set<String>], _ existing: Set<String>?) -> [GoalChoice] {
            var seen = Set<String>(), stack = [root]
            while let id = stack.popLast() {
                if seen.insert(id).inserted { stack.append(contentsOf: adjacency[id] ?? []) }
            }
            let valid = eligible.subtracting(seen).subtracting(existing ?? [])
            return labels.filter { valid.contains($0.id) }
        }
        let done = Set(baseline.filter { $0.goal.status == .completed }.map(\.id))
        let sources = options(target, forward, reverse[target]).filter { link.parent || !done.contains(target) || done.contains($0.id) }
        let targets = options(source, reverse, forward[source]).filter { link.parent || done.contains(source) || !done.contains($0.id) }
        return (sources, targets)
    }

    private func save(_ link: GoalBoardLink, _ next: GoalBoardLink?, _ baseline: [GoalDocument], _ channel: String) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let edits = try link.edits(in: baseline, replacingWith: next)
                try await goals.saveTree(edits, baseline: baseline, channel: channel)
                dismiss()
            } catch { self.error = GoalsModel.message(error) }
        }
    }
}

private struct GoalActions: View {
    let goals: GoalsModel
    let doc: GoalDocument
    @State private var editing: GoalDocument?
    @State private var removing: GoalDocument?

    var body: some View {
        Menu {
            Button("Edit goal…") { editing = doc }.disabled(doc.goal.status == .archived)
            Button("Delete goal…", role: .destructive) { removing = doc }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuIndicator(.hidden).fixedSize().accessibilityLabel("Actions for " + doc.goal.name)
        .sheet(item: $editing) { GoalFormSheet(goals: goals, existing: $0) }
        .sheet(item: $removing) { GoalRemoval(goals: goals, doc: $0) }
    }
}

struct GoalRemoval: View {
    let goals: GoalsModel
    let doc: GoalDocument
    var completed: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var busy = false
    private var blocked: String? {
        do { try doc.validateDeletion(in: goals.goals.filter { $0.file.channelId == doc.file.channelId }); return nil }
        catch { return GoalsModel.message(error) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Delete “\(doc.goal.name)”?").font(.title2)
            Text("This removes the goal and its \(doc.goal.checkpoints.count) checkpoints from Goals. You can’t restore it from Archive. History, other goals and all \(doc.goal.links.count + doc.goal.pinnedRefs.count) linked or pinned items stay intact. Discussions and their outputs remain available. New work from a discussion won’t inherit this deleted goal when its deletion can be verified.")
            if let reason = blocked ?? error { Text(reason).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Delete goal", role: .destructive) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do { try await goals.deleteGoal(doc); dismiss(); completed() }
                        catch { self.error = GoalsModel.message(error) }
                    }
                }.disabled(blocked != nil)
            }
        }.padding(24).frame(width: 420).disabled(busy).interactiveDismissDisabled(busy)
    }
}

private struct OutcomeView: View {
    let goals: GoalsModel
    let hideCompleted: Bool
    @Binding var editing: GoalDocument?
    let open: (GoalDocument) -> Void
    @State private var choice: String?
    @State private var expanded = Set<String>()

    private var preference: String { "goals.outcome." + goals.boundary.id }

    var body: some View {
        let groups = Dictionary(grouping: goals.goals, by: { $0.file.channelId })
        let plans = groups.compactMapValues { docs in
            try? GoalOutcome(Dictionary(uniqueKeysWithValues: docs.compactMap { doc in
                (try? GoalTree(doc.goal)) == nil ? nil : (doc.id, doc.goal)
            }), hideCompleted: hideCompleted)
        }
        let candidates = Set(plans.values.flatMap(\.outputs))
        let outputs = goals.goals.filter { candidates.contains($0.id) }.sorted { a, b in
            let left = plans[a.file.channelId]?.graph.nodes[a.id]
            let right = plans[b.file.channelId]?.graph.nodes[b.id]
            if left?.deliverable != right?.deliverable { return left?.deliverable == true }
            if a.goal.status != b.goal.status { return a.goal.status == .active }
            let x = left?.predecessors.count ?? 0, y = right?.predecessors.count ?? 0
            return x == y ? GoalFocus.precedes(a, b) : x > y
        }
        let saved = choice ?? UserDefaults.standard.string(forKey: preference)
        let current = outputs.first { $0.id == saved } ?? outputs.first
        ScrollView {
            if let current, let plan = plans[current.file.channelId] {
                VStack(spacing: 14) {
                    Button(current.goal.name) { open(current) }.font(.title2.bold()).buttonStyle(.plain)
                        .accessibilityIdentifier("goals.outcome")
                    Text(plan.summary(current.id)).foregroundStyle(.secondary)
                    HStack {
                        GoalSearchButton(title: "Switch outcome", rows: outputs.goalChoices, choose: choose)
                        edit(current)
                    }
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(outputs.filter { $0.id != current.id }) { doc in
                                Button(doc.goal.name) { choose(doc.id) }.accessibilityIdentifier("goals.switch")
                            }
                        }
                    }
                    ForEach(visible(current.id, plan), id: \.self) { id in
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                branch(id, parent: current.id, plan, path: [current.id])
                                let work = frontier(id, plan)
                                ForEach(work, id: \.self) { step in
                                    if let doc = goals.goal(step) {
                                        Button { open(doc) } label: {
                                            Text(doc.goal.name + " · " + plan.summary(step))
                                                .foregroundStyle(plan.ready.contains(step) ? Color.blue : Color.red)
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(maxWidth: 840).padding().frame(maxWidth: .infinity)
            } else {
                ContentUnavailableView("No visible outcomes", systemImage: "target",
                                       description: Text("Open Full board to see individual goals."))
            }
        }
    }

    private func choose(_ id: String) {
        choice = id
        UserDefaults.standard.set(id, forKey: preference)
        expanded.removeAll()
    }

    private func visible(_ id: String, _ plan: GoalOutcome) -> [String] {
        plan.branches(id).filter { !hideCompleted || plan.graph.nodes[$0]?.phase != .done }
    }

    private func frontier(_ id: String, _ plan: GoalOutcome) -> [String] {
        guard !expanded.contains(id) else { return [] }
        var stack = plan.branches(id), seen: Set<String> = [id], result = [String]()
        while let next = stack.popLast() {
            guard seen.insert(next).inserted else { continue }
            if plan.ready.contains(next) || plan.graph.nodes[next]?.phase == .blocked { result.append(next) }
            stack += plan.branches(next)
        }
        return result.sorted { (plan.goals[$0]?.name ?? "") < (plan.goals[$1]?.name ?? "") }
    }

    private func edit(_ doc: GoalDocument) -> some View {
        Button("Add step…") { editing = doc }.help("Open the plan editor to add a prerequisite or edit links")
            .disabled(doc.storage != .relational || doc.goal.status == .archived)
    }

    private func branch(_ id: String, parent: String, _ plan: GoalOutcome, path: Set<String>) -> some View {
        let next = path.union([id])
        let children = visible(id, plan).filter { !next.contains($0) }
        return VStack(alignment: .leading, spacing: 5) {
            if let doc = goals.goal(id) {
                HStack {
                    if !children.isEmpty {
                        Button(expanded.contains(id) ? "Collapse" : "Expand", systemImage: expanded.contains(id) ? "chevron.down" : "chevron.right") {
                            if !expanded.insert(id).inserted { expanded.remove(id) }
                        }.labelStyle(.iconOnly).accessibilityIdentifier("goals.expand")
                    }
                    Button(doc.goal.name) { open(doc) }.font(.headline).buttonStyle(.plain).accessibilityIdentifier("goals.branch")
                    if plan.graph.nodes[parent]?.predecessors.contains(id) != true { Text("Child").font(.caption) }
                    Spacer()
                    edit(doc)
                }
                Text(plan.summary(id)).foregroundStyle(plan.graph.nodes[id]?.phase == .blocked ? Color.red : Color.secondary)
                if expanded.contains(id) {
                    ForEach(children, id: \.self) { child in
                        AnyView(branch(child, parent: id, plan, path: next)).padding(.leading, 18)
                    }
                }
            }
        }
    }
}
#endif
