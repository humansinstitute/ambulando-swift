import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

private func tilde(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

private struct AgentHomeLink: View {
    @Environment(MacUI.self) private var ui
    let agentId: String
    let path: String
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Private agent storage").font(.caption.bold()).foregroundStyle(.secondary)
            Text(path).textSelection(.enabled).font(.amb(.caption)).fixedSize(horizontal: false, vertical: true)
            Button("Open in Finder") {
                Task {
                    do {
                        try await ui.localAgent.openHome(agentId)
                        failed = false
                    } catch { failed = true }
                }
            }
            if failed { Text("Couldn’t open the agent home. Check the folder and its permissions.") }
        }
    }
}

enum MacAgentTab: String, CaseIterable {
    case overview = "Overview", access = "Access", activity = "Activity", advanced = "Advanced"
}

struct MacAgentSelection: Hashable {
    enum Source: Hashable {
        case encrypted(String), agent(String), local(String), account(String), workspace(String), activity
    }
    let account: String?
    let workspace: String
    let source: Source
}

struct MacLocalAgentsSection: View {
    @Environment(AppModel.self) private var model
    private var visible: [LocalAgentSummary] {
        #if DEBUG
        if agent.layoutSample { return agent.agents }
        #endif
        guard model.agentAccount != nil, ui.accountAgents.account == model.agentAccount else { return [] }
        return agent.agents.filter { ui.accountAgents.linked[$0.id] == $0.agentNpub || ui.accountAgents.unbound[$0.id] == $0.agentNpub }
    }
    @Environment(MacUI.self) private var ui
    let query: String
    let selected: MacAgentSelection.Source?
    let select: (MacAgentSelection.Source) -> Void
    /// The unified roster renders rows itself; this section then shows only helper state.
    var roster: AgentControlDecryptedSnapshot? = nil
    var showsRows = true
    @State private var hovered: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsRows || agent.reachability != .connected || ui.accountAgents.verification != .verified {
                Text(agent.device.map { "On this Mac · \($0.name)" } ?? "On this Mac")
                    .font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            }
            if let account = model.agentAccount { MacPairButton(account: account, roster: roster).id(account) }
            MacAgentDefinitionApprovals()
            MacAgentDefinitionOffer()
            if agent.reachability != .connected { helperCard }
            else if ui.accountAgents.verification == .checking && visible.isEmpty {
                Text("Checking local agents…").font(.caption)
            } else if ui.accountAgents.verification == .unavailable {
                Text("Waiting for the local helper.").font(.caption)
                Button("Retry connection") { ui.accountAgents.requestRefresh() }
            } else if ui.accountAgents.verification == .failed {
                Text("Some local agents could not be verified for this account. Check the signed-in account and helper Keychain access.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Button("Retry verification") { ui.accountAgents.requestRefresh() }
            } else if visible.isEmpty && showsRows { emptyCard }
            if ui.accountAgents.verification == .verified && visible.isEmpty && agent.state == nil && (agent.optedIn || agent.registrationStatus == .enabled) {
                Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
            }
            if !visible.isEmpty && showsRows {
                VStack(spacing: 0) {
                    ForEach(Array(visible.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.deviceName.localizedCaseInsensitiveContains(query) }.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.leading, 60) }
                        if ui.accountAgents.unbound[row.id] == row.agentNpub {
                            VStack(alignment: .leading, spacing: 6) {
                                VStack(alignment: .leading) {
                                    Text(row.name)
                                    if let folder = row.baseFolder { AgentHomeLink(agentId: row.id, path: folder) }
                                }
                                Spacer()
                                Button("Link to my account") {
                                    Task {
                                        await ui.accountAgents.link(row, model: model)
                                        select(.local(row.id))
                                    }
                                }
                            }.padding(12)
                        } else { agentRow(row) }
                    }
                }
                .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
            }
        }
        .task { agent.observe(); await agent.refresh(coalescing: true); ui.accountAgents.requestRefresh() }
        .onChange(of: agent.reachability) { _, value in
            if value == .connected { ui.accountAgents.requestRefresh() }
        }
        .onDisappear { if !agent.optedIn { agent.stopPolling() } }
    }

    private func agentRow(_ row: LocalAgentSummary) -> some View {
        Button { select(.local(row.id)) } label: {
            HStack(alignment: .top, spacing: 12) {
                if let picture = row.picture, let url = URL(string: picture), url.scheme?.lowercased() == "https" {
                    PersonAvatar(person: PersonDisplay(npub: row.agentNpub, name: row.name, avatarURL: url, nameSource: .nostr), size: 36)
                } else {
                    Image(systemName: "sparkles").font(.amb(.body)).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(Amb.primary, in: Circle())
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                    Text(status(row)).font(.caption.bold()).foregroundStyle(color(row))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(selected == .local(row.id) || hovered == row.id ? Amb.selectedFill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? row.id : (hovered == row.id ? nil : hovered) }
        .accessibilityIdentifier("agents.local.\(row.slug)")
    }

    private var emptyCard: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkles").font(.amb(.title2)).foregroundStyle(Amb.primary)
            Text("No agents available for this account on this Mac").font(.amb(.subheadline).weight(.semibold))
            Text("Create one with the purple + above. Each agent gets its own identity and folder.")
                .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(24)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
    }

    private var helperCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(helperTitle).font(.amb(.subheadline).weight(.semibold))
            if let detailText = helperDetail { Text(detailText).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground).fixedSize(horizontal: false, vertical: true) }
            if let error = agent.lastError { Text(error).font(.amb(.footnote)).foregroundStyle(Amb.destructive).fixedSize(horizontal: false, vertical: true) }
            if agent.needsAgentImport {
                Button("Retry previous agent key") { Task { await agent.exchangeAgentKey(userImport: true) } }
                    .disabled(!model.isUnlocked || agent.exchangingKey || agent.busy)
                    .accessibilityIdentifier("agents.local.importKey")
            } else if agent.bundleProblem == nil {
                HStack {
                    if agent.registrationStatus == .requiresApproval { Button("Open Login Items") { agent.openLoginItems() } }
                    Button(agent.optedIn ? "Try again" : "Turn on agents") { Task { await agent.turnOn() } }
                        .buttonStyle(.borderedProminent).tint(Amb.primary).disabled(agent.busy).accessibilityIdentifier("agents.local.turnOn")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
    }

    private var helperTitle: String {
        if agent.bundleProblem != nil { return "Agents can't run in this build" }
        if agent.needsAgentImport { return "Import your previous agent key" }
        return agent.optedIn ? "Starting agents…" : "Agents are off"
    }

    private var helperDetail: String? {
        if let problem = agent.bundleProblem { return problem }
        if agent.needsAgentImport {
            return "Unlock the login Keychain and retry with the original signed helper. Your previous agent key is preserved."
        }
        if agent.registrationStatus == .requiresApproval { return "Allow Ambulando Agent in System Settings > General > Login Items & Extensions to start agents at login." }
        return agent.optedIn ? nil : "Turn on agents to run them on this Mac."
    }

    private func status(_ row: LocalAgentSummary) -> String { row.statusLabel }

    private func color(_ row: LocalAgentSummary) -> Color { MacAgentStatusColor.of(row.statusLabel) }

}

extension LocalAgentSummary {
    var statusLabel: String {
        if desiredState == .stopped { return "Stopped" }
        switch connectionState {
        case .connected: return lastError == nil ? "Running" : "Error"
        case .connecting: return "Starting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        case .error: return "Error"
        case .stopped: return "Helper not running"
        }
    }
}

enum MacAgentStatusColor {
    static func of(_ label: String) -> Color {
        switch label {
        case "Running", "Online", "Working": Amb.success
        case "Error", "Conflict", "Failed": Amb.destructive
        case "Starting", "Reconnecting", "Pending", "Setup needed": Amb.warning
        default: Amb.mutedForeground
        }
    }
}

extension MacUI {
    /// Local helper rows visible for the signed-in account, as unified-roster sources.
    func localAgentSources(account: String?, sample: Bool) -> [(agent: String, source: LocalAgentSource)] {
        guard sample || (account != nil && accountAgents.account == account) else { return [] }
        return localAgent.agents.compactMap { row in
            let linked = sample || accountAgents.linked[row.id] == row.agentNpub
            guard linked || accountAgents.unbound[row.id] == row.agentNpub,
                  let key = AmbulandoCore.NostrKeys.publicKeyHex(npub: row.agentNpub) else { return nil }
            return (key, LocalAgentSource(id: row.id, name: row.name, deviceName: row.deviceName, status: row.statusLabel,
                                          picture: row.picture, linked: linked))
        }
    }
}

/// One rich row per agent public key, filtered and searched locally.
struct MacUnifiedAgentList: View {
    @Environment(MacUI.self) private var ui
    @Environment(AppModel.self) private var model
    let rows: [UnifiedAgent]
    let filter: AgentFilter
    let query: String
    let now: Date
    let selected: String?
    let select: (String) -> Void
    @State private var hovered: String?

    var body: some View {
        let visible = rows.filter { $0.matches(filter) && $0.matches(query: query) }
        VStack(alignment: .leading, spacing: 0) {
            if visible.isEmpty {
                Text(rows.isEmpty ? "No agents yet." : "No agents match.").font(.amb(.footnote))
                    .foregroundStyle(Amb.mutedForeground).padding(12)
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().padding(.leading, 60) }
                rowView(row)
            }
        }
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
    }

    private func rowView(_ row: UnifiedAgent) -> some View {
        let status = row.status(now: now)
        return Button { select(row.id) } label: {
            HStack(alignment: .top, spacing: 12) {
                MacAgentAvatar(id: row.id, name: row.name, picture: row.picture, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground).lineLimit(1)
                    if !status.isEmpty {
                        Text(status).font(.caption.bold()).foregroundStyle(MacAgentStatusColor.of(status))
                    }
                    Text(badges(row)).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                    if let local = row.local, !local.linked,
                       let summary = ui.localAgent.agents.first(where: { $0.id == local.id }) {
                        Button("Link to my account") { Task { await ui.accountAgents.link(summary, model: model); select(row.id) } }
                            .controlSize(.small)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(selected == row.id || hovered == row.id ? Amb.selectedFill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? row.id : (hovered == row.id ? nil : hovered) }
        .accessibilityIdentifier("agents.row.\(row.name)")
    }

    private func badges(_ row: UnifiedAgent) -> String {
        var parts = [String]()
        if row.local != nil { parts.append("This Mac") }
        else if let machine = row.owned?.snapshot.machine, !machine.isEmpty { parts.append(machine) }
        if row.mine { parts.append("Mine") }
        if row.matches(.workspace) { parts.append("Workspace") }
        return parts.joined(separator: " · ")
    }
}

struct MacAgentAvatar: View {
    let id: String
    let name: String
    let picture: String?
    let size: CGFloat

    var body: some View {
        if let picture, let url = URL(string: picture), let npub = AmbulandoCore.NostrKeys.npub(publicKeyHex: id) {
            PersonAvatar(person: PersonDisplay(npub: npub, name: name, avatarURL: url, nameSource: .nostr), size: size)
        } else {
            Image(systemName: "sparkles").font(.amb(.body)).foregroundStyle(.white)
                .frame(width: size, height: size).background(Amb.primary, in: Circle())
        }
    }
}

struct MacLocalAgentDetail: View {
    @Environment(MacUI.self) private var ui
    let agentId: String
    let tab: MacAgentTab
    var maintenance = false
    @State private var confirmRemove = false
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        Group {
            if let row = agent.selectedAgent, row.id == agentId,
               agent.state == nil || agent.state?.health.agentNpub == row.agentNpub {
                if tab == .overview {
                    Section {
                        LabeledContent("Runs on", value: row.deviceName)
                        if let folder = row.baseFolder { AgentHomeLink(agentId: row.id, path: folder) }
                        LabeledContent("Enrolled workspaces", value: String(row.enrolledWorkspaceCount))
                    }
                }
                MacLocalAgentSettingsSection(tab: tab, maintenance: maintenance)
                if tab == .advanced && agentId != "primary" {
                    Section {
                        Button("Delete agent from this Mac", role: .destructive) { confirmRemove = true }
                    } footer: { Text("Deletes this agent's keys from this Mac and unsubscribes it. Its files stay in place. Remove workspace access separately.") }
                }
            } else {
                ProgressView()
            }
        }
        .confirmationDialog("Delete this agent’s keys from this Mac?", isPresented: $confirmRemove) {
            Button("Delete agent from this Mac", role: .destructive) { Task { await agent.removeAgent(agentId) } }
        }
        .task(id: agentId) {
            guard !Task.isCancelled else { return }
            if agent.selectedAgent?.id != agentId { await agent.select(agentId: agentId) }
            else { await agent.refresh() }
        }
    }
}

/// The purple +: a new agent on this computer, with its own identity and base folder.
struct MacCreateAgentButton: View {
    let created: (String) -> Void
    @State private var creating = false
    var body: some View {
        Button { creating = true } label: {
            Image(systemName: "plus").font(.amb(.body).weight(.semibold)).foregroundStyle(.white).frame(width: 30, height: 30).background(Amb.primary, in: Circle())
        }
            .buttonStyle(.plain).help("New agent on this Mac").accessibilityLabel("New agent").accessibilityIdentifier("agents.new")
            .sheet(isPresented: $creating) { MacCreateAgentSheet(created: created) }
    }
}

struct MacCreateAgentSheet: View {
    @Environment(AppModel.self) private var model
    let created: (String) -> Void
    @Environment(MacUI.self) private var ui
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false
    @State private var pending: (id: String, npub: String, linked: Bool, scope: WorkspaceBoundary)?
    @State private var submitting = false
    @State private var problem: String?
    @State private var name = ""
    @State private var provider = "managed"
    @State private var numesModel = ""
    @State private var numesContext = 0
    @State private var pickingModel = false
    private var cli: BYOCLIKind? { BYOCLIKind(rawValue: provider) }
    private var numes: Bool { provider == ProviderMode.byoNumes.rawValue }
    @State private var claudeToken = ""
    private var subscription: String? {
        let token = claudeToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return cli == .claudeCode && !token.isEmpty ? token : nil
    }
    @State private var chosenFolder: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }
    private var slug: String { LocalAgentRegistry.slug(from: name) }
    private var folder: String { chosenFolder.map(tilde) ?? "~/.ambulando/\(slug.isEmpty ? "name" : slug)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New agent on this Mac").font(.amb(.title3).weight(.semibold))
            if reviewing {
                Text("Review access").font(.headline)
                LabeledContent("Name", value: name)
                LabeledContent("Base folder", value: folder)
                LabeledContent("Model access", value: numes ? "Numes · " + numesModel : (cli?.title ?? "Managed"))
                if cli == .claudeCode {
                    LabeledContent("Subscription token", value: subscription == nil ? "Use saved token" : "Save on this Mac")
                }
                if let cli { Text(cli.accessNotice) }
                LabeledContent("Paid by", value: "Owner (you)")
                Text(numes ? "This agent uses your Numes balance." : "Spending starts off. Allow access to your shared credit in Model access.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Enrol in", value: model.selectedWorkspace?.label ?? "Select a workspace")
                Text("The agent can read AGENTS.md and installed skills here. Review trusted authors, folders and internet access in Access after creation.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Name").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    TextField("Socrates", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("agents.new.name")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Model access", selection: $provider) {
                        Text("Managed").tag("managed")
                        Text("Numes").tag(ProviderMode.byoNumes.rawValue)
                        ForEach(BYOCLIKind.allCases, id: \.self) { kind in
                            Text(kind.title).tag(kind.rawValue)

                        }
                    }
                    .onChange(of: cli) { if cli != .claudeCode { claudeToken = "" } }
                    if numes {
                        if ui.accountAgents.numes.mask == nil {
                            RouterKeyControls(numes: true)
                        } else {
                            Button(numesModel.isEmpty ? "Choose a Numes model…" : numesModel) { pickingModel = true }
                                .sheet(isPresented: $pickingModel) {
                                    VStack {
                                        RouterControls(numes: true, currentModel: numesModel) { id, context in
                                            numesModel = id
                                            numesContext = context
                                            pickingModel = false
                                        }
                                        Button("Cancel") { pickingModel = false }
                                    }.padding().frame(width: 520)
                                }
                        }
                    }
                    if cli == .claudeCode {
                        ClaudeSubscriptionField(draft: $claudeToken)
                        Text("Leave blank to reuse your account’s token on this Mac after linking. Entering a token replaces it for all your linked agents.").font(.caption)
                    }
                    if cli != nil { Text("You can choose a custom executable in Model access after creation.").font(.amb(.caption)) }
                    Text("Base folder").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    HStack {
                        Text(folder).font(.amb(.body)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { choose() }
                    }
                    Text("Existing files are preserved. The agent will read AGENTS.md and installed skills here.")
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
            }
            LabeledContent("Runs on", value: agent.device.map { "\($0.name) (this computer)" } ?? "This computer")
            if let problem = agent.bundleProblem { Text(problem).font(.amb(.caption)).foregroundStyle(Amb.destructive).fixedSize(horizontal: false, vertical: true) }
            if let error = problem ?? agent.lastError { Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
            HStack {
                Spacer()
                Button(pending == nil ? "Cancel" : "Close") { claudeToken = ""; dismiss() }.keyboardShortcut(.cancelAction).disabled(agent.busy).accessibilityIdentifier("agents.new.cancel")
                if reviewing && pending == nil { Button("Back") { reviewing = false }.disabled(agent.busy) }
                if !reviewing {
                    Button("Review access") { reviewing = true }.keyboardShortcut(.defaultAction)
                        .disabled(slug.isEmpty || (numes && (numesModel.isEmpty || ui.accountAgents.numes.mask == nil))).accessibilityIdentifier("agents.new.review")
                } else if pending?.linked != false {
                    Button(pending == nil ? "Create and enrol" : "Retry enrolment") {
                        Task { await submit() }
                    }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Amb.primary)
                        .disabled(slug.isEmpty || agent.busy || agent.bundleProblem != nil).accessibilityIdentifier("agents.new.create")
                }
            }
        }
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .padding(24).frame(width: 480).background(Amb.background)
    }

    @MainActor private func submit() async {
        guard !submitting, let scope = model.selectedWorkspaceBoundary else {
            problem = "Select and unlock a workspace first."
            return
        }
        submitting = true
        defer { submitting = false }
        problem = nil
        if pending == nil {
            if agent.reachability != .connected { await agent.turnOn() }
            guard let result = await agent.createAgent(model: model, scope: scope, name: name, baseFolder: chosenFolder,
                cli: cli, claudeToken: subscription, numesModel: numes ? numesModel : nil, numesContext: numesContext) else { return }
            pending = (result.id, result.npub, result.linked, scope)
            claudeToken = ""
            ui.accountAgents.requestRefresh()
            guard result.linked else { problem = agent.lastError; return }
        }
        guard let pending, pending.linked else { return }
        await agent.refresh()
        guard scope == pending.scope, model.selectedWorkspaceBoundary == scope,
              agent.selectedAgentId == pending.id, agent.agentNpub == pending.npub else {
            problem = "Agent created. Return to the original workspace and agent to finish enrolment."
            return
        }
        let confirmed = await agent.enrol(model: model)
        ui.accountAgents.requestRefresh()
        guard model.selectedWorkspaceBoundary == scope, agent.agentNpub == pending.npub,
              confirmed else {
            problem = "Agent created. " + (agent.enrolmentError?.message ?? agent.lastError ?? "Enrolment unconfirmed.")
            return
        }
        created(pending.id)
        dismiss()
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Use folder"
        if panel.runModal() == .OK, let url = panel.url { chosenFolder = url.path }
    }
}

