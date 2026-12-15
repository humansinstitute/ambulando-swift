import AmbulandoCore
import SwiftUI

// MARK: - Manage Workspace -> Chief of Staff

/// Workspace Chief of Staff assignment and status view inside Manage Workspace.
/// Workspace managers (`owner`, `admin`, or `workspace.manage`) can select/change/remove an existing
/// workspace agent; ordinary members can view the current assignment and open their own DM shortcut.
struct ChiefOfStaffManagementView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let connection: ConnectionRecord

    @State private var members = LiveQuery<[MemberRecord]>(initial: [])
    @State private var selectedAgentNpub: String = ""
    @State private var confirmRemove = false

    private var cos: ChiefOfStaffModel? { model.chiefOfStaffModel(for: workspace) }
    private var isManager: Bool {
        model.membership?.isAdmin == true || workspace.ownerNpub == connection.signerNpub
    }
    private var workspaceAgents: [MemberRecord] {
        members.value
            .filter { $0.kind?.lowercased() == "agent" }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }
    private var setupScopeId: String? {
        model.navigation.value.groups.first {
            $0.scope.kind != "dm" && ChiefOfStaffContract.isActiveRecord($0.scope.raw)
        }?.id
    }

    var body: some View {
        List {
            if let cos {
                assignmentSection(cos)
                if isManager {
                    managerControlsSection(cos)
                } else {
                    Section {
                        Text("Read only. Workspace managers can change the Chief of Staff assignment. Ordinary members can see who is assigned and open their own direct message.")
                            .font(.amb(.caption))
                            .foregroundStyle(.secondary)
                    }
                }
                statusAndTopicsSection(cos)
                transparencySection
            } else {
                ContentUnavailableView(
                    "Unlock to view Chief of Staff",
                    systemImage: "lock.shield",
                    description: Text("Chief of Staff status loads for the active unlocked workspace.")
                )
            }
        }
        .navigationTitle("Chief of Staff")
        .confirmationDialog("Remove Chief of Staff?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Chief of Staff", role: .destructive) {
                guard let cos else { return }
                Task { await cos.saveAssignment(agentNpub: nil, scopeIdForSetup: setupScopeId) }
            }
        } message: {
            Text("This writes a new assignment revision with no assigned agent and preserves previous versions. No workspace records are deleted.")
        }
        .task(id: "\(connection.id):\(workspace.id)") {
            if let store = model.store {
                let wsId = workspace.id
                members.start(store: store, matches: { $0.table == .access || ($0.workspaceId == wsId && $0.table == .members) }) {
                    try await store.reader.members(workspaceId: wsId)
                }
            }
            await cos?.refresh(verifyAcl: isManager)
            if selectedAgentNpub.isEmpty, let assigned = cos?.assignedAgentNpub {
                selectedAgentNpub = assigned
            }
        }
        .onDisappear { members.stop() }
    }

    @ViewBuilder private func assignmentSection(_ cos: ChiefOfStaffModel) -> some View {
        Section("Workspace Assignment") {
            switch cos.assignmentState {
            case .idle, .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking Chief of Staff assignment…").foregroundStyle(.secondary)
                }
            case .needsSetup:
                Label("No Chief of Staff assigned", systemImage: "person.badge.shield.checkmark")
                    .foregroundStyle(.secondary)
            case .error(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Amb.destructive)
                    .font(.amb(.footnote))
            case .ready(let assignment, _, _, _):
                if assignment.isAssigned, let npub = assignment.assignedNpub {
                    let displayName = assignment.assignedDisplayName
                        ?? workspaceAgents.first(where: { $0.npub == npub })?.label
                        ?? "Assigned agent"
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(displayName, systemImage: "person.badge.shield.checkmark")
                                .font(.amb(.headline))
                            Spacer()
                            Text("Rev \(assignment.assignmentRevision)")
                                .font(.amb(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Text(npub)
                            .font(.amb(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("Updated \(assignment.updatedAt)")
                            .font(.amb(.caption2))
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        model.openChiefOfStaffDM()
                    } label: {
                        Label("Message \(displayName) (Your DM)", systemImage: "bubble.left.and.bubble.right")
                    }
                    .accessibilityIdentifier("cos.admin.openDM")
                } else {
                    Label("Unassigned (revision \(assignment.assignmentRevision))", systemImage: "person.slash")
                        .foregroundStyle(.secondary)
                }
            }

            if let notice = cos.actionNotice {
                Text(notice).font(.amb(.caption)).foregroundStyle(Amb.primaryText)
            }
            if let err = cos.actionError {
                Text(err).font(.amb(.caption)).foregroundStyle(Amb.destructive)
            }

            Button("Refresh assignment and index status") {
                Task { await cos.refresh(verifyAcl: isManager) }
            }
            .disabled(cos.saving)
            .accessibilityIdentifier("cos.admin.refresh")
        }
    }

    @ViewBuilder private func managerControlsSection(_ cos: ChiefOfStaffModel) -> some View {
        Section("Change Assignment") {
            if workspaceAgents.isEmpty {
                Text("No agents are members of this workspace yet. Add an agent in Members first.")
                    .font(.amb(.caption))
                    .foregroundStyle(.secondary)
            } else {
                #if os(macOS)
                MacIdentitySearch(label: "Find a workspace agent", choices: workspaceAgents.map {
                    MacRecipient(id: $0.npub, name: $0.label, kind: "Agent")
                }, selected: selectedAgentNpub) { selectedAgentNpub = $0 }.accessibilityIdentifier("cos.admin.agentPicker")
                #else
                Picker("Workspace agent", selection: $selectedAgentNpub) {
                    Text("Select an agent…").tag("")
                    ForEach(workspaceAgents) { agent in
                        Text(agent.label).tag(agent.npub)
                    }
                }
                .accessibilityIdentifier("cos.admin.agentPicker")
                #endif

                HStack {
                    Button(cos.assignedAgentNpub == nil ? "Assign Chief of Staff" : "Change Chief of Staff") {
                        let target = selectedAgentNpub
                        guard !target.isEmpty else { return }
                        Task { await cos.saveAssignment(agentNpub: target, scopeIdForSetup: setupScopeId) }
                    }
                    .disabled(cos.saving || selectedAgentNpub.isEmpty || selectedAgentNpub == cos.assignedAgentNpub)
                    .accessibilityIdentifier("cos.admin.save")

                    if cos.assignedAgentNpub != nil {
                        Spacer()
                        Button("Remove", role: .destructive) { confirmRemove = true }
                            .disabled(cos.saving)
                            .accessibilityIdentifier("cos.admin.remove")
                    }
                }
            }
        }
    }

    @ViewBuilder private func statusAndTopicsSection(_ cos: ChiefOfStaffModel) -> some View {
        Section("Topic Index & Schedule Status") {
            LabeledContent("Status", value: cos.statusLabel)
                .accessibilityIdentifier("cos.admin.status")
            if cos.viewerCanAccessCohort {
                Text("Private: you and your Chief of Staff")
                    .font(.amb(.caption).weight(.medium))
                    .accessibilityIdentifier("cos.admin.private")
            }
            ChiefOfStaffTablesStatusRow()

            switch cos.cohortState {
            case .ready(let cohort):
                let status = cohort.jobStatus
                LabeledContent("Topics", value: "\(cohort.applied.topics.filter { !$0.archived }.count)")
                LabeledContent("Evidence links", value: "\(cohort.applied.evidence.count)")
                if let lastSuccess = status.lastSuccessAt {
                    LabeledContent("Last indexed", value: lastSuccess)
                }
                if let err = status.lastError, !err.isEmpty {
                    Text(err).font(.amb(.caption)).foregroundStyle(Amb.destructive)
                }
                Button {
                    model.openChiefOfStaffTopics()
                } label: {
                    Label("Open Topic Reference", systemImage: "books.vertical")
                }
                .accessibilityIdentifier("cos.admin.openTopics")
            case .pendingSetup:
                Text("The assignment is saved, and background topic indexing has not published a snapshot for this assignment epoch yet.")
                    .font(.amb(.caption))
                    .foregroundStyle(.secondary)
            case .indexUnavailable(let why):
                Text(why.message).font(.amb(.caption)).foregroundStyle(Amb.warning)
                    .accessibilityIdentifier("cos.admin.indexUnavailable")
                Text("Reason: \(why.reasonCode)").font(.amb(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                Button("Retry") { Task { await cos.refresh(verifyAcl: false) } }
                    .accessibilityIdentifier("cos.admin.indexRetry")
            case .restricted:
                Text("The living topic ontology is private to the workspace owner and the assigned Chief of Staff agent.")
                    .font(.amb(.caption))
                    .foregroundStyle(.secondary)
            case .error(let message):
                Text(message).font(.amb(.caption)).foregroundStyle(Amb.destructive)
            case .idle, .loading:
                EmptyView()
            }
        }
    }

    private var transparencySection: some View {
        Section("Authority & Privacy") {
            Text("Assigning a Chief of Staff grants no new channel, task, document, or file access. Normal @ mentions continue to work as usual.")
                .font(.amb(.caption))
                .foregroundStyle(.secondary)
            Text("Encryption is deferred in v1 (versioned plaintext envelope). Private topic ontology data is isolated to an owner + assigned agent channel and is never surfaced to ordinary workspace members.")
                .font(.amb(.caption))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Searchable Living Topic Reference

struct ChiefOfStaffTopicsView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore

    private var cos: ChiefOfStaffModel? { model.chiefOfStaffModel(for: workspace) }

    var body: some View {
        Group {
            if let cos {
                content(cos)
            } else {
                ContentUnavailableView("Unlock to view topics", systemImage: "lock.shield")
            }
        }
        .navigationTitle("Chief of Staff Topics")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await cos?.refresh(verifyAcl: false) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("cos.topics.refresh")
            }
        }
        // Opening the screen shows what is stored, then updates in the background; it never restarts a load that is already running.
        .task(id: "\(model.connection?.id ?? ""):\(workspace.id)") {
            await cos?.refresh(verifyAcl: false, force: false)
        }
    }

    @ViewBuilder private func content(_ cos: ChiefOfStaffModel) -> some View {
        switch cos.assignmentState {
        case .idle, .loading:
            ProgressView("Loading Chief of Staff…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsSetup:
            ContentUnavailableView(
                "No Chief of Staff assigned",
                systemImage: "person.badge.shield.checkmark",
                description: Text("A workspace manager can assign an existing workspace agent in Manage Workspace → Chief of Staff.")
            )
        case .error(let msg):
            ContentUnavailableView(
                "Could not verify assignment",
                systemImage: "exclamationmark.triangle",
                description: Text(msg)
            )
        case .ready(let assignment, _, _, _):
            if !assignment.isAssigned {
                ContentUnavailableView(
                    "No Chief of Staff assigned",
                    systemImage: "person.slash",
                    description: Text("Assign a workspace agent in Manage Workspace → Chief of Staff.")
                )
            } else {
                cohortContent(cos, assignment: assignment)
            }
        }
    }

    @ViewBuilder private func cohortContent(_ cos: ChiefOfStaffModel, assignment: ChiefOfStaffAssignment) -> some View {
        switch cos.cohortState {
        case .idle, .loading:
            ProgressView("Loading private topic index…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .restricted:
            ContentUnavailableView(
                "Private Topic Index",
                systemImage: "lock.shield",
                description: Text("This living topic reference is restricted to the workspace owner and the assigned Chief of Staff agent. You can still message the Chief of Staff directly from your own DM shortcut.")
            )
        case .pendingSetup:
            ContentUnavailableView(
                "Assigned · Index setup pending",
                systemImage: "clock.badge.checkmark",
                description: Text("\(assignment.assignedDisplayName ?? "Chief of Staff") is assigned (revision \(assignment.assignmentRevision)), but the background index has not published a snapshot for this assignment yet.")
            )
        case .indexUnavailable(let why):
            VStack(spacing: 12) {
                ContentUnavailableView(why.title, systemImage: "externaldrive.badge.exclamationmark", description: Text(why.message))
                Text("Reason: \(why.reasonCode)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).textSelection(.enabled)
                    .accessibilityIdentifier("cos.topics.reason")
                Button("Retry") { Task { await cos.refresh(verifyAcl: false) } }
                    .accessibilityIdentifier("cos.topics.retry")
                ChiefOfStaffTablesStatusRow().padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .error(let msg):
            VStack(spacing: 12) {
                ContentUnavailableView("Topic index error", systemImage: "exclamationmark.triangle", description: Text(msg))
                Button("Retry") { Task { await cos.refresh(verifyAcl: false) } }
                    .accessibilityIdentifier("cos.topics.retry")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready(let cohort):
            ChiefOfStaffTopicBrowser(cos: cos, assignmentName: assignment.assignedDisplayName ?? "Chief of Staff", cohort: cohort,
                                     viewerNpub: model.connection?.signerNpub ?? "")
        }
    }
}

// MARK: - Topic browser

/// The ready Topics screen. Everything it needs from the index is prepared (`cohort.index`) before it appears, and what depends on the search
/// and filters is computed once per change (`BrowseMemo`), so a redraw for any other reason costs nothing.
struct ChiefOfStaffTopicBrowser: View {
    let cos: ChiefOfStaffModel
    let assignmentName: String
    let cohort: ChiefOfStaffModel.ReadyCohort
    let viewerNpub: String
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var memo = BrowseMemo()

    struct Derived {
        let hierarchy: ChiefOfStaffHierarchy
        let filtered: [ChiefOfStaffTopic]
        let searching: Bool
        let allReview: Bool
    }

    /// Holds the last result for the inputs it was computed from. A reference type so that filling it during `body` does not invalidate the view.
    final class BrowseMemo {
        private var key = ""
        private var value: Derived?
        func derived(_ key: String, _ compute: () -> Derived) -> Derived {
            if key == self.key, let value { return value }
            let next = compute()
            self.key = key; value = next
            return next
        }
    }

    private func derive(_ state: ChiefOfStaffBrowseState) -> Derived {
        let key = [cohort.revision, state.includeArchived ? "1" : "0", state.recentFirst ? "1" : "0", state.query, state.kindFilter, state.platformFilter].joined(separator: "\u{1f}")
        return memo.derived(key) {
            let index = cohort.index
            let browse = ChiefOfStaffOntologyLogic.filterTopics(state.includeArchived ? index.topics : index.topics.filter { !$0.archived }, recentFirst: state.recentFirst)
            let searching = !state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.kindFilter.isEmpty || !state.platformFilter.isEmpty
            let matches = index.search(query: state.query, includeArchived: state.includeArchived)
            let filtered = searching ? ChiefOfStaffOntologyLogic.filterTopics(matches, role: state.kindFilter, platform: state.platformFilter, recentFirst: state.recentFirst) : browse
            return Derived(hierarchy: ChiefOfStaffHierarchy(topics: browse), filtered: filtered, searching: searching,
                           allReview: !browse.isEmpty && browse.allSatisfy { $0.role == "review" })
        }
    }

    var body: some View {
        @Bindable var state = cos.browse
        let derived = derive(state)
        let index = cohort.index
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label(assignmentName, systemImage: "person.badge.shield.checkmark")
                    .font(.amb(.subheadline).weight(.semibold))
                Text(cos.statusLabel)
                    .font(.amb(.caption).weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Amb.muted, in: Capsule())
                freshnessIndicator
                Spacer()
                Text("Private: you and your Chief of Staff · NStack tables · Build \(Self.build)")
                    .font(.amb(.caption2))
                    .foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("cos.topics.build")
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Amb.card)
            Divider()
            panes(state: state, derived: derived, index: index)
        }
        .onChange(of: derived.allReview, initial: true) { _, allReview in
            if allReview, state.section == "products" { state.section = "review" }
        }
    }

    private static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }

    /// Unobtrusive: the index on screen is never replaced by a spinner, only annotated.
    @ViewBuilder private var freshnessIndicator: some View {
        switch cos.freshness {
        case .idle:
            EmptyView()
        case .updating:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Updating…").font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("cos.topics.updating")
        case .failed(let reason):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Amb.warning)
                Text("Showing saved topics. Could not update: \(reason)").font(.amb(.caption2)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                Button("Retry") { Task { await cos.refresh(verifyAcl: false) } }.buttonStyle(.borderless).font(.amb(.caption2))
                    .accessibilityIdentifier("cos.topics.updateRetry")
            }
            .accessibilityIdentifier("cos.topics.updateFailed")
        }
    }

    private func panes(state: ChiefOfStaffBrowseState, derived: Derived, index: ChiefOfStaffTopicIndex) -> some View {
        @Bindable var state = state
        let layout = sizeClass == .compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Search topics, aliases, or evidence…", text: $state.query)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("cos.topics.search")
                    #if os(macOS)
                    Toggle("Archived", isOn: $state.includeArchived)
                        .toggleStyle(.checkbox)
                        .font(.amb(.caption))
                    #else
                    Toggle("Archived", isOn: $state.includeArchived)
                        .font(.amb(.caption))
                    #endif
                }
                .padding(10)
                Divider()
                VStack(spacing: 8) {
                    Picker("Browse", selection: $state.section) {
                        Text("Products").tag("products")
                        Text("Lasting aims").tag("aims")
                        Text("Unplaced / review").tag("review")
                    }.pickerStyle(.menu)
                    HStack {
                        Picker("Kind", selection: $state.kindFilter) {
                            Text("All kinds").tag("")
                            ForEach(ChiefOfStaffTopic.organisationRoles, id: \.self) { Text($0.replacingOccurrences(of: "_", with: " ").capitalized).tag($0) }
                        }
                        Picker("Platform", selection: $state.platformFilter) {
                            Text("All platforms").tag("")
                            ForEach(index.platforms, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    Toggle("Recent meaningful activity first", isOn: $state.recentFirst).font(.amb(.caption))
                    if index.allReview {
                        Text("Organisation is awaiting review or a rebuilt index. Existing topics and evidence remain searchable in Unplaced / review.").font(.amb(.caption)).foregroundStyle(.secondary)
                    }
                }.padding(10)
                ChiefOfStaffTopicTreeList(hierarchy: derived.hierarchy, filtered: derived.filtered, searching: derived.searching,
                                          section: state.section, selectedTopicId: $state.selectedTopicId,
                                          contextHierarchy: index.hierarchy)
            }
            .frame(minWidth: sizeClass == .compact ? 0 : 260, idealWidth: 320, maxWidth: sizeClass == .compact ? .infinity : 400)

            Divider()

            if let topic = state.selectedTopicId.flatMap({ index.topicById[$0] }) {
                ChiefOfStaffTopicDetailView(
                    cos: cos,
                    topic: topic,
                    allTopics: index.topics,
                    hierarchy: index.hierarchy,
                    evidence: index.evidenceByTopic[topic.id] ?? [],
                    evidenceLoading: cos.freshness == .updating,
                    viewerNpub: viewerNpub,
                    onSelectTopic: { state.selectedTopicId = $0 }
                )
                .id(topic.id)
            } else {
                ContentUnavailableView("Select a topic", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// The same accessible tree is exercised by the isolated native rendering regression.
struct ChiefOfStaffTopicTreeList: View {
    let hierarchy: ChiefOfStaffHierarchy
    let filtered: [ChiefOfStaffTopic]
    let searching: Bool
    let section: String
    @Binding var selectedTopicId: String?
    var contextHierarchy: ChiefOfStaffHierarchy? = nil
    @State private var expanded = Set<String>()

    var body: some View {
        List {
            if searching {
                ForEach(filtered) { topic in topicRow(topic, hierarchy: hierarchy, showPath: true) }
            } else {
                let shown = Set(filtered.map(\.id))
                let roots = hierarchy.roots(in: section).filter { shown.contains($0.id) }
                if roots.isEmpty { Text("No topics in this view").foregroundStyle(.secondary) }
                ForEach(roots) { topic in topicBranch(topic, hierarchy: hierarchy, depth: 0) }
            }
        }.accessibilityIdentifier("cos.topic.tree")
    }
    private func topicRow(_ topic: ChiefOfStaffTopic, hierarchy: ChiefOfStaffHierarchy, showPath: Bool) -> some View {
        Button { selectedTopicId = topic.id } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(topic.name).font(.amb(.subheadline).weight(.semibold))
                Text(topic.roleLabel + " · " + topic.classificationLabel).font(.amb(.caption)).foregroundStyle(.secondary)
                if let value = topic.meaningfulActivityAt, let date = ChiefOfStaffContract.parseTimestamp(value) {
                    Text("Activity " + date.formatted(date: .abbreviated, time: .omitted)).font(.amb(.caption2)).foregroundStyle(.secondary)
                }
                if showPath { Text((contextHierarchy ?? hierarchy).path(topic)).font(.amb(.caption2)).foregroundStyle(.secondary) }
                if let reason = hierarchy.reviewReason(topic) { Text(reason).font(.amb(.caption2)).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("cos.topic.\(topic.id)")
    }

    private func topicBranch(_ topic: ChiefOfStaffTopic, hierarchy: ChiefOfStaffHierarchy, depth: Int) -> AnyView {
        let children = hierarchy.children(of: topic.id)
        return AnyView(VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                if !children.isEmpty {
                    Button {
                        if expanded.contains(topic.id) { expanded.remove(topic.id) } else { expanded.insert(topic.id) }
                    } label: { Image(systemName: expanded.contains(topic.id) ? "chevron.down" : "chevron.right") }
                    .buttonStyle(.plain)
                    .accessibilityLabel((expanded.contains(topic.id) ? "Collapse " : "Expand ") + topic.name)
                    .accessibilityIdentifier("cos.topic.expand.\(topic.id)")
                }
                topicRow(topic, hierarchy: hierarchy, showPath: false)
            }
            if expanded.contains(topic.id) {
                ForEach(children.filter { $0.role != "activity" }) { child in
                    topicBranch(child, hierarchy: hierarchy, depth: depth + 1).padding(.leading, 12)
                }
                let activities = children.filter { $0.role == "activity" }
                if !activities.isEmpty {
                    DisclosureGroup("Changes & incidents (\(activities.count))") {
                        ForEach(activities) { child in topicBranch(child, hierarchy: hierarchy, depth: depth + 1) }
                    }.font(.amb(.caption)).padding(.leading, 12).accessibilityIdentifier("cos.topic.activities.\(topic.id)")
                }
            }
        })
    }

}

// MARK: - Topic detail, native evidence drillthrough & durable corrections

private struct ChiefOfStaffTopicDetailView: View {
    @Environment(AppModel.self) private var model
    let cos: ChiefOfStaffModel
    let topic: ChiefOfStaffTopic
    let allTopics: [ChiefOfStaffTopic]
    let hierarchy: ChiefOfStaffHierarchy
    let evidence: [ChiefOfStaffEvidence]
    let evidenceLoading: Bool
    let viewerNpub: String
    let onSelectTopic: (String) -> Void

    @State private var showRename = false
    @State private var renameText = ""
    @State private var showMerge = false
    @State private var mergeTargetId = ""

    private var mergeCandidates: [ChiefOfStaffTopic] {
        allTopics.filter { $0.id != topic.id && !$0.archived }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(topic.name).font(.amb(.title2).weight(.bold))
                        Spacer()
                        Text(topic.roleLabel)
                            .font(.amb(.caption).weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Amb.muted, in: Capsule())
                        if topic.archived {
                            Text("Archived")
                                .font(.amb(.caption).weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Amb.warningBackground, in: Capsule())
                        }
                    }
                    if !topic.aliases.isEmpty {
                        Text("Aliases: " + topic.aliases.joined(separator: ", "))
                            .font(.amb(.caption))
                            .foregroundStyle(.secondary)
                    }
                    if !topic.keywords.isEmpty {
                        // Words that find this topic; the ones the owner set are marked, because a rebuild or weekly review never overwrites them.
                        Text("Keywords: " + topic.keywords.map { $0.ownerCorrected ? "\($0.keyword) (you)" : $0.keyword }.joined(separator: ", "))
                            .font(.amb(.caption))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("chief-of-staff-topic-keywords")
                    }
                    if !topic.description.isEmpty {
                        Text(topic.description).font(.amb(.body))
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(hierarchy.path(topic)).font(.amb(.caption)).foregroundStyle(.secondary)
                    Text(topic.roleLabel + " · " + topic.classificationLabel).font(.amb(.subheadline))
                    if let rationale = topic.classification["rationale"] as? String, !rationale.isEmpty { Text(rationale).font(.amb(.caption)) }
                    provenanceView(topic.classification, title: "Classification evidence")
                    if let parent = topic.organisation.object["broader_provenance"] as? [String: Any] {
                        provenanceView(parent, title: "Home evidence")
                    }
                    if let facets = topic.organisation.object["facet_provenance"] as? [String: [String: Any]] {
                        ForEach(facets.keys.sorted(), id: \.self) { key in
                            if let provenance = facets[key] { provenanceView(provenance, title: key.capitalized + " evidence") }
                        }
                    }
                    ForEach(["purpose", "outcome", "boundaries"], id: \.self) { key in
                        if let value = topic.organisation.object[key] as? String, !value.isEmpty {
                            Text(key.capitalized + ": " + value).font(.amb(.caption))
                        }
                    }
                    Text(topic.meaningfulActivityAt.map { "Meaningful activity: " + $0 } ?? "Meaningful activity unknown").font(.amb(.caption)).foregroundStyle(.secondary)
                    if !topic.platforms.isEmpty { Text("Platforms: " + topic.platforms.joined(separator: ", ")).font(.amb(.caption)) }
                    if topic.lifecycle != "unknown" { Text("Lifecycle: " + topic.lifecycle).font(.amb(.caption)) }
                    if topic.priority != "unknown" { Text("Priority: " + topic.priority).font(.amb(.caption)) }
                    ForEach(Array(topic.relationships.enumerated()), id: \.offset) { _, link in
                        if let targetId = link["target_topic_id"] as? String {
                            let target = allTopics.first { $0.id == targetId }
                            let label = link["type"] as? String == "contributes_to" ? "Contributes to" : (link["type"] as? String == "related" ? "Related" : "Relationship needs review")
                            Button(label + ": " + (target?.name ?? "Unavailable topic")) { onSelectTopic(targetId) }
                                .buttonStyle(.borderless).font(.amb(.caption)).disabled(target == nil)
                            Text(ChiefOfStaffTopic.authorityLabel(link["authority"] as? String ?? "unknown")).font(.amb(.caption)).foregroundStyle(.secondary)
                            provenanceView(link, title: "Relationship evidence")
                        }
                    }
                    if topic.role == "lasting_aim" {
                        Text("A continuing aim. Contribution links describe purpose; they do not establish success.").font(.amb(.caption)).foregroundStyle(.secondary)
                        ForEach(allTopics.filter { candidate in candidate.relationships.contains { ($0["type"] as? String) == "contributes_to" && ($0["target_topic_id"] as? String) == topic.id } }) { contributor in
                            Button(contributor.name) { onSelectTopic(contributor.id) }.buttonStyle(.borderless).font(.amb(.caption))
                            Text(hierarchy.path(contributor)).font(.amb(.caption)).foregroundStyle(.secondary)
                            if let link = contributor.relationships.first(where: { ($0["type"] as? String) == "contributes_to" && ($0["target_topic_id"] as? String) == topic.id }) {
                                provenanceView(link, title: "Contribution evidence")
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Rename") {
                        renameText = topic.name
                        showRename = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(cos.saving)
                    .accessibilityIdentifier("cos.topic.rename")

                    Button("Merge into…") {
                        mergeTargetId = mergeCandidates.first?.id ?? ""
                        showMerge = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(cos.saving || mergeCandidates.isEmpty)
                    .accessibilityIdentifier("cos.topic.merge")

                    Button(topic.archived ? "Unarchive" : "Archive") {
                        let correction = ChiefOfStaffCorrection(
                            kind: "archive_topic",
                            createdByNpub: viewerNpub,
                            topicId: topic.id,
                            archived: !topic.archived
                        )
                        Task { _ = await cos.appendCorrection(correction) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(cos.saving)
                    .accessibilityIdentifier("cos.topic.archive")
                }

                if let err = cos.actionError {
                    Text(err).font(.amb(.caption)).foregroundStyle(Amb.destructive)
                } else if let notice = cos.actionNotice {
                    Text(notice).font(.amb(.caption)).foregroundStyle(Amb.primaryText)
                }

                Divider()

                Text("Supporting Evidence (\(evidence.count))")
                    .font(.amb(.headline))

                if evidence.isEmpty && evidenceLoading {
                    Text("Evidence is still loading…").accessibilityIdentifier("cos.topic.evidenceLoading")
                        .font(.amb(.caption)).foregroundStyle(.secondary)
                } else if evidence.isEmpty {
                    Text("No active supporting evidence for this topic.")
                        .font(.amb(.subheadline))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(evidence) { item in
                        evidenceCard(item)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showRename) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename Topic").font(.amb(.headline))
                TextField("Topic name", text: $renameText).textFieldStyle(.roundedBorder)
                Text("Previous name is retained as an alias and survives future re-indexing.")
                    .font(.amb(.caption)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { showRename = false }
                    Button("Save") {
                        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let correction = ChiefOfStaffCorrection(
                            kind: "rename",
                            createdByNpub: viewerNpub,
                            topicId: topic.id,
                            name: trimmed
                        )
                        showRename = false
                        Task { _ = await cos.appendCorrection(correction) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
        .sheet(isPresented: $showMerge) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Merge “\(topic.name)” into…").font(.amb(.headline))
                Picker("Target topic", selection: $mergeTargetId) {
                    ForEach(mergeCandidates) { candidate in
                        Text(candidate.name).tag(candidate.id)
                    }
                }
                Text("Evidence and aliases move to the target topic and persist across rebuilds.")
                    .font(.amb(.caption)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { showMerge = false }
                    Button("Merge") {
                        guard !mergeTargetId.isEmpty else { return }
                        let correction = ChiefOfStaffCorrection(
                            kind: "merge_topics",
                            createdByNpub: viewerNpub,
                            sourceTopicId: topic.id,
                            targetTopicId: mergeTargetId
                        )
                        showMerge = false
                        Task { _ = await cos.appendCorrection(correction) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(mergeTargetId.isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
        }
    }

    @ViewBuilder private func provenanceView(_ provenance: [String: Any], title: String) -> some View {
        DisclosureGroup(title) {
            VStack(alignment: .leading, spacing: 6) {
                Text(ChiefOfStaffTopic.authorityLabel(provenance["authority"] as? String ?? "unknown")).font(.amb(.caption))
                if let rationale = provenance["rationale"] as? String { Text(rationale).font(.amb(.caption)) }
                let refs = provenance["source_refs"] as? [[String: Any]] ?? []
                if refs.isEmpty { Text("No supporting source supplied").font(.amb(.caption)).foregroundStyle(.secondary) }
                ForEach(Array(refs.enumerated()), id: \.offset) { _, ref in
                    if let id = ref["record_id"] as? String, let type = ref["source_type"] as? String {
                        let existing = evidence.first { $0.recordId == id && $0.sourceType == type }
                        Button(existing?.sourceTitle.isEmpty == false ? existing!.sourceTitle : "Open " + type) {
                            openEvidence(existing ?? ChiefOfStaffEvidence(id: id, topicId: topic.id, sourceType: type, recordId: id,
                                channelId: ref["channel_id"] as? String, threadId: ref["thread_id"] as? String,
                                sourceRevision: ref["source_revision"] as? String))
                        }.buttonStyle(.borderless)
                        .disabled(UUID(uuidString: id) == nil || !ChiefOfStaffContract.sourceTypes.contains(type))
                    } else { Text("Source details unavailable").font(.amb(.caption)).foregroundStyle(.secondary) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.font(.amb(.caption))
    }

    private func evidenceCard(_ item: ChiefOfStaffEvidence) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.sourceType.replacingOccurrences(of: "_", with: " ").capitalized)
                    .font(.amb(.caption2).weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Amb.muted, in: Capsule())
                if item.pinned {
                    Label("Pinned", systemImage: "pin.fill")
                        .font(.amb(.caption2).weight(.semibold))
                        .foregroundStyle(Amb.primaryText)
                }
                if item.status != "active" {
                    Text(item.status.capitalized)
                        .font(.amb(.caption2).weight(.semibold))
                        .foregroundStyle(Amb.warning)
                }
                Spacer()
                Text(String(format: "%.2f", item.score))
                    .font(.amb(.caption2).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(item.sourceTitle.isEmpty ? item.recordId : item.sourceTitle)
                .font(.amb(.subheadline).weight(.semibold))
            if !item.explanation.isEmpty {
                Text(item.explanation)
                    .font(.amb(.footnote))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button {
                    openEvidence(item)
                } label: {
                    Label("Open source", systemImage: "arrow.up.right.square")
                        .font(.amb(.caption).weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(item.status == "deleted" || item.status == "inaccessible")

                if !item.pinned {
                    Button {
                        let c = ChiefOfStaffCorrection(
                            kind: "pin_evidence",
                            createdByNpub: viewerNpub,
                            topicId: topic.id,
                            sourceType: item.sourceType,
                            recordId: item.recordId
                        )
                        Task { _ = await cos.appendCorrection(c) }
                    } label: {
                        Label("Pin", systemImage: "pin")
                            .font(.amb(.caption))
                    }
                    .buttonStyle(.borderless)
                    .disabled(cos.saving)
                }

                Button(role: .destructive) {
                    let c = ChiefOfStaffCorrection(
                        kind: "reject_evidence",
                        createdByNpub: viewerNpub,
                        topicId: topic.id,
                        sourceType: item.sourceType,
                        recordId: item.recordId,
                        reason: "Marked wrong connection by user"
                    )
                    Task { _ = await cos.appendCorrection(c) }
                } label: {
                    Label("Wrong connection", systemImage: "xmark.circle")
                        .font(.amb(.caption))
                }
                .buttonStyle(.borderless)
                .disabled(cos.saving)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border, lineWidth: 1))
    }

    private func openEvidence(_ item: ChiefOfStaffEvidence) {
        switch item.sourceType {
        case "task":
            model.openRecord(kind: "task", id: item.recordId)
        case "doc":
            model.openRecord(kind: "doc", id: item.recordId)
        case "file":
            model.openRecord(kind: "file", id: item.recordId)
        case "thread":
            if let cid = item.channelId {
                model.openInChat(channelId: cid, threadId: item.recordId)
            } else {
                model.openRecord(kind: "thread", id: item.recordId)
            }
        case "message", "audio_note":
            let ref = item.channelId.map { "\($0)#\(item.recordId)" } ?? item.recordId
            model.openRecord(kind: "message", id: ref)
        default:
            break
        }
    }
}
