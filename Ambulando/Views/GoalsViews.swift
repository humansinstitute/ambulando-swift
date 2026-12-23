import AmbulandoCore
import SwiftUI

/// The personal Goals list: a named goal with a short description, an optional target date and progress counted in
/// checkpoints reached. Goals are stored as Files in the owner's private Goals channel (see `GoalsSpace`); this screen
/// never shows implementation detail unless something needs the owner's decision.
struct GoalsView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    var allAccessible = false
    @State private var creating = false
    @State private var showArchived = false
    @State private var accessChanges = LiveQuery<String?>(initial: nil)

    private var goals: GoalsModel? { model.goalsModel(for: workspace, allAccessible: allAccessible) }

    var body: some View {
        Group {
            if let goals { content(goals) } else {
                ContentUnavailableView("Goals unavailable", systemImage: "target", description: Text("Open a connected workspace to use goals."))
            }
        }
        .navigationTitle("Goals")
        .onChange(of: accessChanges.value) { _, _ in Task { await goals?.reconcileLocalRemovals() } }
        .onDisappear { accessChanges.stop() }
        .task(id: model.selectedWorkspaceBoundary) {
            guard let goals else { return }
            accessChanges.start(store: store, matches: { $0.table == .access || ($0.workspaceId == workspace.id && [.files, .channels, .scopes].contains($0.table)) }) { try await store.reader.state("local-content.epoch") }
            await goals.refresh()
            // Agents can edit goals too; pick their changes up while this screen is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await goals.refresh()
            }
        }
    }

    @ViewBuilder private func content(_ goals: GoalsModel) -> some View {
        if allAccessible, goals.loaded {
            list(goals)
        } else if allAccessible, let error = goals.error {
            GoalsMessage(title: "Goals could not be loaded", text: error) { Task { await goals.refresh() } }
        } else if allAccessible {
            ProgressView("Loading workspace goals…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch goals.space {
            case nil:
                if let error = goals.error { GoalsMessage(title: "Goals could not be loaded", text: error) { Task { await goals.refresh() } } }
                else { ProgressView("Loading goals…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            case .unsafe(let reason):
                GoalsMessage(title: "Goals are not available", text: reason) { Task { await goals.refresh() } }
            case .needsSetup(let scopes, let suggested, let agents):
                GoalsSetupView(goals: goals, scopes: scopes, suggested: suggested, agents: agents)
            case .ready:
                list(goals)
            }
        }
    }

    private func newGoal(_ goals: GoalsModel) {
        if allAccessible, goals.channel == nil {
            model.push(.goals(workspaceId: workspace.id), in: model.mode)
        } else { creating = true }
    }

    @ViewBuilder private func list(_ goals: GoalsModel) -> some View {
        #if os(macOS)
        GoalsOverview(goals: goals, workspace: workspace, newGoal: { newGoal(goals) })
            .id(goals.boundary.id)
            .sheet(isPresented: $creating) {
                GoalFormSheet(goals: goals, existing: nil) { document in
                    model.push(.goal(workspaceId: workspace.id, fileId: document.id), in: model.mode)
                }
            }
        #else
        phoneList(goals)
        #endif
    }

    private func phoneList(_ goals: GoalsModel) -> some View {
        let active = goals.goals.filter { $0.goal.status == .active }
        let completed = goals.goals.filter { $0.goal.status == .completed }
        let archived = goals.goals.filter { $0.goal.status == .archived }
        return List {
            if let error = goals.error { Notice(tone: .warning, text: error).listRowSeparator(.hidden) }
            if goals.goals.isEmpty && goals.unreadable.isEmpty {
                ContentUnavailableView {
                    Label("No goals yet", systemImage: "target")
                } description: {
                    Text("A goal has a name, a few checkpoints and the chats, tasks and documents that move it forward.")
                } actions: {
                    Button("New goal") { newGoal(goals) }.buttonStyle(.borderedProminent)
                }.listRowBackground(Color.clear)
            }
            if !active.isEmpty { Section("Active") { ForEach(active) { GoalRow(document: $0) } } }
            if !completed.isEmpty { Section("Completed") { ForEach(completed) { GoalRow(document: $0) } } }
            if !archived.isEmpty {
                Section {
                    DisclosureGroup("Archived (\(archived.count))", isExpanded: $showArchived) { ForEach(archived) { GoalRow(document: $0) } }
                }
            }
            if !goals.unreadable.isEmpty {
                Section("Could not be opened") {
                    ForEach(goals.unreadable) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.amb(.body))
                            Text(item.reason).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        }
                    }
                }
            }
            if let channel = goals.channel, case .ready(_, let agents) = goals.space, !agents.isEmpty {
                Section("Agents") { GoalsAgentAccess(goals: goals, channel: channel, agents: agents) }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Amb.background)
        .refreshable { await goals.refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { newGoal(goals) } label: { Label("New goal", systemImage: "plus") }.accessibilityIdentifier("goals.new")
            }
        }
        .sheet(isPresented: $creating) {
            GoalFormSheet(goals: goals, existing: nil) { document in
                model.push(.goal(workspaceId: workspace.id, fileId: document.id), in: model.mode)
            }
        }
        .accessibilityIdentifier("goals.list")
    }
}

