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
            Text(path).textSelection(.enabled).font(.amb(.caption))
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

/// Agents > "On this Mac": every agent configured on this computer as a readable row (name, device, status, base folder). A row
/// opens that agent's own configuration. Rows are real per-agent records, not one shared host.
struct MacLocalAgentsSection: View {
    @Environment(AppModel.self) private var model
    private var visible: [LocalAgentSummary] {
        #if DEBUG
        if agent.layoutSample { return agent.agents }
        #endif
        guard model.agentAccount != nil, ui.accountAgents.account == model.agentAccount else { return [] }
        return agent.agents.filter { ui.accountAgents.linked.contains($0.id) || ui.accountAgents.unbound.contains($0.id) }
    }
    @Environment(MacUI.self) private var ui
    @State private var detail: String?
    @State private var hovered: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(agent.device.map { "On this Mac · \($0.name)" } ?? "On this Mac")
                .font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
            if agent.reachability != .connected { helperCard }
            else if visible.isEmpty { emptyCard }
            if !visible.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.leading, 60) }
                        if ui.accountAgents.unbound.contains(row.id) {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(row.name)
                                    if let folder = row.baseFolder { AgentHomeLink(agentId: row.id, path: folder) }
                                }
                                Spacer()
                                Button("Link to my account") { Task { await ui.accountAgents.link(row, model: model) } }
                            }.padding(12)
                        } else { agentRow(row) }
                    }
                }
                .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
            }
        }
        .task { agent.observe(); await agent.refresh() }
        .sheet(item: Binding(get: { detail.map { SheetId(id: $0) } }, set: { detail = $0?.id })) { sheet in
            MacLocalAgentDetail(agentId: sheet.id)
        }
    }

    private struct SheetId: Identifiable { let id: String }

    private func agentRow(_ row: LocalAgentSummary) -> some View {
        Button { detail = row.id } label: {
            HStack(alignment: .top, spacing: 12) {
                if let picture = row.picture, let url = URL(string: picture), url.scheme?.lowercased() == "https" {
                    PersonAvatar(person: PersonDisplay(npub: row.agentNpub, name: row.name, avatarURL: url, nameSource: .nostr), size: 36)
                } else {
                    Image(systemName: "sparkles").font(.amb(.body)).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(Amb.primary, in: Circle())
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                    Label(row.deviceName, systemImage: "desktopcomputer").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    Label(row.baseFolder.map(tilde) ?? "No base folder yet", systemImage: "folder")
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(status(row)).font(.amb(.caption).weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 2)
                        .foregroundStyle(color(row)).background(background(row), in: Capsule())
                    Text(row.enrolledWorkspaceCount == 0 ? "Not enrolled" : "\(row.enrolledWorkspaceCount) workspace\(row.enrolledWorkspaceCount == 1 ? "" : "s")")
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                }
                Image(systemName: "chevron.right").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).padding(.top, 10)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(hovered == row.id ? Amb.selectedFill : Color.clear)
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
            if agent.bundleProblem == nil {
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
        return agent.optedIn ? "Starting agents…" : "Agents are off"
    }

    private var helperDetail: String? {
        if let problem = agent.bundleProblem { return problem }
        if agent.registrationStatus == .requiresApproval { return "Allow Ambulando Agent in System Settings > General > Login Items & Extensions to start agents at login." }
        return agent.optedIn ? nil : "Turn on agents to run them on this Mac."
    }

    private func status(_ row: LocalAgentSummary) -> String {
        if row.desiredState == .stopped { return "Stopped" }
        switch row.connectionState {
        case .connected: return row.lastError == nil ? "Running" : "Error"
        case .connecting: return "Starting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        case .error: return "Error"
        case .stopped: return "Stopped"
        }
    }

    private func color(_ row: LocalAgentSummary) -> Color {
        switch status(row) { case "Running": Amb.success; case "Error": Amb.destructive; case "Starting", "Reconnecting": Amb.warning; default: Amb.mutedForeground }
    }

    private func background(_ row: LocalAgentSummary) -> Color {
        switch status(row) { case "Running": Amb.successBackground; case "Error": Amb.destructiveBackground; case "Starting", "Reconnecting": Amb.warningBackground; default: Amb.selectedFill }
    }
}

/// One agent's setup: the same controls as Settings > Local agent, addressed to this agent.
struct MacLocalAgentDetail: View {
    @Environment(MacUI.self) private var ui
    @Environment(\.dismiss) private var dismiss
    let agentId: String
    @State private var confirmRemove = false
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        NavigationStack {
            Form {
                if let row = agent.selectedAgent, row.id == agentId {
                    Section {
                        LabeledContent("Name", value: row.name)
                        if let folder = row.baseFolder { LabeledContent("Agent home") { AgentHomeLink(agentId: row.id, path: folder) } }
                        LabeledContent("Runs on", value: row.deviceName)
                        MacAgentKeyRow(npub: row.agentNpub)
                    }
                }
                if (agent.selectedAgentId ?? "primary") == agentId {
                    MacLocalAgentSettingsSection(showsAgentKey: agent.selectedAgent == nil)
                }
                if agentId != "primary" {
                    Section {
                        Button("Remove agent", role: .destructive) { confirmRemove = true }
                    } footer: { Text("Deletes this agent's keys from this Mac and unsubscribes it. Its base folder and files stay where they are.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(agent.selectedAgent?.name ?? "Agent")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("agents.detail.done") } }
            .confirmationDialog("Remove this agent?", isPresented: $confirmRemove) {
                Button("Remove agent", role: .destructive) { Task { await agent.removeAgent(agentId); dismiss() } }
            }
        }
        .frame(minWidth: 560, minHeight: 640)
        .task { await agent.select(agentId: agentId) }
    }
}

/// The purple +: a new agent on this computer, with its own identity and base folder.
struct MacCreateAgentButton: View {
    @Environment(MacUI.self) private var ui
    @State private var creating = false
    var body: some View {
        Button { creating = true } label: {
            Image(systemName: "plus").font(.amb(.body).weight(.semibold)).foregroundStyle(.white).frame(width: 30, height: 30).background(Amb.primary, in: Circle())
        }
            .buttonStyle(.plain).help("New agent on this Mac").accessibilityLabel("New agent").accessibilityIdentifier("agents.new")
            .sheet(isPresented: $creating) { MacCreateAgentSheet() }
    }
}

struct MacCreateAgentSheet: View {
    @Environment(MacUI.self) private var ui
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var chosenFolder: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }
    private var slug: String { LocalAgentRegistry.slug(from: name) }
    private var folder: String { chosenFolder.map(tilde) ?? "~/.ambulando/\(slug.isEmpty ? "name" : slug)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New agent on this Mac").font(.amb(.title3).weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text("Name").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                TextField("Socrates", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("agents.new.name")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Base folder").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                HStack {
                    Text(folder).font(.amb(.body)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { choose() }
                }
                Text("Existing files are preserved. The agent will read AGENTS.md and installed skills here.")
                    .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            }
            LabeledContent("Runs on", value: agent.device.map { "\($0.name) (this computer)" } ?? "This computer")
            if let problem = agent.bundleProblem { Text(problem).font(.amb(.caption)).foregroundStyle(Amb.destructive).fixedSize(horizontal: false, vertical: true) }
            if let error = agent.lastError { Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("agents.new.cancel")
                Button("Create agent") { Task {
                    if agent.reachability != .connected { await agent.turnOn() }
                    if await agent.createAgent(name: name, baseFolder: chosenFolder) { dismiss() }
                } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Amb.primary)
                    .disabled(slug.isEmpty || agent.busy || agent.bundleProblem != nil).accessibilityIdentifier("agents.new.create")
            }
        }
        .padding(24).frame(width: 480).background(Amb.background)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Use folder"
        if panel.runModal() == .OK, let url = panel.url { chosenFolder = url.path }
    }
}