struct MacExecutionButton: View {
    @Environment(AppModel.self) private var model
    @State private var presented = false
    var body: some View {
        Button { presented = true } label: { Image(systemName: "gearshape") }
            .help("Execution settings for this Mac")
            .accessibilityLabel("Execution settings")
            .sheet(isPresented: $presented) { MacExecutionSettings().id(model.selectedWorkspaceBoundary?.id) }
    }
}

private struct MacExecutionSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    @Environment(\.dismiss) private var dismiss
    @State private var limits = AgentCapacity()
    @State private var loadedScope: String?
    @State private var revision: Int64?
    @State private var busy = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Execution on this Mac").font(.title2.bold())
            Form {
                field("Parallel agent jobs", $limits.agents)
                field("Reserved for interactive work", $limits.reserved)
                field("Queued jobs", $limits.queued)
                field("Parallel function jobs", $limits.functions)
                field("Concurrent runs per Routine", $limits.runs)
                Picker("Missed schedules", selection: $limits.missed) {
                    Text("Catch up once").tag("catch_up_once")
                    Text("Catch up all").tag("catch_up_all")
                    Text("Skip").tag("skip")
                }
            }.disabled(busy || revision == nil)
            Text("Agent limits apply across this Mac. Function, Routine and schedule preferences are saved for future use.")
                .font(.callout).foregroundStyle(.secondary)
            if !limits.valid {
                Text("Use positive limits. Reserve zero or more slots and leave at least one for other work.")
            }
            if !message.isEmpty { Text(message) }
            HStack {
                Button("Reload") { Task { await sync(save: false) } }.disabled(busy)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { Task { await sync(save: true) } }
                    .keyboardShortcut(.defaultAction).disabled(busy || revision == nil || !limits.valid)
            }
        }
        .padding(24).frame(width: 440)
        .task(id: model.selectedWorkspaceBoundary?.id) { await sync(save: false) }
    }

    private func field(_ label: String, _ value: Binding<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never)).frame(maxWidth: 110)
    }

    @MainActor private func sync(save: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let expected = save ? revision ?? -1 : 0
        revision = nil
        message = "Checking execution settings…"
        guard let scope = model.selectedWorkspaceBoundary, model.agentAccount != nil,
              !save || loadedScope == scope.id,
              let target = model.personalInboxTarget(workspaceId: scope.workspaceId),
              target.isCurrent, let runtime = target.typed, let host = ui.localAgent.rootClient else {
            message = "Connect the local helper and open a workspace with Routines storage."
            return
        }
        do {
            let device = try await host.device()
            let cache = try await host.capacity()
            if let cache {
                guard cache.scope == scope.id else {
                    message = "Open the workspace used to configure this Mac."
                    return
                }
                if !save { limits = cache.limits }
            }
            guard target.isCurrent, model.selectedWorkspaceBoundary == scope, !Task.isCancelled else { throw CancellationError() }
            let changes = save ? try CoreJSON.parse(JSONEncoder().encode(limits)) : nil
            let row = try await runtime.deviceSettings(id: device.deviceId, name: device.name,
                                                       expected: expected, changes: changes)
            guard target.isCurrent, model.selectedWorkspaceBoundary == scope, !Task.isCancelled else { throw CancellationError() }
            if let row {
                let value = try JSONDecoder().decode(AgentCapacity.self, from: row.canonicalData())
                guard let version = row["row_version"]?.number ?? row["row_version"]?.text.flatMap(Int64.init) else {
                    throw CancellationError()
                }
                let result = try await host.capacity(DeviceCapacity(device: device.deviceId, scope: scope.id,
                                                                    revision: version, limits: value))
                guard result?.limits == value else { throw CancellationError() }
                limits = value
                revision = version
            } else if cache == nil && !save {
                revision = 0
                limits = AgentCapacity()
            } else { throw CancellationError() }
            loadedScope = scope.id
            message = save ? "Saved for \(device.name)." : "Settings for \(device.name)"
        } catch {
            message = "Could not verify settings. Check workspace access and reload before editing."
        }
    }
}