private struct GoalRow: View {
    let document: GoalDocument
    @Environment(AppModel.self) private var model

    var body: some View {
        let goal = document.goal
        NavigationLink(value: WorkRoute.goal(workspaceId: document.file.workspaceId, fileId: document.id)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(goal.name).font(.amb(.headline)).foregroundStyle(Amb.foreground).lineLimit(2)
                HStack(spacing: 8) {
                    Text(GoalFormat.progress(goal))
                    if let target = GoalFormat.date(goal.targetDate) { Text("· Target \(target)") }
                }
                .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("goal.row.\(goal.name)")
    }
}

/// Lets the owner choose which agents may add to and edit their goals. Only agents appear here; people never do.
struct GoalsAgentAccess: View {
    let goals: GoalsModel
    let channel: ChannelRecord
    let agents: [GoalsAgent]
    #if os(macOS)
    @State private var agentQuery = ""
    #endif
    @State private var error: String?

    var body: some View {
        #if os(macOS)
        TextField("Find an agent", text: $agentQuery)
        let matching = GroupDirectory.ranked(agents, query: agentQuery) { [$0.member.label, $0.member.npub] }
        #else
        let matching = agents
        #endif
        ForEach(matching) { agent in
            Toggle(isOn: Binding(get: { agent.access != nil }, set: { on in
                Task { error = await goals.setAgent(agent.member, enabled: on) }
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.member.label).font(.amb(.body))
                    Text(agent.access == nil ? "Can’t see your goals" : "Can add to and edit your goals").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
            }
        }
        if let error { Notice(tone: .error, text: error) }
    }
}

private struct GoalsMessage: View {
    let title: String
    let text: String
    let retry: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "target")
        } description: { Text(text) } actions: { Button("Try again", action: retry) }
    }
}

/// First use: creates the owner's private Goals channel. The owner confirms where it goes; Home is suggested.
private struct GoalsSetupView: View {
    let goals: GoalsModel
    let scopes: [ScopeRecord]
    let suggested: ScopeRecord?
    let agents: [MemberRecord]
    @State private var scopeId: String = ""
    @State private var allowed: Set<String> = []
    @State private var busy = false
    #if os(macOS)
    @State private var agentQuery = ""
    #endif
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                Text("Goals are private to you. Choose where they are kept and which of your agents can add to them.").font(.amb(.body))
            }
            Section("Keep goals in") {
                Picker("Space", selection: $scopeId) {
                    ForEach(scopes) { Text($0.name).tag($0.id) }
                }
            }
            if !agents.isEmpty {
                Section("Agents that can add to your goals") {
                    #if os(macOS)
                    TextField("Find an agent", text: $agentQuery)
                    let matching = GroupDirectory.ranked(agents, query: agentQuery) { [$0.label, $0.npub] }
                    #else
                    let matching = agents
                    #endif
                    ForEach(matching) { agent in
                        Toggle(agent.label, isOn: Binding(get: { allowed.contains(agent.actorId) }, set: { on in
                            if on { allowed.insert(agent.actorId) } else { allowed.remove(agent.actorId) }
                        }))
                    }
                }
            }
            if let error { Notice(tone: .error, text: error) }
            Section {
                Button(busy ? "Setting up…" : "Set up goals") {
                    busy = true; error = nil
                    Task { error = await goals.setUp(scopeId: scopeId, agentActorIds: Array(allowed)); busy = false }
                }
                .disabled(busy || scopeId.isEmpty)
                .accessibilityIdentifier("goals.setup")
            }
        }
        .formStyle(.grouped)
        .onAppear { if scopeId.isEmpty { scopeId = suggested?.id ?? scopes.first?.id ?? "" } }
    }
}

