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
extension AgentsView {
    /// The Mac Agents destination: a header with the always-visible purple +, this Mac's agents as readable rows, then the
    /// workspace's shared agents and their recent activity. Nothing here explains implementation.
    @ViewBuilder var macPage: some View {
        let value = snapshot.value
        let origin = model.connection.flatMap { try? TowerOrigin($0.origin).description }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Agents").font(.amb(.title2).weight(.semibold)).accessibilityAddTraits(.isHeader).accessibilityIdentifier("agents.title")
                Spacer()
                MacCreateAgentButton()
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            Divider()
            TimelineView(.periodic(from: .now, by: AgentLiveness.refreshInterval)) { _ in
                let now = ServerClock.shared.now(origin: origin)
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if let account = model.agentAccount {
                            MacAccountAgentsContainer(account: account).id(account)
                        }
                        if !value.agents.isEmpty { workspaceAgents(value, now: now) }
                        let live = value.activity.filter { AgentLiveness.phase($0, now: now).isLive }
                        let finished = Array(value.activity.filter(\.isTerminal).prefix(12))
                        if !live.isEmpty { activityCard("Working now", live, value) }
                        if !finished.isEmpty { activityCard("Recently finished", finished, value) }
                    }
                    .padding(24).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity)
                }
            }
        }
        .background(Amb.background)
        .navigationTitle("Agents")
        .task(id: model.context) { start(); model.openAgents(workspace, channelIds: channelIds) }
    }

    private func workspaceAgents(_ value: AgentsSnapshot, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("In this workspace").font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            VStack(spacing: 0) {
                ForEach(Array(value.agents.enumerated()), id: \.element.id) { index, agent in
                    if index > 0 { Divider().padding(.leading, 56) }
                    let busy = value.activity.contains { $0.agentNpub == agent.agentNpub && AgentLiveness.isWorking($0, now: now) }
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles").foregroundStyle(Amb.primaryText).frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.displayName).font(.amb(.subheadline).weight(.semibold))
                            Text(String(agent.agentNpub.prefix(12)) + "…").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        }
                        Spacer()
                        Text(busy ? "Working" : agent.freshRuntimeVerified == false ? "Setup needed" : "Idle")
                            .font(.amb(.caption).weight(.semibold)).foregroundStyle(busy ? Amb.brandOrange : Amb.mutedForeground)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("agent.\(agent.displayName)")
                }
            }
            .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
            .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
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
