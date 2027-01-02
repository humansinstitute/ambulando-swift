import AmbulandoCore
import SwiftUI

// Agents (sol Agents section): the workspace's installed agents and what they are doing in the current context, read
// from Tower's materialised records (`/workspace-agents`, `/agent-activities`). Setup discovers agents over
// explicitly advertised HTTPS; session control and pipeline viewer screens remain unavailable here.

struct AgentsSnapshot: Sendable, Equatable {
    var memberKeys = Set<String>()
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
    @State private var filter = AgentFilter.all
    @State private var rosterAccount: String?
    @State private var verifiedRoster: AgentControlDecryptedSnapshot?
    @State private var rosterVerifiedAt: Date?
    @State private var rosterFailed = false
    @State private var refreshRequest = 0
    #endif
    @State private var reviewing = false

    @ViewBuilder private var reviewButton: some View {
        if model.isUnlocked, let scope = model.selectedWorkspaceBoundary, scope.workspaceId == workspace.id,
           workspace.ownerNpub == scope.signerNpub,
           let runtime = model.workspaceEntries.first(where: { $0.boundary == scope && $0.enabled })?.runtime,
           let typed = runtime.typedInbox {
            #if os(macOS)
            MacApprovalSummary(scope: scope, typed: typed, store: runtime.store, label: workspace.label)
                .id(scope.id)
            #else
            Button("Agent approvals") { reviewing = true }
                .sheet(isPresented: $reviewing) {
                    RemoteReviewSheet(scope: scope, typed: typed, store: runtime.store, label: workspace.label)
                        .id(scope.id)
                }
            #endif
        }
    }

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
            reviewButton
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
            let directory = try await members
            let keys = Set(directory.compactMap { $0.kind == "agent" ? NostrKeys.publicKeyHex(npub: $0.npub) : nil })
            let names = Dictionary(directory.map { ($0.npub, $0.label) }, uniquingKeysWith: { a, _ in a })
            let viewer = try await store.reader.viewerNpub(workspaceId: w)
            let agentList = try await agents
            var labels = names
            for agent in agentList { labels[agent.agentNpub] = agent.displayName }
            return AgentsSnapshot(memberKeys: keys, agents: agentList, activity: try await activity,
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
    #if os(macOS)
    @State private var setupSearch = ""
    #endif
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
                        #if os(macOS)
                        TextField("Find an available agent", text: $setupSearch)
                        let candidates = GroupDirectory.ranked(setup.agents, query: setupSearch) { [$0.name, String(describing: $0.id)] }
                        #else
                        let candidates = setup.agents
                        #endif
                        ForEach(candidates) { agent in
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

    /// Local, owned and current-workspace agents merged by public key. Local data only.
    private func unifiedRows(_ value: AgentsSnapshot, now: Date) -> [UnifiedAgent] {
        let workspaceRows = value.agents.compactMap { agent -> (agent: String, source: WorkspaceAgentSource)? in
            guard let key = NostrKeys.publicKeyHex(npub: agent.agentNpub) else { return nil }
            return (key, WorkspaceAgentSource(id: agent.id, name: agent.displayName, status: workspaceStatus(agent, value, now),
                                              avatar: agent.avatarURL, capabilities: agent.capabilities))
        }
        return UnifiedAgent.merge(local: ui.localAgentSources(account: model.agentAccount, sample: sample),
                                  owned: accountReady ? ui.accountAgents.entries : [], workspace: workspaceRows, memberKeys: value.memberKeys)
    }

    private func resolve(_ rows: [UnifiedAgent]) -> UnifiedAgent? {
        switch selection {
        case .agent(let id): rows.first { $0.id == id }
        case .local(let id): rows.first { $0.local?.id == id }
        case .account(let id): rows.first { $0.owned?.snapshot.id == id }
        case .workspace(let id): rows.first { $0.workspace?.id == id }
        default: nil
        }
    }

    private struct RosterRequest: Equatable {
        let account: String?
        let engine: ObjectIdentifier?
        let refresh: Int
    }

    private var roster: AgentControlDecryptedSnapshot? {
        guard let account = model.agentAccount, rosterAccount == account else { return nil }
        return verifiedRoster
    }

    private func refreshRoster() async {
        rosterVerifiedAt = nil
        let account = model.agentAccount
        if rosterAccount != account {
            verifiedRoster = nil
            rosterFailed = false
            rosterAccount = account
            if ui.agentSelection?.account != account { ui.agentSelection = nil }
        }
        guard !sample, let account, let connection = model.connection, let sync = model.sync,
              let origin = try? TowerOrigin(connection.origin),
              MacPairingStatusKind.canonicalHTTPSOrigin(connection.origin) != nil else { return }
        let client = TowerClient(origin: origin, transport: sync.transport, signer: sync.identity)
        let plane = AgentControlPlane(client: client, identity: sync.identity, signerNpub: connection.signerNpub)
        func current() -> Bool {
            !Task.isCancelled && model.agentAccount == account && model.sync?.engine === sync.engine
        }
        while current() {
            do {
                let next = try await plane.fetchSnapshot()
                guard current() else { return }
                verifiedRoster = next
                rosterVerifiedAt = Date()
                rosterFailed = false
            } catch {
                guard current() else { return }
                rosterVerifiedAt = nil
                rosterFailed = true
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    @ViewBuilder private func deviceRows(_ rows: [UnifiedAgent]) -> some View {
        if let roster {
            let local = ui.localAgent.device?.deviceNpub
            if !roster.verificationFailures.isEmpty {
                Text("Some records couldn’t be verified. Only verified details are shown.").font(.caption)
            }
            ForEach(AgentControlViewRules.activeDevices(in: roster, localDeviceNpub: local), id: \.record.deviceNpub) { device in
                let key = device.record.deviceNpub
                let agents = AgentControlViewRules.visibleAgents(in: roster, deviceNpub: key,
                    filter: filter, query: query, localDeviceNpub: local,
                    currentWorkspaceId: workspace.id, memberKeys: snapshot.value.memberKeys)
                if !agents.isEmpty || (filter == .all && query.isEmpty) {
                    let name = device.metadata?.name ?? String(key.prefix(14))
                    Text(key == local ? "This Mac · " + name : name).font(.headline)
                    Text(AgentControlViewRules.deviceStatusLabel(device)).font(.caption).foregroundStyle(.secondary)
                    ForEach(agents, id: \.record.agentId) { agent in
                        Button {
                            if key == local, let host = ui.localAgent.agents.first(where: { $0.controlPlaneAgentId == agent.record.agentId }),
                               rows.contains(where: { $0.local?.id == host.id }) {
                                select(.local(host.id))
                            } else { select(.encrypted(agent.record.agentId)) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(agent.desired.name).bold()
                                Text(AgentControlViewRules.agentStatusLabel(agent)).font(.caption)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    var macPage: some View {
        let now = ServerClock.shared.now(origin: model.connection.flatMap { try? TowerOrigin($0.origin).description })
        let value = snapshot.value
        // Keep cached rows visible, but expire pairing authority after two missed polls.
        let currentRoster = rosterVerifiedAt.map { tick.timeIntervalSince($0) < 60 } == true ? roster : nil
        let rows = unifiedRows(value, now: tick)
        let keys = roster.map(AgentControlViewRules.activeAgentKeys) ?? []
        let localKey = ui.localAgent.device?.deviceNpub
        let paired = roster?.devices.contains { $0.record.deviceNpub == localKey && !$0.record.isRevoked } == true
        let localIDs = Set((roster?.agents ?? []).filter {
            paired && $0.record.deviceNpub == localKey && $0.effectiveState != .removed
        }.map { $0.record.agentId })
        let grouped = Set(ui.localAgent.agents.compactMap { host -> String? in
            guard let id = host.controlPlaneAgentId, localIDs.contains(id) else { return nil }
            return host.id
        })
        let remaining = rows.filter { row in
            if let id = row.local?.id { return !grouped.contains(id) }
            return !keys.contains(row.id)
        }
        let current = resolve(rows)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Agents").font(.amb(.title2).weight(.semibold)).accessibilityAddTraits(.isHeader).accessibilityIdentifier("agents.title")
                Spacer()
                Picker("Show", selection: $filter) {
                    ForEach(AgentFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu).fixedSize().accessibilityIdentifier("agents.filter")
                TextField("Find agent", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 240)
                    .accessibilityIdentifier("agents.search")
                MacExecutionButton()
                MacCreateAgentButton { id in
                    query = ""
                    filter = .all
                    select(.local(id))
                }.disabled(ui.localAgent.busy || ui.localAgent.taskRunning)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            reviewButton
            Divider()
            MacAgentsColumns {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.agentAccount != nil && !sample {
                            HStack {
                                Text("Paired devices").bold()
                                Spacer()
                                Button("Refresh") { refreshRequest += 1 }
                            }
                            if rosterAccount == model.agentAccount && rosterFailed {
                                Text(roster == nil ? "Encrypted roster unavailable." : "Refresh failed. Showing the last verified roster.").font(.caption)
                            }
                            deviceRows(rows)
                        }
                        if accountReady || sample {
                            MacLocalAgentsSection(query: query, selected: selection, select: select, roster: currentRoster, showsRows: false)
                        }
                        if !sample, let account = model.agentAccount { MacRemoteAgentsSection(adoptedKeys: keys).id(account) }
                        if ui.accountAgents.unavailable && accountReady && remaining.contains(where: { $0.owned != nil }) {
                            Text("Sync unavailable. Saved changes stay on this Mac until reconnection.")
                                .font(.amb(.caption)).foregroundStyle(.secondary)
                        }
                        if !remaining.isEmpty || roster == nil {
                            MacUnifiedAgentList(rows: remaining, filter: filter, query: query,
                                                now: tick, selected: current?.id) { select(.agent($0)) }
                        }
                        Button("All activity") { select(.activity) }
                            .accessibilityIdentifier("agents.allActivity")
                    }.padding(12)
                }
                .disabled(ui.localAgent.busy || ui.localAgent.taskRunning)
            } detail: {
                detail(current, value, now: now)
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
        .task(id: RosterRequest(account: model.agentAccount, engine: model.sync.map { ObjectIdentifier($0.engine) }, refresh: refreshRequest)) {
            await refreshRoster()
        }
        .task(id: model.context) { start(); model.openAgents(workspace, channelIds: channelIds) }
    }

    @ViewBuilder private func detail(_ row: UnifiedAgent?, _ value: AgentsSnapshot, now: Date) -> some View {
        if case .encrypted(let id) = selection, let roster,
           let agent = roster.agents.first(where: { $0.record.agentId == id && $0.effectiveState != .removed }),
           let device = roster.devices.first(where: { $0.record.deviceNpub == agent.record.deviceNpub && !$0.record.isRevoked }) {
            VStack(alignment: .leading, spacing: 12) {
                Text(agent.desired.name).font(.title2.bold())
                Text(device.metadata?.name ?? device.record.deviceNpub)
                Text(AgentControlViewRules.agentStatusLabel(agent))
                if let about = agent.desired.about { Text(about) }
                if let key = agent.reported?.agentNpub { Text(key).textSelection(.enabled) }
            }.padding(20)
        } else if let row {
            let tabs = row.owned != nil ? [MacAgentTab.overview, .access, .activity, .advanced] : row.sections.compactMap { MacAgentTab(rawValue: $0.rawValue) }
            let shown = tabs.contains(tab) ? tab : .overview
            panel(row, tabs: tabs, shown: shown, value: value, now: now)
        } else if case .activity = selection {
            activityPage(value, now: now)
        } else if selection == nil && !value.activity.isEmpty {
            activityPage(value, now: now)
        } else { placeholder }
    }

    private func activityPage(_ value: AgentsSnapshot, now: Date) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Workspace activity").font(.title2.bold())
                activities(value.activity, value, now)
            }.padding(20)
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

    // Prefer signed management when the home Mac supplies workspace controls.
    private func needsLocalEnrolment(_ row: UnifiedAgent) -> Bool {
        guard let owned = row.owned, owned.hosts.count == 1 else { return false }
        let profile = ui.accountAgents.signedProfiles["runtime-" + owned.agent]
        return profile == nil || (profile?.target.host == owned.snapshot.host && profile?.runtime?.workspaces == nil)
    }

    private func panel(_ row: UnifiedAgent, tabs: [MacAgentTab], shown: MacAgentTab, value: AgentsSnapshot, now: Date) -> some View {
        let npub = NostrKeys.npub(publicKeyHex: row.id)
        let installed = row.workspace.flatMap { source in value.agents.first { $0.id == source.id } }
        let localLinked = row.local?.linked == true
        let localAdopted = row.local.flatMap { local in
            ui.localAgent.agents.first { $0.id == local.id }?.controlPlaneAgentId != nil
        } ?? false
        let status = row.status(now: tick)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                MacAgentAvatar(id: row.id, name: row.name, picture: row.picture, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.amb(.title2).bold()).lineLimit(2)
                    if !status.isEmpty { Text(status).font(.amb(.caption).weight(.semibold)).foregroundStyle(MacAgentStatusColor.of(status)) }
                }
                Spacer()
                if row.owned != nil, shown != .access {
                    Button("Folder access") { tab = .access }
                }
                if let channel = existingChat(npub) {
                    Button("Open chat") { model.openInChat(channelId: channel.id) }
                }
            }.padding(.horizontal, 20).padding(.top, 16)
            HStack(spacing: 2) {
                ForEach(tabs, id: \.self) { item in
                    Button { tab = item } label: {
                        Text(item.rawValue).font(.callout.weight(.medium)).frame(maxWidth: .infinity).padding(.vertical, 7)
                            .background(shown == item ? Amb.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(shown == item ? Amb.primaryText : Amb.foreground)
                        .accessibilityAddTraits(shown == item ? .isSelected : [])
                        .accessibilityIdentifier("agents.tab.\(item)")
                }
            }.padding(.horizontal, 12)
            Form {
                if let local = row.local, (localLinked || localAdopted),
                   row.owned == nil || localAdopted || (shown == .access && needsLocalEnrolment(row)) {
                    MacLocalAgentDetail(agentId: local.id, tab: shown, maintenance: true)
                }
                if shown == .overview {
                    if let local = row.local, !local.linked, !localAdopted {
                        Section("On this Mac") {
                            Text("This agent runs here but is not linked to your account yet. Use Link to my account in the list.")
                                .font(.amb(.footnote))
                        }
                    }
                    if let local = row.local, let account = model.agentAccount {
                        MacAdoptLocalAgentSection(localId: local.id, account: account).id("\(account):\(local.id)")
                    }
                    if let workspace = model.selectedWorkspace, let connection = model.connection,
                       let npub, model.membership?.isAdmin == true {
                        Section("Workspace access") {
                            AgentRemovalButton(workspace: workspace, connection: connection, initial: npub)
                        }
                    }
                    if let owned = row.owned, !localAdopted { MacAccountAgentDetail(entry: owned, now: tick) }
                    if let source = row.workspace {
                        Section("In this workspace") {
                            LabeledContent("Workspace", value: workspace.label)
                            LabeledContent("Status", value: source.status)
                        }
                    }
                }
                if shown == .activity { activities(value.activity.filter { $0.agentNpub == npub }, value, now) }
                if let owned = row.owned, !localAdopted {
                    MacAccountControls(entry: owned, tab: shown, roster: ui.accountAgents, scope: model.agentAccount)
                        .id(owned.snapshot.id)
                    if shown == .advanced {
                        Section("Home Mac") {
                            LabeledContent("Host identifier", value: owned.snapshot.host)
                            Text("Manage credentials, key recovery and helper installation on the home Mac.")
                        }
                    }
                }
                if shown == .access, let installed { workspaceAccess(installed) }
                if shown == .advanced, let npub {
                    MacAgentKeyRow(npub: npub)
                    if let local = row.local, localLinked, !localAdopted, row.owned != nil {
                        DisclosureGroup("Maintenance on this Mac") {
                            MacLocalAgentDetail(agentId: local.id, tab: .advanced, maintenance: true)
                        }
                    }
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
        }
    }

    /// Workspace capabilities are granted by the workspace and its Autopilot connection, not the account profile.
    @ViewBuilder private func workspaceAccess(_ installed: WorkspaceAgentRecord) -> some View {
        Section {
            Text(installed.capabilities.isEmpty ? "No capabilities listed." : installed.capabilities.joined(separator: ", "))
            if model.isFreshWorkspace {
                Toggle("Allow this agent to deliver inbox updates", isOn: Binding(get: { installed.inboxUpdatesAllowed }, set: { enabled in
                    grantPending = installed.id; grantProblem = nil
                    Task {
                        do { try await model.setFreshInboxProducer(installed, enabled: enabled, workspace: workspace) }
                        catch { grantProblem = error.localizedDescription }
                        grantPending = nil
                    }
                })).disabled(grantPending != nil || !model.isUnlocked || installed.freshRuntimeVerified != true && !installed.inboxUpdatesAllowed)
            }
            if let grantProblem { Text(grantProblem).font(.amb(.footnote)).foregroundStyle(Amb.destructive) }
        } header: { Text("Workspace capabilities") } footer: {
            Text("Granted by this workspace and its Autopilot connection. Removing the agent from the workspace removes this access; its account profile is unchanged.")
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

private struct RemoteReviewSheet: View {
    let scope: WorkspaceBoundary
    let typed: TypedInboxRuntime
    let store: LocalStore
    let label: String
    @Environment(\.dismiss) private var dismiss
    @State private var reviews = [RemoteReview]()
    @State private var recovered = Set<String>()
    @State private var problem: String?
    @State private var busy = false
    @State private var feedback = [String: String]()

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(label).font(.headline)
                Spacer()
                Button("Refresh") { Task { await refresh() } }.disabled(busy)
                Button("Done") { dismiss() }
            }
            if busy { ProgressView() }
            if let problem { Text(problem) }
            if reviews.isEmpty && !busy && problem == nil { Text("No agent proposals.") }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(reviews) { review in
                        card(review)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 510, minHeight: 480)
        #endif
        .privacySensitive()
        .task { await refresh() }
    }

    private func card(_ review: RemoteReview) -> some View {
        let s = review.settings
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: s.name).font(.headline)
            if recovered.contains(review.id) {
                Text("Revision \(review.revision) · Setup completed on this Mac")
                Text("The original attempt failed the host policy check.").font(.caption)
            } else {
                Text("Revision \(review.revision) · \(review.action.rawValue)")
            }
            Text("Agent \(review.agent)\nProposed by \(review.proposer)\nMachine \(review.target)")
            Text("Harness \(s.harness.rawValue) · Model \(s.modelId)\nInternet \(s.internet.rawValue)")
            Text("Working folder \(review.workingFolder)")
            ForEach(s.folders, id: \.path) { folder in Text("\(folder.mode.rawValue) · \(folder.path)") }
            Text("Additional instructors")
            if s.instructors.isEmpty { Text("None") }
            ForEach(s.instructors, id: \.self) { Text(verbatim: $0) }
            Text("Instructions").bold()
            Text(verbatim: review.instructions).fixedSize(horizontal: false, vertical: true)
            if !review.reason.isEmpty && !recovered.contains(review.id) { Text(verbatim: review.reason) }
            if review.action == .propose {
                TextField("Changes needed", text: Binding(get: { feedback[review.id] ?? "" }, set: { feedback[review.id] = $0 }))
                HStack {
                    Button("Approve") { decide(review, .approve) }
                    Button("Reject", role: .destructive) { decide(review, .reject) }
                    Button("Request changes") { decide(review, .requestChanges) }
                        .disabled(feedback[review.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else if review.action == .approve {
                Text("Waiting for the target machine.")
                Button("Revoke approval") { decide(review, .revoke) }
            }
        }.disabled(busy)
    }

    private func service() async throws -> RemoteReviewStore {
        guard let owner = try await store.reader.members(workspaceId: scope.workspaceId)
            .first(where: { $0.npub == scope.signerNpub }) else { throw FreshCoreError("owner_unavailable") }
        return try typed.remoteReviews(owner: owner.actorId.lowercased())
    }

    private func decide(_ review: RemoteReview, _ action: RemoteReview.Action) {
        guard !busy else { return }
        busy = true
        Task {
            var failed = false
            do {
                try await service().send(review, action, reason: action == .requestChanges ? feedback[review.id] ?? "" : "")
            } catch { failed = true }
            await refresh()
            if failed { problem = "Decision unconfirmed. Check the current revision before trying again." }
        }
    }

    private func refresh() async {
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let items = try await service().read()
            #if os(macOS)
            recovered = await RemoteClaimJournal.shared.recoveredEvents(items, scope: scope.id)
            #endif
            reviews = items
        }
        catch {
            reviews = []
            problem = "Approvals unavailable. Check connectivity and workspace storage support."
        }
    }
}

#if os(macOS)
private struct MacApprovalSummary: View {
    let scope: WorkspaceBoundary
    let typed: TypedInboxRuntime
    let store: LocalStore
    let label: String
    @State private var showing = false
    @State private var status = "Checking approvals…"
    @State private var legacy = [AgentEdition]()
    @State private var selection: AgentEdition?
    @State private var retiring: AgentEdition?
    @State private var result = ""
    @State private var legacyFailed = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button("Agent approvals") { showing = true }
                Text(status)
                Spacer()
            }
            if legacyFailed { Text("Legacy drafts unavailable.") }
            if !result.isEmpty { Text(result) }
            ForEach(legacy) { draft in
                HStack {
                    Text("Unsigned legacy draft · \(draft.settings.name) · Target \(draft.machineBindingId)")
                        .font(.caption).textSelection(.enabled)
                    Button("Retire draft…") { selection = draft }
                        .disabled(retiring != nil || legacyFailed)
                }
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 8)
        .sheet(isPresented: $showing) {
            RemoteReviewSheet(scope: scope, typed: typed, store: store, label: label)
        }
        .alert("Retire unsigned draft?", isPresented: Binding(
            get: { selection != nil }, set: { if !$0 { selection = nil } }
        ), presenting: selection) { draft in
            Button("Retire draft", role: .destructive) {
                guard retiring == nil else { return }
                retiring = draft
            }
            Button("Cancel", role: .cancel) {}
        } message: { draft in
            Text("\(label) · \(draft.settings.name)\nAgent \(draft.agentId)\nEdition \(draft.id)\nTarget \(draft.machineBindingId)\nHistory stays intact. No agent will be created.")
        }
        .task(id: retiring?.id) {
            guard let draft = retiring else { return }
            defer { retiring = nil }
            result = "Checking draft…"
            do {
                try await typed.agentWorkspaceTables(ownerActorId: draft.meta.ownerId).retireLegacyDraft(draft)
                legacy.removeAll { $0.id == draft.id }
                result = "Draft retired. A new signed proposal needs separate approval."
            } catch {
                legacyFailed = true
                result = "Retirement unconfirmed. Check the refreshed draft list before retrying."
            }
        }
        .task(id: showing || retiring != nil) {
            while !showing && retiring == nil && !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func refresh() async {
        do {
            guard let member = try await store.reader.members(workspaceId: scope.workspaceId)
                .first(where: { $0.npub == scope.signerNpub }) else { throw FreshCoreError("owner_unavailable") }
            let owner = member.actorId.lowercased()
            do {
                let rows = try await typed.agentWorkspaceTables(ownerActorId: owner).rows(strictHistory: true)
                try Task.checkCancellation()
                legacy = rows.legacyDrafts(owner: owner).filter { $0.homeWorkspaceId == scope.workspaceId }
                legacyFailed = false
            } catch {
                if Task.isCancelled { return }
                legacyFailed = true
            }
            let reviews = try await typed.remoteReviews(owner: owner).read()
            try Task.checkCancellation()
            let count = reviews.filter { $0.action == .propose }.count
            status = count == 0 ? "No remote drafts waiting" : "\(count) awaiting your approval"
        } catch {
            if !Task.isCancelled { status = "Remote approvals unavailable" }
        }
    }
}
#endif