/// Name, description and optional dates. Creating saves a new goal; editing saves only the fields that changed, each
/// against the value this form opened with, so another device's or an agent's change to a different field survives.
/// Labels sit above bordered fields (a grouped Form puts the label left and the value right-aligned on the Mac). Keys:
/// focus starts in Name; Return there moves to the description, where Return is a newline; Tab and Shift-Tab move
/// between fields; ⌘Return saves; Escape cancels.
struct GoalFormSheet: View {
    let goals: GoalsModel
    let existing: GoalDocument?
    var onSaved: (GoalDocument) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    #if os(macOS)
    @State private var originalDocument: GoalDocument?
    @State private var status: GoalStatus = .active
    #endif
    @State private var hasStart = false
    @State private var hasTarget = false
    @State private var start = Date()
    @State private var target = Date()
    @State private var busy = false
    @State private var error: String?
    @State private var descriptionFocused = false
    @FocusState private var nameFocused: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var startValue: String? { hasStart ? GoalFormat.string(from: start) : nil }
    private var targetValue: String? { hasTarget ? GoalFormat.string(from: target) : nil }
    private var datesProblem: String? {
        if let startValue, let targetValue, targetValue < startValue { return "The target date is before the start date." }
        return nil
    }
    /// Why Save is unavailable, or nil when the goal can be saved.
    private var blocker: String? {
        if trimmedName.isEmpty { return "Add a name." }
        if trimmedName.utf16.count > Goal.maxName { return "The name is too long." }
        #if os(macOS)
        if existing != nil && trimmedDescription.isEmpty { return "Describe what you want to achieve." }
        #else
        if trimmedDescription.isEmpty { return "Describe what you want to achieve." }
        #endif
        if trimmedDescription.utf16.count > Goal.maxDescription { return "The description is too long." }
        return datesProblem
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(existing == nil ? "New goal" : "Edit goal")
                .font(.amb(.title3).weight(.semibold)).foregroundStyle(Amb.itemHeading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    GoalFormField(label: "Name", count: trimmedName.utf16.count, limit: Goal.maxName) {
                        TextField("Name", text: $name, prompt: Text("e.g. Ship Ambulando"))
                            .labelsHidden().textFieldStyle(.roundedBorder).font(.amb(.body))
                            .focused($nameFocused)
                            .onSubmit { descriptionFocused = true }
                            .accessibilityIdentifier("goal.form.name")
                    }
                    #if os(macOS)
                    if let originalDocument, originalDocument.goal.status != .archived {
                        Picker("Status", selection: $status) {
                            Text("Active").tag(GoalStatus.active)
                            Text("Done").tag(GoalStatus.completed)
                        }
                        .pickerStyle(.segmented)
                        .disabled(busy)
                        .accessibilityIdentifier("goal.form.status")
                    }
                    #endif
                    GoalFormField(label: "Description", count: trimmedDescription.utf16.count, limit: Goal.maxDescription) {
                        descriptionEditor
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Dates (optional)").font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.itemHeading)
                        HStack(alignment: .top, spacing: 24) {
                            GoalDateField(label: "Start date", on: $hasStart, date: $start, identifier: "goal.form.start")
                            GoalDateField(label: "Target date", on: $hasTarget, date: $target, identifier: "goal.form.target")
                            Spacer(minLength: 0)
                        }
                        if let datesProblem {
                            Text(datesProblem).font(.amb(.footnote)).foregroundStyle(Amb.destructive).accessibilityIdentifier("goal.form.datesProblem")
                        }
                    }
                    if let error { Notice(tone: .error, text: error) }
                }
                .padding(.horizontal, 24).padding(.vertical, 12)
            }
            Divider()
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let blocker, !busy {
                    Text(blocker).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).lineLimit(1).accessibilityIdentifier("goal.form.blocker")
                }
                if busy { ProgressView().controlSize(.small) }
                Button(existing == nil ? "Create goal" : "Save") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent).disabled(busy || blocker != nil)
                    .help("⌘Return")
                    .accessibilityIdentifier("goal.form.save")
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .background(Amb.background)
        #if os(macOS)
        .frame(width: 540)
        .frame(minHeight: existing == nil ? 460 : 510)
        #endif
        .onAppear {
            load()
            DispatchQueue.main.async { nameFocused = true }
        }
    }

    @ViewBuilder private var descriptionEditor: some View {
        #if os(macOS)
        ComposerTextView(text: $description, focused: $descriptionFocused, placeholder: "What do you want to achieve?",
                         plainKeyboard: false, onPasteItems: { _ in [] }, onSubmit: { if blocker == nil && !busy { save() } },
                         fixedHeight: 112 * TextScale.shared.factor, formField: true, onCancel: { dismiss() },
                         identifier: "goal.form.description")
            .frame(height: 112 * TextScale.shared.factor)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusControl))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl)
                .stroke(descriptionFocused ? Amb.primary : Amb.border, lineWidth: descriptionFocused ? 2 : 1))
        #else
        TextField("Description", text: $description, prompt: Text("What do you want to achieve?"), axis: .vertical)
            .lineLimit(4...10).labelsHidden().textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("goal.form.description")
        #endif
    }

    private func load() {
        guard let goal = existing?.goal else { return }
        #if os(macOS)
        guard originalDocument == nil else { return }
        originalDocument = existing
        status = goal.status
        #endif
        name = goal.name; description = goal.description
        if let d = GoalFormat.controlDate(goal.startDate) { start = d; hasStart = true }
        if let d = GoalFormat.controlDate(goal.targetDate) { target = d; hasTarget = true }
    }

    private func save() {
        guard !busy, blocker == nil else { return }
        busy = true; error = nil
        let startValue = startValue, targetValue = targetValue
        Task {
            defer { busy = false }
            do {
                let saved: GoalDocument
                if let existing {
                    var edits: [GoalEdit] = []
                    #if os(macOS)
                    // A refresh while the sheet is open must not replace the user's editing base.
                    guard let originalDocument, originalDocument.id == existing.id,
                          originalDocument.file.channelId == existing.file.channelId,
                          originalDocument.goal.status != .archived else {
                        throw GoalError.conflict("This goal changed. Close the editor and reopen it.")
                    }
                    let was = originalDocument.goal
                    if status != was.status { edits.append(.setStatus(expected: was.status, value: status)) }
                    #else
                    let was = existing.goal
                    #endif
                    if name.trimmingCharacters(in: .whitespacesAndNewlines) != was.name { edits.append(.setName(expected: was.name, value: name)) }
                    if description.trimmingCharacters(in: .whitespacesAndNewlines) != was.description { edits.append(.setDescription(expected: was.description, value: description)) }
                    if startValue != was.startDate { edits.append(.setStartDate(expected: was.startDate, value: startValue)) }
                    if targetValue != was.targetDate { edits.append(.setTargetDate(expected: was.targetDate, value: targetValue)) }
                    if edits.isEmpty { dismiss(); return }
                    saved = try await goals.edit(existing.id, edits)
                } else {
                    #if os(macOS)
                    var goal = try Goal.create(name: name, description: trimmedDescription.isEmpty ? name : description,
                                               startDate: startValue, targetDate: targetValue)
                    if trimmedDescription.isEmpty { goal.setPlanningText(name: name, description: description) }
                    #else
                    let goal = try Goal.create(name: name, description: description, startDate: startValue, targetDate: targetValue)
                    #endif
                    saved = try await goals.create(goal).get()
                }
                onSaved(saved); dismiss()
            } catch {
                self.error = GoalsModel.message(error)
                if existing != nil, error is GoalError { await goals.reload(existing!.id) }
            }
        }
    }
}

