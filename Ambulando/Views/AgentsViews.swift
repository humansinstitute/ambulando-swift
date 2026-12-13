import AmbulandoCore
import SwiftUI

// Agents (sol Agents section): the workspace's installed agents and what they are doing in the current context, read
// from Tower's materialised records (`/workspace-agents`, `/agent-activities`). Setup discovers agents over
// explicitly advertised HTTPS; session control and pipeline viewer screens remain unavailable here.

struct AgentsSnapshot: Sendable, Equatable {
    var agents: [WorkspaceAgentRecord] = []
    var activity: [AgentActivityRecord] = []
    var channelNames: [String: String] = [:]
    var names: [String: String] = [:]
}

struct AgentsView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var snapshot = LiveQuery<AgentsSnapshot>(initial: AgentsSnapshot())

    #if os(macOS)
    @Environment(MacUI.self) private var ui
    @State private var query = ""
    @State private var tick = Date()
    @State private var tab = MacAgentTab.overview
    #endif
    @State private var showingSetup = false
    @State private var grantPending: String?
    @State private var grantProblem: String?
    private var channelIds: [String] { model.navigation.value.channels(in: model.context).map(\.id) }

    var body: some View {
        #if os(macOS)
        macPage
        #else
        phoneBody
        #endif
    }

    @ViewBuilder private var phoneBody: some View {
        let value = snapshot.value
        // Liveness is evaluated against Tower's clock from each lease deadline, never from a stored `lease_health`.
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        TimelineView(.periodic(from: .now, by: AgentLiveness.refreshInterval)) { _ in
        let now = ServerClock.shared.now(origin: origin)
        let live = value.activity.filter { AgentLiveness.phase($0, now: now).isLive }
        let stale = value.activity.filter { AgentLiveness.phase($0, now: now) == .stopped }
        let recent = value.activity.filter(\.isTerminal)
        List {
            Section("Agents in this workspace") {
                if value.agents.isEmpty {
                    Text(snapshot.loaded ? "No agents are installed in this workspace." : "Loading…").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
                if let grantProblem { Text(grantProblem).font(.amb(.footnote)).foregroundStyle(Amb.destructive) }
                ForEach(value.agents) { agent in
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").foregroundStyle(Amb.primaryText).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.displayName).font(.amb(.subheadline).weight(.semibold))
                            Text(([String(agent.agentNpub.prefix(12)) + "…"] + agent.capabilities.prefix(3)).joined(separator: " · "))
                                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                        }
                        Spacer()
                        let busy = live.contains { $0.agentNpub == agent.agentNpub && AgentLiveness.isWorking($0, now: now) }
                        Text(busy ? "Working" : agent.freshRuntimeVerified == false ? "Setup needed" : "Idle").font(.amb(.caption).weight(.semibold))
                            .foregroundStyle(busy ? Amb.brandOrange : Amb.mutedForeground)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("agent.\(agent.displayName)")
                    if model.isFreshWorkspace {
                        Toggle("Allow this agent to deliver inbox updates", isOn: Binding(get: { agent.inboxUpdatesAllowed }, set: { enabled in
                            grantPending = agent.id; grantProblem = nil
                            Task {
                                do { try await model.setFreshInboxProducer(agent, enabled: enabled, workspace: workspace) }
                                catch { grantProblem = error.localizedDescription }
                                grantPending = nil
                            }
                        })).disabled(grantPending != nil || !model.isUnlocked || agent.freshRuntimeVerified != true && !agent.inboxUpdatesAllowed)
                        Text("Shares your inbox state and notification rules with this agent. Document and message access stays separate.")
                            .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    }

                }
            }
            activitySection("Working now", live, value)
            activitySection("Not responding", stale, value, note: "These agents stopped reporting before finishing.")
            activitySection("Recently finished", Array(recent.prefix(30)), value)
            Section("Not available on \(Device.name)") {
                Label("Pipeline runs and session control are not implemented in this native app. Agent setup uses advertised HTTPS.", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("agents.pipelines.unavailable")
            }
        }
        .groupedList()
        .scrollContentBackground(.hidden)
        }
        .navigationTitle("Agents")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("Add agents") { showingSetup = true }.disabled(!model.isUnlocked) }
        }
        .sheet(isPresented: $showingSetup) { NStackAgentSetupView(workspace: workspace) }
        .refreshable { model.openAgents(workspace, channelIds: channelIds, force: true) }
        .task(id: model.context) { start(); model.openAgents(workspace, channelIds: channelIds) }
    }

    @ViewBuilder private func activitySection(_ title: String, _ rows: [AgentActivityRecord], _ value: AgentsSnapshot, note: String? = nil) -> some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows) { activity in
                    Button { open(activity) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(value.names[activity.agentNpub] ?? "Agent").font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                                Text(stateLabel(activity)).font(.amb(.caption).weight(.semibold)).foregroundStyle(stateColor(activity))
                                Spacer()
                                Text(ChatTime.label(activity.updatedAt)).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            }
                            if let text = activity.label ?? activity.summary {
                                Text(text).font(.amb(.footnote)).foregroundStyle(Amb.foreground).lineLimit(3)
                            }
                            Text("#" + (value.channelNames[activity.channelId] ?? "channel")).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(activity.threadId == nil)
                    .accessibilityIdentifier("activity.\(activity.label ?? activity.activityId)")
                }
            } header: { Text(title) } footer: { if let note { Text(note) } }
        }
    }

    private func stateLabel(_ a: AgentActivityRecord) -> String {
        if let position = a.queuePosition, a.state == "queued" { return "Queued #\(position)" }
        return a.state.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func stateColor(_ a: AgentActivityRecord) -> Color {
        switch a.state {
        case "failed", "cancelled": Amb.warning
        case "completed": Amb.mutedForeground
        default: Amb.brandOrange
        }
    }

    @Environment(\.pushRoute) private var pushRoute

    private func open(_ a: AgentActivityRecord) {
        guard let thread = a.threadId else { return }
        pushRoute(.thread(workspaceId: workspace.id, channelId: a.channelId, threadId: thread))
    }

    private func start() {
        let w = workspace.id, store = store
        let ids = channelIds
        // Every channel of the context is read (the first batch first, the rest in the background).
        let read: [String]? = model.context.isHome ? nil : ids
        snapshot.start(store: store, matches: { ($0.workspaceId == w && [.agents, .channels, .members].contains($0.table)) || $0.table == .profiles }) {
            async let agents = store.reader.workspaceAgents(workspaceId: w)
            async let activity = store.reader.agentActivities(workspaceId: w, channelIds: read)
            async let channels = store.reader.channels(workspaceId: w)
            async let members = store.reader.directoryMembers(workspaceId: w)
            let names = Dictionary(try await members.map { ($0.npub, $0.label) }, uniquingKeysWith: { a, _ in a })
            let viewer = try await store.reader.viewerNpub(workspaceId: w)
            let agentList = try await agents
            var labels = names
            for agent in agentList { labels[agent.agentNpub] = agent.displayName }
            return AgentsSnapshot(agents: agentList, activity: try await activity,
                                  channelNames: Dictionary(try await channels.map { ($0.id, SidebarNavigation.label($0, viewerNpub: viewer, names: names)) }, uniquingKeysWith: { a, _ in a }),
                                  names: labels)
        }
    }
}


