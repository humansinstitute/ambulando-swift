#if os(macOS)
import AmbulandoCore
import SwiftUI

/// The editor owns the opening revisions. Periodic refreshes may update the board,
/// but must never silently rebase a draft or replace text under the cursor.
struct PlanInspector: View {
    let goals: GoalsModel
    let doc: GoalDocument
    let close: () -> Void
    @State private var baseline: [GoalDocument] = []
    @State private var drafts = [Draft]()
    @State private var linkSearch = ""
    @State private var newName = ""
    @State private var busy = false
    @State private var error: String?

    private struct Draft: Identifiable {
        let id: String
        var goal: Goal
        var tree: GoalTree
        init(_ doc: GoalDocument) throws {
            id = doc.id
            tree = try GoalTree(doc.goal)
            goal = doc.goal
            goal.description = doc.goal.planningDescription
        }
        init(id: String, goal: Goal) throws {
            self.id = id
            self.goal = goal
            self.goal.description = goal.planningDescription
            self.tree = try GoalTree(goal)
        }
        func value() throws -> Goal {
            var result = goal
            result.setPlanningText(name: goal.name, description: goal.description)
            return try tree.applying(to: result)
        }
    }

    private enum Relation: String, CaseIterable {
        case predecessor, dependant, parent, child
        var reverse: Bool { self == .dependant || self == .child }
        var hierarchy: Bool { self == .parent || self == .child }
        func connected(_ current: Draft, _ other: Draft) -> Bool {
            let tree = reverse ? other.tree : current.tree
            return (hierarchy ? tree.parents : tree.predecessors).contains(reverse ? current.id : other.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Edit plan").font(.title3.bold())
                Spacer()
                Button("Close", action: close)
                Button("Save") { save() }.buttonStyle(.borderedProminent).disabled(drafts.isEmpty)
            }
            if let error { Text(error).foregroundStyle(.red) }
            if baseline.contains(where: { goals.goal($0.id)?.versionId != $0.versionId }) {
                Text("The plan changed. Reload to discard this draft and see the latest version.").font(.caption)
                Button("Reload") { load() }
            }
            if let current = drafts.first {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        fields($drafts[0])
                        if drafts.count > baseline.count {
                            Text("Review the new goals and links below. Save commits them together. Closing discards this draft.")
                            Button("Discard draft and reload") { load() }
                        }
                        Divider()
                        TextField("Name of new goal", text: $newName)
                        HStack {
                            Button("Add predecessor") { create(.predecessor) }
                            Menu("Other direction") {
                                Button("Add following goal") { create(.dependant) }
                                Button("Add child") { create(.child) }
                                Button("Add parent") { create(.parent) }
                            }
                        }.disabled(drafts.count > baseline.count || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Text("Adding a goal saves this plan and its links together.").font(.caption).foregroundStyle(.secondary)
                        TextField("Search goals to link", text: $linkSearch)
                            .help("Filters the Link existing menus by goal or adjacent goal name")
                        ForEach(Relation.allCases, id: \.self) { relation in
                            section(relation, current)
                        }
                    }.padding(.trailing, 6)
                }
            }
        }.textFieldStyle(.roundedBorder).disabled(busy)
        .onAppear { load() }
    }

    private func linkTitle(_ draft: Draft) -> String {
        let name = draft.goal.name
        guard drafts.contains(where: { $0.id != draft.id && $0.goal.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
        else { return name }
        var parts = [name]
        if let before = drafts.first(where: { draft.tree.predecessors.contains($0.id) }) {
            parts.insert(before.goal.name, at: 0)
        }
        if let after = drafts.first(where: { $0.tree.predecessors.contains(draft.id) }) {
            parts.append(after.goal.name)
        }
        return parts.joined(separator: " → ") + " · " + String(draft.id.prefix(6))
    }

    private func section(_ relation: Relation, _ current: Draft) -> some View {
        let candidates = drafts.dropFirst().filter {
            !relation.connected(current, $0) && (linkSearch.isEmpty || linkTitle($0).localizedCaseInsensitiveContains(linkSearch))
        }
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack {
                Text(relation == .child ? "Children" : relation.rawValue.capitalized + "s").font(.headline)
                Spacer()
                Menu("Link existing") {
                    ForEach(candidates) { other in
                        Button(linkTitle(other)) { link(other.id, relation, true); linkSearch = "" }
                    }
                }.fixedSize().disabled(candidates.isEmpty)
            }
            ForEach(drafts.dropFirst().filter { relation.connected(current, $0) }) { other in
                HStack {
                    Text(linkTitle(other))
                    Spacer()
                    Button("Unlink") { link(other.id, relation, false) }
                }
                if relation == .child, let index = drafts.firstIndex(where: { $0.id == other.id }) {
                    DisclosureGroup("Child details") { fields($drafts[index]) }
                }
            }
        }
    }

    private func fields(_ draft: Binding<Draft>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name", text: draft.goal.name)
            TextField("Description (optional)", text: draft.goal.description, axis: .vertical).lineLimit(2...8)
            Picker("Status", selection: draft.tree.phase) {
                ForEach(GoalTree.Phase.allCases, id: \.self) { phase in
                    Text(String(describing: phase).capitalized).tag(phase)
                }
            }
            TextField("Blocker", text: draft.tree.blocker, axis: .vertical)
            Toggle("Deliverable", isOn: draft.tree.deliverable)
            TextField("Start · YYYY-MM-DD", text: optional(draft.goal.startDate))
            TextField("Hard deadline · YYYY-MM-DD", text: optional(draft.goal.targetDate))
            ForEach(draft.goal.checkpoints) { item in
                if draft.goal.wrappedValue.promotedID(item.wrappedValue.id) == nil {
                    DisclosureGroup(item.wrappedValue.title) {
                        TextField("Checkpoint", text: item.title)
                        TextField("Date · YYYY-MM-DD", text: optional(item.date))
                        TextField("Details", text: optional(item.description), axis: .vertical)
                        Toggle("Reached", isOn: item.reached)
                        if draft.wrappedValue.id == doc.id {
                            Menu("Promote to predecessor") {
                                Button("Create from checkpoint") { promote(item.wrappedValue.id) }
                                Section("Reuse existing goal") {
                                    ForEach(drafts.dropFirst()) { other in
                                        Button(other.goal.name + " · " + other.id.prefix(8)) {
                                            promote(item.wrappedValue.id, existingID: other.id)
                                        }
                                    }
                                }
                            }
                            Text("Stages a child goal and a prerequisite. The original checkpoint stays in history.").font(.caption)
                        }
                    }
                }
            }
        }
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private func load() {
        let rows = goals.goals.filter {
            $0.file.channelId == doc.file.channelId && $0.storage == .relational && $0.goal.status != .archived
        }
        guard let current = rows.first(where: { $0.id == doc.id }) else { close(); return }
        baseline = [current] + rows.filter { $0.id != doc.id }
        do {
            drafts = try baseline.map(Draft.init)
            error = nil
        } catch {
            drafts = []
            self.error = GoalsModel.message(error)
        }
    }

    private func link(_ id: String, _ relation: Relation, _ add: Bool) {
        guard let other = drafts.firstIndex(where: { $0.id == id }) else { return }
        let index = relation.reverse ? other : 0
        let target = relation.reverse ? doc.id : id
        let key = relation.hierarchy ? \GoalTree.parents : \GoalTree.predecessors
        if add { drafts[index].tree[keyPath: key].insert(target) }
        else { drafts[index].tree[keyPath: key].remove(target) }
    }

    private func promote(_ checkpoint: String, existingID: String? = nil) {
        do {
            let existing = try drafts.first(where: { $0.id == existingID }).map { (id: $0.id, goal: try $0.value()) }
            let plan = try drafts[0].value().promoting(checkpoint, workspaceId: doc.file.workspaceId,
                                                       channelId: doc.file.channelId, goalId: doc.id, existing: existing)
            guard existing != nil || !drafts.contains(where: { $0.id == plan.id || $0.goal.name.localizedCaseInsensitiveCompare(plan.child.name) == .orderedSame }) else {
                throw GoalError.conflict("A matching goal exists. Review the existing goal before linking it.")
            }
            let child = try Draft(id: plan.id, goal: plan.child)
            drafts[0] = try Draft(id: doc.id, goal: plan.source)
            if let index = drafts.firstIndex(where: { $0.id == existingID }) { drafts[index] = child }
            else { drafts.append(child) }
            error = nil
        } catch { self.error = GoalsModel.message(error) }
    }

    private func create(_ relation: Relation) {
        do {
            var goal = Goal(name: "", description: "")
            goal.setPlanningText(name: newName, description: "")
            var tree = try GoalTree(goal)
            let id = UUID().uuidString.lowercased()
            let key = relation.hierarchy ? \GoalTree.parents : \GoalTree.predecessors
            if relation.reverse { tree[keyPath: key].insert(doc.id) }
            else { drafts[0].tree[keyPath: key].insert(id) }
            defer { drafts[0].tree[keyPath: key].remove(id) }
            save(new: [id: try tree.applying(to: goal)])
        } catch { self.error = GoalsModel.message(error) }
    }

    private func save(new: [String: Goal] = [:]) {
        do {
            var changes = new
            for draft in drafts.dropFirst(baseline.count) {
                changes[draft.id] = try draft.value()
            }
            for (row, draft) in zip(baseline, drafts) {
                let old = try Draft(row)
                if draft.goal != old.goal || draft.tree != old.tree {
                    changes[row.id] = try draft.value()
                }
            }
            guard !changes.isEmpty else { return }
            // Even a reverse link guards the selected goal at its opening revision.
            if let root = baseline.first, changes[root.id] == nil {
                changes[root.id] = root.goal
            }
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await goals.saveTree(changes, baseline: baseline, channel: doc.file.channelId)
                    newName = ""
                    load()
                } catch {
                    self.error = GoalsModel.message(error)
                    await goals.refresh()
                }
            }
        } catch { self.error = GoalsModel.message(error) }
    }
}
#endif