/// A form label above its field, with a character count once the value nears its limit.
private struct GoalFormField<Field: View>: View {
    let label: String
    var count = 0
    var limit = 0
    @ViewBuilder var field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.itemHeading)
                Spacer()
                if limit > 0, count > limit * 3 / 4 {
                    Text("\(count)/\(limit)").font(.amb(.caption)).monospacedDigit()
                        .foregroundStyle(count > limit ? Amb.destructive : Amb.mutedForeground)
                }
            }
            field
        }
    }
}

/// An optional date: a checkbox to include it and a date control that is always enabled, so the keyboard reaches it
/// (macOS leaves checkboxes out of Tab unless Full Keyboard Access is on). Changing the date includes it; it reads as
/// unset (dimmed) until then.
private struct GoalDateField: View {
    let label: String
    @Binding var on: Bool
    @Binding var date: Date
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(label, isOn: $on)
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .font(.amb(.body)).accessibilityIdentifier("\(identifier).include")
            DatePicker(label, selection: $date, displayedComponents: .date)
                .labelsHidden()
                #if os(macOS)
                .datePickerStyle(.field)
                #endif
                .opacity(on ? 1 : 0.5)
                .onChange(of: date) { _, _ in on = true }
                .accessibilityHint(on ? "" : "Not set. Changing the date includes it.")
                .accessibilityIdentifier(identifier)
        }
    }
}

/// Deck's entry to personal goals: the active goals with their progress, and the full list.
struct DeckGoalsCard: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord

    var body: some View {
        let goals = model.goalsModel(for: workspace)
        let active = (goals?.goals ?? []).filter { $0.goal.status == .active }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Goals").font(.amb(.headline)).foregroundStyle(Amb.itemHeading)
                Spacer()
                Button("All goals") { model.push(.goals(workspaceId: workspace.id), in: .deck) }.buttonStyle(.borderless).accessibilityIdentifier("deck.goals.all")
            }
            if goals?.space.map({ if case .ready = $0 { true } else { false } }) != true {
                Text(goals?.loaded == true ? "Set up goals to keep track of what matters." : "Loading…").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
            } else if active.isEmpty {
                Text("No active goals.").font(.amb(.subheadline)).foregroundStyle(Amb.mutedForeground)
            } else {
                ForEach(active.prefix(4)) { doc in
                    Button { model.push(.goal(workspaceId: workspace.id, fileId: doc.id), in: .deck) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(doc.goal.name).font(.amb(.body)).foregroundStyle(Amb.foreground).lineLimit(1)
                            Text(GoalFormat.progress(doc.goal)).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .task(id: model.selectedWorkspaceBoundary) { await goals?.refresh() }
        .accessibilityIdentifier("deck.goals")
    }
}


#if os(macOS)
struct LoopsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        MacRoutines().id(model.selectedWorkspaceBoundary?.id)
    }
}
#else
struct LoopsView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        PhoneRoutines(scope: model.selectedWorkspaceBoundary).id(model.selectedWorkspaceBoundary?.id)
    }
}

