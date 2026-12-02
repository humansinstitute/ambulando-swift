#if os(macOS)
import AmbulandoCore
import SwiftUI

/// The Mac Goals page: every goal as one of Home's goal cards in a grid that uses the window's width, with a plain
/// "New goal" button and the agents' access behind a secondary button. Active goals keep their focus order and can be
/// reordered from a card's menu or by drag, as on Home; Completed and Archived stay separate. Nothing is capped here.
struct GoalsOverview: View {
    @Environment(AppModel.self) private var model
    let goals: GoalsModel
    let workspace: WorkspaceRecord
    let newGoal: () -> Void
    @State private var showArchived = false
    @State private var showAccess = false
    @State private var message: String?

    private static let columns = [GridItem(.adaptive(minimum: 340, maximum: 620), spacing: 16, alignment: .top)]

    private var active: [GoalDocument] { GoalFocus.order(goals.goals.filter { $0.goal.status == .active }) }
    private var completed: [GoalDocument] { goals.goals.filter { $0.goal.status == .completed } }
    private var archived: [GoalDocument] { goals.goals.filter { $0.goal.status == .archived } }
    private var agents: [GoalsAgent] {
        if case .ready(_, let agents) = goals.space { return agents }
        return []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if let error = goals.error { Notice(tone: .warning, text: error) }
                if let message { Notice(tone: .warning, text: message).accessibilityIdentifier("goals.message") }
                if goals.goals.isEmpty && goals.unreadable.isEmpty { empty }
                if !active.isEmpty {
                    section("Active", count: active.count) { grid(active, reorder: true) }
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
        .sheet(isPresented: $showAccess) {
            if let channel = goals.channel { GoalsAccessSheet(goals: goals, channel: channel, agents: agents) }
        }
        .accessibilityIdentifier("goals.list")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Goals").font(.amb(.title).weight(.semibold)).foregroundStyle(Amb.itemHeading).accessibilityAddTraits(.isHeader)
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
            Button(action: newGoal) { Label("New goal", systemImage: "plus") }
                .buttonStyle(.borderedProminent).keyboardShortcut("n", modifiers: .command)
                .fixedSize()
                .accessibilityIdentifier("goals.new")
        }
    }

    private var summary: String {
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
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 16) {
            ForEach(Array(docs.enumerated()), id: \.element.id) { index, doc in
                let card = HomeGoalCard(doc: doc, index: reorder ? index : 0, count: reorder ? docs.count : 1, busy: goals.moving,
                                        uniform: true, identifier: "goals.card",
                                        open: { model.push(.goal(workspaceId: doc.file.workspaceId, fileId: doc.id), in: model.mode) },
                                        move: { move(doc.id, to: $0) })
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