private struct MacPairButton: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let account: String
    let roster: AgentControlDecryptedSnapshot?
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        let bridge = ui.localAgent
        let saved = bridge.controlPlanePairing
        let pairing = MacPairingStatusKind.resolve(
            currentOrigin: model.connection?.origin, currentOwnerNpub: model.connection?.signerNpub,
            localDeviceNpub: bridge.device?.deviceNpub,
            helperConnected: bridge.rootClient != nil && (bridge.controlPlanePairingStatus != nil || saved != nil),
            savedOrigin: saved?.origin, savedOwnerNpub: saved?.ownerNpub,
            syncRunning: bridge.controlPlanePairingStatus?.running, snapshot: roster)
        if let label = pairing.statusLabel { Text(label).font(.caption) }
        if let title = pairing.actionTitle {
            pairButton(title)
        }
        if !status.isEmpty { Text(status).font(.caption) }
    }

    private func pairButton(_ title: String) -> some View {
        Button(busy ? "Pairing…" : title) {
            busy = true
            status = ""
            Task {
                defer { busy = false }
                do {
                    try await pair()
                } catch {
                    if status.isEmpty { status = "Pairing couldn’t be confirmed. Check the account and connection, then retry." }
                }
            }
        }
        .disabled(busy || ui.localAgent.rootClient == nil)
    }

    private func pair() async throws {
        guard let connection = model.connection, let sync = model.sync,
              let host = ui.localAgent.rootClient else { throw IdentityError.locked }
        let checkScope: @MainActor @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard model.agentAccount == account, ui.localAgent.rootClient === host,
                  model.sync?.engine === sync.engine else { throw IdentityError.locked }
        }
        let check: @MainActor @Sendable () throws -> Void = {
            try checkScope()
            guard ui.localAgent.readyForPairing else { throw IdentityError.locked }
        }
        try checkScope()
        let owner = connection.signerNpub
        guard URLComponents(string: connection.origin)?.scheme?.lowercased() == "https",
              let target = try? AgentControlPairing(origin: connection.origin, ownerNpub: owner) else {
            status = "Pairing requires an HTTPS server. HTTP and native .fips connections are unsupported."
            return
        }
        guard let helper = try? await host.pairingStatus() else {
            status = "Can't verify pairing support. Start or update the Agent Host and retry."
            return
        }
        if let saved = helper.saved {
            guard saved.origin == target.origin, saved.ownerNpub == owner else { throw IdentityError.locked }
        }
        let key = try await helper.registerIfCurrent(account: account, engine: sync.engine, current: {
            (model.agentAccount, model.sync?.engine, ui.localAgent.rootClient === host && ui.localAgent.readyForPairing)
        }, device: { try await host.device() }) { device in
            guard let key = device.deviceNpub, key != owner else { throw IdentityError.locked }
            let client = TowerClient(origin: try TowerOrigin(connection.origin),
                transport: PairingTransport(base: sync.transport, check: check), signer: sync.identity)
            let plane = AgentControlPlane(client: client, identity: sync.identity, signerNpub: owner)
            _ = try await plane.pairDevice(deviceNpub: key, metadata: .init(name: device.name, hostVersion: helper.hostVersion))
            return key
        }
        status = "Device registered. Local pairing unconfirmed. Retry to finish."
        try check()
        // A lost response can follow a successful save, even if startup failed.
        _ = try? await host.pairControlPlane(origin: target.origin, ownerNpub: owner, deviceNpub: key)
        try check()
        let result = try await host.pairingStatus()
        try check()
        guard let saved = result.saved, saved.origin == target.origin, saved.ownerNpub == owner,
              try await host.device().deviceNpub == key else { return }
        try check()
        await ui.localAgent.refresh()
        status = ""
    }
}