private struct PhoneRoutines: View {
    let scope: WorkspaceBoundary?
    @Environment(AppModel.self) private var model
    @State private var library: RoutineLibrary?
    @State private var busy = false
    @State private var message = ""
    @State private var deletion: CoreJSON?

    @State private var history: [String: [RoutineLedgerRun]] = [:]
    @State private var editing: RoutineProposal?
    @State private var testing: RoutineProposal?
    @State private var assignment: RoutineProposal?
    @State private var previous: String?

    // The shared reader checks the canonical digest, author, channel and version.
    // Execution and the full plan verifier stay on the enrolled host.
    private static let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
        let definition = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        guard !definition.validate().contains(where: { $0.severity == .error }) else {
            throw FreshCoreError("invalid_edition")
        }
    }

    private var rows: [CoreJSON] {
        library?.rows["routines"]?.filter {
            $0["state"]?.text != "archived" && (model.phoneRoutineID == nil || $0["id"]?.text == model.phoneRoutineID)
        } ?? []
    }

    var body: some View {
        List {
            if busy { ProgressView() }
            if !message.isEmpty { Text(message) }
            if model.phoneRoutineID != nil { Button("All Routines") { model.phoneRoutineID = nil } }
            if library != nil && rows.isEmpty { Text("No matching Routines. Check your workspace and access.") }
            Text("Start a real test run on the assigned Mac. Channel readers can see inputs and results in run history.")
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                if let id = row["id"]?.text, let channel = row["container_id"]?.text {
                    Section(row["name"]?.text ?? "Routine") {
                        let paused = row["state"]?.text == "paused"
                        Text(paused ? "Paused" : "Active")
                        if let edition = library?.proposals.values.first(where: {
                            $0.isCurrent && $0.channel == channel && $0.payload["routine_id"]?.text == id
                        }) {
                            Text(edition.payload["summary"]?.text ?? "")
                            Text("Device " + (edition.payload["assigned_device_id"]?.text ?? ""))
                                .font(.caption).textSelection(.enabled)
                            ForEach(Array((edition.payload["steps"]?.values ?? []).enumerated()), id: \.offset) { _, step in
                                Text(step["title"]?.text ?? step["step_key"]?.text ?? "Step")
                            }
                            Button("Test Run…") { testing = edition }.disabled(paused)
                                .accessibilityIdentifier("routine.testRun." + edition.version)
                            Button("Edit Routine") { editing = edition }
                            Button("Assign version…") {
                                perform { runtime in
                                    let head = try await runtime.routineExecution(edition, assigning: true,
                                        previewAssignment: true, validate: Self.validate)
                                    previous = head["id"]?.text
                                    assignment = edition
                                }
                            }.disabled(paused)
                        }
                        Button("Recent Runs") {
                            perform { runtime in
                                let page = try await runtime.routineHistory(channel: channel)
                                guard model.selectedWorkspaceBoundary == scope else { return }
                                history[id] = (page["items"]?.values ?? []).compactMap { RoutineLedgerRun.parse($0) }
                                    .filter { $0.subjectId == id }
                            }
                        }
                        if let runs = history[id] {
                            if runs.isEmpty { Text("No matching runs in the latest channel history.") }
                            ForEach(runs) { run in
                                DisclosureGroup(run.displayState + " · " + run.recordedAt) {
                                    Text(run.occurrenceId).font(.caption)
                                    if let error = run.error { Text(verbatim: error) }
                                    ForEach(run.steps) { step in
                                        Text(step.stepKey + " · " + step.state).bold()
                                        Text([step.startedAt, step.finishedAt].compactMap { $0 }.joined(separator: " – "))
                                        if let inputs = step.inputsJSON { Text(verbatim: "Inputs  " + inputs) }
                                        if let result = step.result { Text(verbatim: "Output  " + result) }
                                        if let error = step.error { Text(verbatim: error) }
                                    }
                                }
                            }
                        }
                        Button(paused ? "Enable Routine" : "Pause Routine") {
                            perform { runtime in
                                _ = try await runtime.setRoutineState(routineId: id, channel: channel, active: paused)
                            }
                        }
                        Button("Delete…", role: .destructive) { deletion = row }
                    }
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Routines")
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing, let draft = library?.definitions[editing.version] {
                PhoneRoutineContext(draft: draft, editionAgents: Set(draft.steps.filter {
                    $0.kind == "agent" && !$0.agentNpub.isEmpty
                }.map(\.agentNpub))) { definition in
                    self.editing = nil
                    perform { runtime in
                        _ = try await runtime.saveRoutine(definition, propose: true, validate: Self.validate)
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { testing != nil }, set: { if !$0 { testing = nil } })) {
            if let edition = testing, let schema = try? RoutineTestInputs(payload: edition.payload) {
                PhoneRoutineTest(schema: schema, edition: edition) { data, post in
                    testing = nil
                    perform { runtime in
                        let record = try await runtime.routineExecution(edition, assigning: false, validate: Self.validate)
                        guard model.selectedWorkspaceBoundary == scope, model.isUnlocked,
                              record["workspace_device"] == .bool(true),
                              let decision = record["decision"]?.text else {
                            message = "Assign this version to an enrolled workspace Mac before testing."
                            return
                        }
                        try await runtime.requestManualRun(edition, decision: decision, inputs: data, post: post)
                        message = "Test requested. Check Recent Runs for progress."
                    }
                }
            } else { Text("Cannot read this version’s inputs. Refresh Routines.") }
        }
        .task { await update { _ in } }
        .refreshable { await update { _ in } }
        .confirmationDialog("Delete “\(deletion?["name"]?.text ?? "Routine")”? Future schedules and triggers stop. Current runs can finish. History and chat are kept.",
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion) { row in
            Button("Delete Routine", role: .destructive) {
                archive(row)
            }
        }
        .confirmationDialog(previous == nil ? "Assign to the listed device?" : "Replace the current assignment?",
            isPresented: Binding(get: { assignment != nil }, set: { if !$0 { assignment = nil } }), presenting: assignment) { edition in
            Button("Assign version") {
                let expected = previous
                perform { runtime in
                    _ = try await runtime.routineExecution(edition, assigning: true, replacing: expected, validate: Self.validate)
                    message = "Assigned. Scheduling is controlled on the enrolled Mac."
                }
            }
        } message: { edition in
            Text("Version \(edition.version)\nSHA-256 \(edition.digest)\nThis leaves scheduling unchanged.")
        }
    }

    private func archive(_ row: CoreJSON) {
        perform { runtime in try await runtime.deleteRoutine(row) }
    }

    private func perform(_ action: @escaping @MainActor (TypedInboxRuntime) async throws -> Void) {
        Task { await update(action) }
    }

    private func update(_ action: @MainActor (TypedInboxRuntime) async throws -> Void) async {
        guard !busy else { return }
        guard let scope, scope == model.selectedWorkspaceBoundary, model.isUnlocked,
              let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
              target.boundary == scope, target.isCurrent, let runtime = target.typed else {
            message = "Sign in to a workspace with Routines enabled."
            return
        }
        busy = true
        message = ""
        defer { busy = false }
        do {
            try await action(runtime)
            let validator = Self.validate
            let fresh = try await target.runtime.engine.perform("routine-library", priority: .user) {
                try await runtime.routineLibrary(validate: validator)
            }
            guard target.isCurrent, model.selectedWorkspaceBoundary == scope, !Task.isCancelled else { return }
            history = history.filter { key, _ in
                fresh.rows["routines"]?.contains(where: { $0["id"]?.text == key &&
                    $0["container_id"] == self.library?.rows["routines"]?.first(where: { $0["id"]?.text == key })?["container_id"] }) == true
            }
            library = fresh
            if model.phoneEditRoutine {
                model.phoneEditRoutine = false
                editing = fresh.proposals.values.first { $0.isCurrent && $0.payload["routine_id"]?.text == model.phoneRoutineID }
                if editing == nil { message = "Cannot edit this version. Check channel access." }
            }
        } catch {
            if !message.isEmpty { return }
            if (error as? FreshCoreError)?.code == "manual_request_unconfirmed" {
                message = "Test request unconfirmed. Check Recent Runs before retrying."
                return
            }
            history = [:]
            library = nil
            message = (error as? FreshCoreError)?.code == "cancel_assignment_before_move"
                ? "Cancel the current assignment on the Mac before moving this Routine."
                : "Could not confirm Routines. Check channel permissions and refresh."
        }
    }
}

private struct PhoneRoutineContext: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var draft: RoutineDefinition
    let editionAgents: Set<String>
    @State private var agents: [MemberRecord] = []
    let save: (RoutineDefinition) -> Void
    @State private var scope = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker("Scope", selection: Binding(get: { scope }, set: { newValue in
                    if scope != newValue { draft.channelId = "" }
                    scope = newValue
                })) {
                    Text("Choose a scope").tag("")
                    ForEach(model.navigation.value.groups) { Text($0.scope.name).tag($0.id) }
                }
                Picker("Channel", selection: $draft.channelId) {
                    Text("Choose a channel").tag("")
                    ForEach(model.navigation.value.groups.flatMap(\.channels).filter { $0.scopeId == scope }) {
                        Text(model.navigation.value.label($0)).tag($0.id)
                    }
                }
                TextField("Routine name", text: $draft.name)
                TextField("Summary", text: $draft.summary, axis: .vertical)
                PhoneRoutineSchedule(draft: $draft)
                PhoneRoutineSteps(draft: $draft, agents: agents)
                Toggle("Post scheduled results", isOn: $draft.postScheduledResults)
                if draft.terminalKeys.count > 1 {
                    Picker("Final step", selection: $draft.outputStepID) {
                        Text("Choose a step").tag("")
                        ForEach(draft.terminalKeys, id: \.self) { Text($0).tag($0) }
                    }
                }
                Text("Cancel the old assignment on your Mac before moving. A move pauses the Routine. Earlier history stays in the original channel. Assign the new version on your Mac.")
                Button("Save new version") {
                    draft.manualTriggerConfig["scope_id"] = .string(scope)
                    draft.manualTriggerConfig["channel_id"] = .string(draft.channelId)
                    draft.manualTriggerConfig["post_to_chat"] = .bool(draft.postScheduledResults)
                    if draft.terminalKeys.count == 1 { draft.outputStepID = draft.terminalKeys[0] }
                    save(draft)
                }.disabled(scope.isEmpty || draft.channelId.isEmpty || draft.validate().contains { $0.severity == .error } ||
                    (draft.postScheduledResults && draft.terminalKeys.count > 1 && !draft.terminalKeys.contains(draft.outputStepID)))
            }.navigationTitle("Edit Routine")
                .toolbar { Button("Cancel") { dismiss() } }
                .task {
                    guard let boundary = model.selectedWorkspaceBoundary, let store = model.store else { return }
                    let rows = (try? await store.reader.members(workspaceId: boundary.workspaceId)) ?? []
                    guard !Task.isCancelled, boundary == model.selectedWorkspaceBoundary else { return }
                    agents = rows.filter { $0.kind == "agent" && editionAgents.contains($0.npub) }
                        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
                }
                .onAppear { scope = model.navigation.value.groups.flatMap(\.channels).first { $0.id == draft.channelId }?.scopeId ?? "" }
        }
    }
}