/// Shared iPhone/Mac setup; the selected workspace supplies the authoritative app identity.
struct NStackAgentSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    /// A channel the sidebar does not list (the viewer's private Inbox) and the agent to connect to it.
    var presetChannel: (id: String, label: String)? = nil
    var presetAgentNpub: String? = nil
    @State private var connections: [NStackAutopilotConnection] = []
    @State private var connectionId = ""
    @State private var address = ""
    @State private var setup: NStackAgentSetup?
    @State private var selected: Set<String> = []
    @State private var freshChannel = ""
    @State private var freshTarget = ""
    @State private var watching = false
    @State private var allowInbox = false
    @State private var reviews: [CoreEnrollmentReview] = []
    @State private var working = false
    @State private var error: String?
    private func setupError(_ error: Error) -> String {
        if case TowerError.http(let status, _, _) = error {
            if status == 401 || status == 403 { return "Your identity cannot access this workspace or Autopilot. Unlock the intended identity or ask its owner for access, then retry." }
            if status == 404 { return "A required setup route is missing. Ask the operator to activate the updated Tower and Autopilot services, then retry." }
            if status >= 500 { return "A setup service is offline or unavailable. Ask its operator to check the advertised HTTPS service, then retry." }
        }
        return error.localizedDescription
    }
    private func connectionLabel(_ record: NStackAutopilotConnection) -> String {
        [record.display_name ?? "Autopilot", record.installation_id, record.https_endpoint ?? "No HTTPS address"].joined(separator: " · ")
    }
    private var connectionSection: some View {
        Section("Autopilot connection") {
            Picker("Installation", selection: $connectionId) {
                Text("Use workspace connection").tag("")
                ForEach(connections) { record in
                    Text(connectionLabel(record)).tag(record.id)
                }
                Text("Enter an HTTPS address").tag("__manual__")
            }.disabled(working || !reviews.isEmpty)
            TextField("Autopilot HTTPS address", text: $address)
                .disabled(working || !reviews.isEmpty)
                .onChange(of: address) { _, _ in connectionId = "__manual__"; setup = nil; selected = [] }
            Text("The address and installation identity are verified before you select agents.").font(.amb(.footnote))
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("Selected workspace") {
                    Text(workspace.label)
                    Text("Registered app identity: " + workspace.appNpub).font(.amb(.caption)).textSelection(.enabled)
                    Text("Use a stored workspace Autopilot connection or enter its HTTPS address for first-time setup. No Tower configuration change is needed.").font(.amb(.footnote))
                }
                connectionSection
                if let error { Section { Notice(tone: .error, text: error) } }
                if let setup {
                    if model.isFreshWorkspace {
                        Section("Channel connection") {
                            Picker("Channel", selection: $freshChannel) {
                                Text("Choose a channel").tag("")
                                if let presetChannel { Text(presetChannel.label).tag(presetChannel.id) }
                                ForEach(model.navigation.value.groups.flatMap(\.channels)) { channel in Text(channel.name).tag(channel.id) }
                            }
                            Picker("Backend connection in Autopilot", selection: $freshTarget) {
                                Text("Choose a connection").tag("")
                                Text("Create or reuse a private connection").tag("__create__")
                                ForEach(setup.freshTargets) { target in Text(target.origin + " · " + String(target.id.prefix(8))).tag(target.id) }
                            }
                            Toggle("Watch this channel for requests", isOn: $watching)
                            Toggle("Allow selected agents to deliver inbox updates", isOn: $allowInbox)
                            Text("Selected agents become workspace members and can read this channel. Watching listens for authorized requests. Inbox permission shares your inbox state and rules, with no extra access to documents or messages.")
                                .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                            Text("Agent setup currently requires ownership of the channel.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        }
                    }
                    Section("Available agents") {
                        Text("Verified Autopilot: " + setup.endpoint.description).font(.amb(.caption))
                        Text(setup.installationId).font(.amb(.caption)).textSelection(.enabled)
                        if setup.agents.isEmpty { Text("No agents are available to this identity. Ask the Autopilot owner to enable an agent and grant you access.") }
                        ForEach(setup.agents) { agent in
                            Toggle(isOn: Binding(get: { selected.contains(agent.id) }, set: { if $0 { selected.insert(agent.id) } else { selected.remove(agent.id) } })) {
                                VStack(alignment: .leading) { Text(agent.name); Text(agent.description).font(.amb(.caption)) }
                            }.disabled(working || !reviews.isEmpty || model.isFreshWorkspace && !agent.can_instruct)
                        }
                    }
                    Text("Adding over HTTPS selects HTTPS for this installation and keeps existing verified FIPS details.").font(.amb(.footnote))
                    Button(model.isFreshWorkspace ? "Prepare selected agent connections" : "Add selected agents over HTTPS") {
                        working = true; error = nil
                        Task {
                            do {
                                let pending = try await model.installNStackAgents(setup, selected: selected, workspace: workspace, freshChannelId: model.isFreshWorkspace ? freshChannel : nil, freshHostConnectionId: model.isFreshWorkspace ? freshTarget : nil, watching: watching, allowInbox: allowInbox)
                                if pending.isEmpty { dismiss() } else { reviews = pending }
                            }
                            catch { self.error = setupError(error) }
                            working = false
                        }
                    }.disabled(working || !reviews.isEmpty || selected.isEmpty || model.isFreshWorkspace && (freshChannel.isEmpty || freshTarget.isEmpty))
                }
                if let setup, !reviews.isEmpty {
                    Section("Review Autopilot access") {
                        Text("Autopilot can sign requests for this app in this workspace, within the agent’s current access. The watcher targets the selected channel. Inbox permission is separate.")
                            .font(.amb(.footnote))
                        ForEach(reviews) { review in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(review.label).font(.amb(.headline))
                                if let plan = try? review.plan {
                                    LabeledContent("Backend", value: plan["configuration"]?["binding"]?["origin"]?.text ?? "")
                                    LabeledContent("Watching", value: plan["configuration"]?["enabled"]?.flag == true ? "On" : "Off")
                                }
                                Text(review.changes["backend"]?.text ?? "Review the backend connection")
                                    .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                                DisclosureGroup("Technical details") {
                                    Text(String(decoding: review.planJSON, as: UTF8.self)).font(.amb(.caption)).textSelection(.enabled)
                                    Text(review.sha256).font(.amb(.caption)).textSelection(.enabled)
                                }
                            }
                        }
                        Button("Approve Autopilot access") {
                            working = true; error = nil
                            Task {
                                do {
                                    while let review = reviews.first {
                                        try await model.approveFreshAgentEnrollment(setup, review: review)
                                        reviews.removeFirst()
                                    }
                                    dismiss()
                                } catch { self.error = setupError(error) }
                                working = false
                            }
                        }.disabled(working || !model.isUnlocked)
                        Button("Cancel pending review") {
                            working = true; error = nil
                            Task {
                                do { for review in reviews { try await model.cancelFreshAgentEnrollment(review) }; reviews = [] }
                                catch { self.error = setupError(error) }
                                working = false
                            }
                        }.disabled(working)
                    }
                }
                Button(setup == nil ? "Discover available agents" : "Retry discovery") {
                    working = true; error = nil; setup = nil; selected = []
                    Task {
                        do { connections = try await model.nstackAgentConnections(workspace); setup = try await model.discoverNStackAgents(workspace, connectionId: connectionId, address: address); if let setup { reviews = setup.freshPendingReviews; freshTarget = setup.freshTargets.count == 1 ? setup.freshTargets[0].id : setup.freshTargets.isEmpty ? "__create__" : "" }; if freshChannel.isEmpty { freshChannel = presetChannel?.id ?? model.context.channelId ?? "" }; if let presetAgentNpub, let agent = setup?.agents.first(where: { $0.bot_npub == presetAgentNpub }), selected.isEmpty { selected = [agent.id]; watching = true } }
                        catch { self.error = setupError(error) }
                        working = false
                    }
                }.disabled(working || !reviews.isEmpty)
                if working { ProgressView() }
            }
            .navigationTitle("Connect agents")
            .task {
                working = true
                do { connections = try await model.nstackAgentConnections(workspace) }
                catch { self.error = setupError(error) }
                working = false
            }
            .onChange(of: connectionId) { _, _ in setup = nil; selected = [] }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) } }
        }
    }
}