struct MacAdoptLocalAgentSection: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let localId: String
    let account: String
    @State private var busy = false
    @State private var status = ""
    @State private var isError = false

    private var summary: LocalAgentSummary? {
        ui.localAgent.agents.first { $0.id == localId }
    }

    private var isPairedToCurrentAccount: Bool {
        guard let pairing = ui.localAgent.controlPlanePairing,
              let connection = model.connection,
              URLComponents(string: connection.origin)?.scheme?.lowercased() == "https",
              let target = try? AgentControlPairing(origin: connection.origin, ownerNpub: connection.signerNpub) else {
            return false
        }
        return pairing.origin == target.origin && pairing.ownerNpub == target.ownerNpub
    }

    var body: some View {
        if let summary {
            Section("Encrypted control plane") {
                if let controlPlaneId = summary.controlPlaneAgentId {
                    LabeledContent("Status", value: "Managed on this Mac")
                    LabeledContent("Control-plane ID") {
                        Text(controlPlaneId).font(.amb(.caption)).textSelection(.enabled)
                    }
                    Text("Managed through encrypted NStack agent control. Identity, keys, folder, and history stay on this Mac.")
                        .font(.amb(.caption)).foregroundStyle(.secondary)
                } else if !isPairedToCurrentAccount {
                    Text("Pair this Mac above to adopt this agent into encrypted control-plane management.")
                        .font(.amb(.footnote)).foregroundStyle(.secondary)
                } else {
                    Text("Brings this agent under encrypted control-plane management without changing its identity, keys, folder, or history. After adoption, Mac reboots wait for control-plane sync before resuming.")
                        .font(.amb(.caption)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(busy ? "Adopting…" : "Adopt local agent") {
                        busy = true
                        status = ""
                        isError = false
                        Task {
                            defer { busy = false }
                            do {
                                try await adopt(expectedNpub: summary.agentNpub)
                            } catch {
                                isError = true
                                if status.isEmpty {
                                    status = error.localizedDescription
                                }
                            }
                        }
                    }
                    .disabled(busy || ui.localAgent.rootClient == nil || !ui.localAgent.readyForPairing || !model.isUnlocked)
                    .accessibilityIdentifier("agents.local.adopt.\(summary.slug)")
                }
                if !status.isEmpty {
                    Text(status)
                        .font(.amb(.caption))
                        .foregroundStyle(isError ? Amb.destructive : Amb.success)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func adopt(expectedNpub: String) async throws {
        guard let connection = model.connection, let sync = model.sync,
              let host = ui.localAgent.rootClient else { throw IdentityError.locked }
        let checkScope: @MainActor @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard model.agentAccount == account, ui.localAgent.rootClient === host,
                  model.sync?.engine === sync.engine else { throw IdentityError.locked }
        }
        let check: @MainActor @Sendable () throws -> Void = {
            try checkScope()
            guard ui.localAgent.readyForPairing else { throw IdentityError.locked }
        }
        try check()
        let owner = connection.signerNpub
        guard URLComponents(string: connection.origin)?.scheme?.lowercased() == "https",
              let target = try? AgentControlPairing(origin: connection.origin, ownerNpub: owner) else {
            status = "Adoption requires an HTTPS server. HTTP and native .fips connections are unsupported."
            throw LocalAgentError.message(status)
        }
        let helper: HostPairingStatus
        do {
            helper = try await host.pairingStatus()
        } catch {
            status = "Start or update the Agent Host before adopting this agent."
            throw error
        }
        guard let saved = helper.saved, saved.origin == target.origin, saved.ownerNpub == owner else {
            status = "Pair this Mac with this account first."
            throw LocalAgentError.message(status)
        }
        try check()
        let device = try await host.device()
        guard let deviceNpub = device.deviceNpub, deviceNpub != owner else { throw IdentityError.locked }
        try check()

        let client = TowerClient(
            origin: try TowerOrigin(connection.origin),
            transport: PairingTransport(base: sync.transport, check: check),
            signer: sync.identity
        )
        let plane = AgentControlPlane(client: client, identity: sync.identity, signerNpub: owner)
        let initialSnapshot = try await plane.fetchSnapshot(ownerNpub: owner)
        try check()
        guard initialSnapshot.ownerNpub == owner, initialSnapshot.verificationFailures.isEmpty,
              initialSnapshot.devices.contains(where: { $0.record.deviceNpub == deviceNpub && !$0.record.isRevoked }) else {
            status = "This Mac is not actively paired on NStack. Pair this Mac and retry."
            throw LocalAgentError.message(status)
        }

        // Crash-safe retry: reuse an existing non-removed NStack row with the same agent_npub instead of creating a duplicate.
        let matchingRows = initialSnapshot.agents.filter {
            $0.record.state != .removed && $0.record.agentNpub == expectedNpub
        }
        let registered: AgentControlDecryptedAgent
        if let existing = matchingRows.first {
            guard matchingRows.count == 1 else {
                status = "Multiple control-plane entries exist for this agent identity."
                throw LocalAgentError.message(status)
            }
            guard existing.record.deviceNpub == deviceNpub else {
                status = "This agent identity is already registered on another device."
                throw LocalAgentError.message(status)
            }
            guard existing.effectiveState == .active, existing.originSignerNpub == owner else {
                status = "An unapproved control-plane entry exists for this agent. Approve it before adopting."
                throw LocalAgentError.message(status)
            }
            registered = existing
        } else {
            let newAgentId = UUID().uuidString.lowercased()
            let draft = try await host.prepareControlPlaneAdoption(localAgentId: localId, controlPlaneAgentId: newAgentId)
            try check()
            guard draft.localAgentId == localId,
                  draft.agentNpub == expectedNpub,
                  draft.deviceNpub == deviceNpub,
                  draft.pairing.origin == target.origin,
                  draft.pairing.ownerNpub == owner else {
                throw LocalAgentError.message("Local agent state changed during adoption. Retry.")
            }
            try await plane.createAgent(
                agentId: newAgentId,
                deviceNpub: deviceNpub,
                desired: draft.desired,
                agentNpub: draft.agentNpub,
                state: .active
            )
            status = "Registered on NStack. Local binding unconfirmed — retry Adopt to finish."
            try check()
            let refreshed = try await plane.fetchSnapshot(ownerNpub: owner)
            try check()
            guard refreshed.ownerNpub == owner, refreshed.verificationFailures.isEmpty,
                  let created = refreshed.agents.first(where: {
                      $0.record.agentId == newAgentId &&
                      $0.record.deviceNpub == deviceNpub &&
                      $0.record.agentNpub == expectedNpub &&
                      $0.effectiveState == .active
                  }) else {
                throw LocalAgentError.message("Could not verify the new control-plane entry on NStack. Retry Adopt.")
            }
            registered = created
        }

        try check()
        let commit = ControlPlaneAdoptionCommit(
            localAgentId: localId,
            controlPlaneAgentId: registered.record.agentId,
            origin: target.origin,
            ownerNpub: owner,
            deviceNpub: deviceNpub,
            agentNpub: expectedNpub,
            desiredRev: registered.record.desiredRev,
            eventId: registered.record.desiredSig.id,
            desired: registered.desired
        )
        let updated = try await host.commitControlPlaneAdoption(commit)
        guard updated.id == localId, updated.controlPlaneAgentId == registered.record.agentId else {
            throw LocalAgentError.message("Local adoption binding could not be confirmed. Retry.")
        }
        await ui.localAgent.refresh()
        ui.accountAgents.requestRefresh()
        isError = false
        status = "Adopted into encrypted control plane."
    }
}