private struct PhoneRoutineTest: View {
    @Environment(\.dismiss) private var dismiss
    let schema: RoutineTestInputs
    let edition: RoutineProposal
    let run: (Data, Bool) -> Void
    @State private var values: [String: String] = [:]
    @State private var post = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Required inputs") {
                    if schema.names.isEmpty { Text("No inputs required") }
                    ForEach(schema.names, id: \.self) { name in
                        if schema.flags.contains(name) {
                            Toggle("Confirm " + name, isOn: Binding(get: { values[name] == "true" },
                                set: { values[name] = String($0) }))
                        } else {
                            Text(name)
                            TextField("Required", text: Binding(get: { values[name] ?? "" },
                                set: { values[name] = $0 }), axis: .vertical)
                        }
                    }
                }
                Section("Run once with real agent and folder access?") {
                    Text("Version " + edition.version)
                    Text("An offline Mac will run this when it reconnects. Scheduling stays unchanged. Channel readers can see inputs and results in run history.")
                    Toggle("Post final answer to the Routine channel", isOn: $post)
                    let data = try? schema.encode(values)
                    Button(post ? "Run & post" : "Run without posting") {
                        if let data { run(data, post) }
                    }.disabled(data == nil)
                }
            }.navigationTitle("Test Run")
                .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}