#if os(macOS)
// Keep the roster and detail in one SwiftUI layout tree. Nesting an NSSplitView
// inside the workspace split gives each pane a separate constraint hosting view.
struct MacAgentsColumns<Roster: View, Detail: View>: View {
    @ViewBuilder let roster: () -> Roster
    @ViewBuilder let detail: () -> Detail
    @State private var width: CGFloat = 220
    @GestureState private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { bounds in
            let maximum = max(180, min(268, bounds.size.width - 358))
            HStack(spacing: 0) {
                roster().frame(width: min(maximum, max(180, width + drag)))
                Divider().frame(width: 8).contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global)
                        .updating($drag) { value, offset, _ in offset = value.translation.width }
                        .onEnded { width = min(maximum, max(180, width + $0.translation.width)) })
                    .accessibilityLabel("Agent list width")
                    .accessibilityAdjustableAction { direction in
                        width = min(maximum, max(180, width + (direction == .increment ? 10 : -10)))
                    }
                detail().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

extension AgentsView {
    private var selection: MacAgentSelection.Source? {
        guard let saved = ui.agentSelection, saved.workspace == workspace.id,
              saved.account == model.agentAccount else { return nil }
        return saved.source
    }

    private func select(_ source: MacAgentSelection.Source) {
        tab = .overview
        ui.agentSelection = MacAgentSelection(account: model.agentAccount, workspace: workspace.id, source: source)
    }