private struct PhoneRoutineSchedule: View {
    @Binding var draft: RoutineDefinition

    var body: some View {
        Section("Schedule") {
            Toggle("Schedule on assigned host", isOn: $draft.scheduleEnabled)
            if draft.scheduleEnabled {
                Picker("Time zone", selection: $draft.schedule.timezone) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                Stepper("Hour · \(draft.schedule.hour)", value: $draft.schedule.hour, in: 0...23)
                Stepper("Minute · \(draft.schedule.minute)", value: $draft.schedule.minute, in: 0...59)
                DisclosureGroup(draft.schedule.formattedWeekdays) {
                    ForEach(1...7, id: \.self) { day in
                        let selected = draft.schedule.weekdays.contains(day)
                        Toggle(Calendar.current.weekdaySymbols[day % 7], isOn: Binding(get: { selected }, set: { enabled in
                            if enabled { draft.schedule.weekdays = (draft.schedule.weekdays + [day]).sorted() }
                            else if draft.schedule.weekdays.count > 1 { draft.schedule.weekdays.removeAll { $0 == day } }
                        }))
                    }
                }
                Picker("Missed run", selection: $draft.schedule.missed) {
                    Text("Catch up once").tag("catch_up_once")
                    Text("Skip missed").tag("skip")
                    Text("Catch up all").tag("catch_up_all")
                }
                Stepper("Max concurrent · \(draft.schedule.runs)", value: $draft.schedule.runs, in: 1...10)
            }
        }
    }
}