    private var accountReady: Bool {
        model.agentAccount != nil && model.agentAccount == ui.accountAgents.account
    }

    private var sample: Bool {
        #if DEBUG
        ui.localAgent.layoutSample
        #else
        false
        #endif
    }

    var macPage: some View {
        let now = ServerClock.shared.now(origin: model.connection.flatMap { try? TowerOrigin($0.origin).description })
        let value = snapshot.value
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Agents").font(.amb(.title2).weight(.semibold)).accessibilityAddTraits(.isHeader).accessibilityIdentifier("agents.title")
                Spacer()
                TextField("Find agent", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 240)
                    .accessibilityIdentifier("agents.search")
                MacCreateAgentButton { id in
                    query = ""
                    select(.local(id))
                }.disabled(ui.localAgent.busy || ui.localAgent.taskRunning)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            MacAgentsColumns {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if accountReady || sample {
                            MacLocalAgentsSection(query: query, selected: selection, select: select)
                            if accountReady {
                                MacAccountAgentsSection(now: tick, query: query, selected: selection, select: select)
                            }
                        }
                        workspaceAgents(value, now: now)
                        Button("All activity") { select(.activity) }
                            .accessibilityIdentifier("agents.allActivity")
                    }.padding(12)
                }
                .disabled(ui.localAgent.busy || ui.localAgent.taskRunning)
            } detail: {
                detail(value, now: now)
                    .id(ui.agentSelection)
                    .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                    .background(Amb.canvas)
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(AgentLiveness.refreshInterval)) }
                catch { return }
                tick = Date()
            }
        }
        .background(Amb.background)
        .navigationTitle("Agents")
        .task(id: model.context) { start(); model.openAgents(workspace, channelIds: channelIds) }
    }

    @ViewBuilder private func detail(_ value: AgentsSnapshot, now: Date) -> some View {
        switch selection {
        case .local(let id) where sample || accountReady:
            if let row = ui.localAgent.agents.first(where: { $0.id == id }),
               sample || ui.accountAgents.linked[id] == row.agentNpub {
                panel(row.name, npub: row.agentNpub, picture: row.picture, value: value, now: now, local: true) {
                    MacLocalAgentDetail(agentId: id, tab: tab)
                }
            } else { placeholder }
        case .account(let id) where accountReady:
            if let row = ui.accountAgents.snapshots.first(where: { $0.id == id }) {
                panel(row.title, npub: NostrKeys.npub(publicKeyHex: row.agent), picture: nil, value: value, now: now) {
                    if tab == .overview { MacAccountAgentDetail(value: row, now: tick) }
                }
            } else { placeholder }
        case .workspace(let id) where !id.isEmpty:
            if let row = value.agents.first(where: { $0.id == id }) {
                panel(row.displayName, npub: row.agentNpub, picture: row.avatarURL, value: value, now: now) {
                    if tab == .overview {
                        LabeledContent("Workspace", value: workspace.label)
                        LabeledContent("Status", value: workspaceStatus(row, value, now))
                    }
                }
            } else { placeholder }
        case .local, .account:
            placeholder
        default:
            if selection == nil && value.activity.isEmpty { placeholder }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Workspace activity").font(.title2.bold())
                        activities(value.activity, value, now)
                    }.padding(20)
                }
            }
        }
    }

    private var placeholder: some View {
        ContentUnavailableView("Select an agent", systemImage: "sparkles",
                               description: Text("Choose an agent to see its details, or use + to create one on this Mac."))
    }

    private func existingChat(_ npub: String?) -> ChannelRecord? {
        guard let npub, let viewer = model.connection?.signerNpub, model.selectedWorkspace?.id == workspace.id else { return nil }
        let groups = model.navigation.value.groups
        return ChiefOfStaffOntologyLogic.findViewerDirectMessage(scopes: groups.map(\.scope),
            channels: groups.flatMap(\.channels), viewerNpub: viewer, agentNpub: npub)
    }

    private func panel<Content: View>(_ name: String, npub: String?, picture: String?, value: AgentsSnapshot,
                                      now: Date, local: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let installed = value.agents.first { $0.agentNpub == npub }
        let activity = value.activity.filter { $0.agentNpub == npub }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let npub, let picture = picture ?? installed?.avatarURL, let url = URL(string: picture), url.scheme?.lowercased() == "https" {
                    PersonAvatar(person: PersonDisplay(npub: npub, name: name, avatarURL: url, nameSource: .nostr), size: 40)
                } else {
                    Image(systemName: "sparkles").foregroundStyle(Amb.primaryText).font(.title2)
                }
                Text(name).font(.amb(.title2).bold()).lineLimit(2)
                Spacer()
                if let channel = existingChat(npub) {
                    Button("Open chat") { model.openInChat(channelId: channel.id) }
                }
            }.padding(.horizontal, 20).padding(.top, 16)
            HStack(spacing: 2) {
                ForEach(MacAgentTab.allCases, id: \.self) { item in
                    if item != .access || local || installed != nil {
                        Button { tab = item } label: {
                            Text(item.rawValue).font(.callout.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 7)
                                .background(tab == item ? Amb.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(tab == item ? Amb.primaryText : Amb.foreground)
                            .accessibilityAddTraits(tab == item ? .isSelected : [])
                            .accessibilityIdentifier("agents.tab.\(item)")
                    }
                }
            }.padding(.horizontal, 12)
            Form {
                content()
                if tab == .activity { activities(activity, value, now) }
                if tab == .advanced && !local, let npub { MacAgentKeyRow(npub: npub) }
                if tab == .access, let installed {
                    Section("Workspace capabilities") {
                        Text(installed.capabilities.isEmpty ? "No capabilities listed." : installed.capabilities.joined(separator: ", "))
                    }
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private func activities(_ rows: [AgentActivityRecord], _ value: AgentsSnapshot, _ now: Date) -> some View {
        let live = rows.filter { AgentLiveness.phase($0, now: now).isLive }
        let finished = Array(rows.filter(\.isTerminal).prefix(12))
        if !live.isEmpty { activityCard("Working now", live, value) }
        if !finished.isEmpty { activityCard("Recently finished", finished, value) }
        if live.isEmpty && finished.isEmpty { Text("No recent activity in this context.").foregroundStyle(.secondary) }
    }

    private func workspaceStatus(_ agent: WorkspaceAgentRecord, _ value: AgentsSnapshot, _ now: Date) -> String {
        if value.activity.contains(where: { $0.agentNpub == agent.agentNpub && AgentLiveness.isWorking($0, now: now) }) { return "Working" }
        return agent.freshRuntimeVerified == false ? "Setup needed" : "Idle"
    }

    private func workspaceAgents(_ value: AgentsSnapshot, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("In this workspace").font(.headline)
            if value.agents.isEmpty && snapshot.loaded {
                Text("No agents installed.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(value.agents.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }) { agent in
                Button { select(.workspace(agent.id)) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(agent.displayName).font(.headline)
                        Text(workspaceStatus(agent, value, now)).font(.caption).foregroundStyle(.secondary)
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(selection == .workspace(agent.id) ? Amb.selectedFill : Amb.card, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("agent.\(agent.displayName)")
            }
        }
    }

    private func activityCard(_ title: String, _ rows: [AgentActivityRecord], _ value: AgentsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, activity in
                    if index > 0 { Divider().padding(.leading, 14) }
                    Button { open(activity) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(value.names[activity.agentNpub] ?? "Agent").font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                                Text(activity.state.replacingOccurrences(of: "_", with: " ").capitalized).font(.amb(.caption).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
                                Spacer()
                                Text(ChatTime.label(activity.updatedAt)).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                            }
                            if let text = activity.label ?? activity.summary { Text(text).font(.amb(.footnote)).foregroundStyle(Amb.foreground).lineLimit(2) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(activity.threadId == nil)
                }
            }
            .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
        }
    }
}
#endif