private struct PhoneRoutineSteps: View {
    @Binding var draft: RoutineDefinition
    let agents: [MemberRecord]

    private func sources(for step: RoutineStepDraft) -> [RoutineStepDraft] {
        var excluded: Set<String> = [step.stepKey]
        var count = 0
        while count != excluded.count {
            count = excluded.count
            for candidate in draft.steps where !excluded.isDisjoint(with: candidate.dependsOn) {
                excluded.insert(candidate.stepKey)
            }
        }
        return draft.steps.filter { !excluded.contains($0.stepKey) }
    }

    var body: some View {
        Section("Steps") {
            ForEach($draft.steps) { $step in
                DisclosureGroup(step.title.isEmpty ? step.stepKey : step.title) {
                    Text(step.stepKey).font(.caption)
                    TextField("Title", text: $step.title)
                    if step.kind == "agent" {
                        PhoneAgentStep(step: $step, sources: sources(for: step), agents: agents)
                    } else {
                        Text(step.kind)
                    }
                    Button("Remove step", role: .destructive) {
                        draft.removeStep(id: step.id)
                        draft.cleanBrokenReferences()
                    }.disabled(draft.steps.count == 1)
                }
            }
            Button("Add agent step") {
                draft.steps.append(RoutineStepDraft(stepKey: draft.nextStepKey(), title: "New step",
                    agentNpub: agents.first?.npub ?? ""))
            }.disabled(agents.isEmpty)
            ForEach(draft.validate()) { issue in
                Text(issue.message).font(.caption).foregroundStyle(issue.severity == .error ? Color.red : Color.secondary)
            }
        }
    }
}

private struct PhoneAgentStep: View {
    @Binding var step: RoutineStepDraft
    let sources: [RoutineStepDraft]
    let agents: [MemberRecord]

    var body: some View {
        Picker("Agent", selection: $step.agentNpub) {
            ForEach(agents) { agent in Text(agent.label).tag(agent.npub) }
            if !agents.contains(where: { $0.npub == step.agentNpub }) {
                Text("Current agent unavailable").tag(step.agentNpub)
            }
        }
        Text("Only agents already in this version are listed. Verify availability or add other agents on the assigned Mac.").font(.caption)
        TextField("Instructions", text: $step.prompt, axis: .vertical).lineLimit(3...10)
        if !sources.isEmpty {
            DisclosureGroup("Use final replies") {
                ForEach(sources) { source in
                    Toggle(source.title + " · " + source.stepKey, isOn: Binding(
                        get: { step.isReceivingFinalReply(from: source.stepKey) },
                        set: { step.setFinalReply(from: source.stepKey, enabled: $0) }))
                }
            }
            let lists = sources.flatMap(\.listSources)
            Picker("Run once per list item", selection: $step.iterationSource) {
                Text("Off").tag("")
                ForEach(lists, id: \.self) { Text($0).tag($0) }
                if !step.iterationSource.isEmpty && !lists.contains(step.iterationSource) {
                    Text("Unavailable · " + step.iterationSource).tag(step.iterationSource)
                }
            }
            if !step.iterationSource.isEmpty {
                Text("Use {{item}} in instructions. Sessions run in parallel and return replies in list order.").font(.caption)
                Button("Insert {{item}}") { step.prompt += " {{item}}" }
            } else if lists.isEmpty {
                Text("Add a List field to an earlier step’s expected data to run in parallel.").font(.caption)
            }
        }
        if let expected = Binding($step.expectedData) {
            if expected.wrappedValue.mode == .fields {
                PhoneRoutineFields(data: expected)
                Button("Remove expected data", role: .destructive) { step.expectedData = nil }
            } else {
                Text("Advanced schema").font(.caption)
            }
        } else {
            Button("Add expected data") {
                step.expectedData = RoutineExpectedData(fields: [.init(key: "options", type: .list)])
            }
        }
    }
}

private struct PhoneRoutineFields: View {
    @Binding var data: RoutineExpectedData
    var body: some View {
        DisclosureGroup("Expected data") {
            ForEach($data.fields) { $field in
                TextField("Field key", text: $field.key).autocorrectionDisabled()
                TextField("Label", text: $field.label)
                Picker("Type", selection: $field.type) {
                    ForEach(RoutineExpectedFieldType.allCases, id: \.rawValue) { Text($0.displayName).tag($0) }
                }
                Toggle("Required", isOn: $field.required)
                Button("Remove field", role: .destructive) { data.fields.removeAll { $0.id == field.id } }
            }
            Button("Add field") { data.fields.append(.init(key: "")) }
            Toggle("Validate data", isOn: $data.validate)
        }
    }
}
#endif
