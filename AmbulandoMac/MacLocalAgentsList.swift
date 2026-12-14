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
            Text("Agent home").font(.caption.bold()).foregroundStyle(.secondary)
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
        case local(String), account(String), workspace(String), activity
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
    @State private var hovered: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(agent.device.map { "On this Mac · \($0.name)" } ?? "On this Mac")
                .font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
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
            } else if visible.isEmpty { emptyCard }
            if ui.accountAgents.verification == .verified && visible.isEmpty && agent.state == nil && (agent.optedIn || agent.registrationStatus == .enabled) {
                Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
            }
            if !visible.isEmpty {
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
                Button("Import previous local agent key…") { Task { await agent.exchangeAgentKey(userImport: true) } }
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
            return "Your previous key needs separate Keychain approval. Import it once to keep your agents and credentials."
        }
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

}

struct MacLocalAgentDetail: View {
    @Environment(MacUI.self) private var ui
    let agentId: String
    let tab: MacAgentTab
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
                MacLocalAgentSettingsSection(tab: tab)
                if tab == .advanced && agentId != "primary" {
                    Section {
                        Button("Remove agent", role: .destructive) { confirmRemove = true }
                    } footer: { Text("Deletes this agent's keys from this Mac and unsubscribes it. Its base folder and files stay where they are.") }
                }
            } else {
                ProgressView()
            }
        }
        .confirmationDialog("Remove this agent?", isPresented: $confirmRemove) {
            Button("Remove agent", role: .destructive) { Task { await agent.removeAgent(agentId) } }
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
    let created: (String) -> Void
    @Environment(MacUI.self) private var ui
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing = false
    @State private var name = ""
    @State private var cli: BYOCLIKind?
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
                LabeledContent("Model access", value: cli?.title ?? "Managed")
                if cli != nil { Text("Uses the installed CLI’s sign-in and network access. Keychain access stays blocked.") }
                Text("The agent can read AGENTS.md and installed skills here. Review workspace enrolment, trusted authors, folders and internet access in Access after creation.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Name").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                    TextField("Socrates", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("agents.new.name")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Model access", selection: $cli) {
                        Text("Managed").tag(nil as BYOCLIKind?)
                        ForEach(BYOCLIKind.allCases, id: \.self) { kind in
                            Text(kind.title).tag(Optional(kind))
                                .disabled(CLISDKAdapter.discoverExecutable(for: kind) == nil)
                        }
                    }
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
            if let error = agent.lastError { Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("agents.new.cancel")
                if reviewing { Button("Back") { reviewing = false }.disabled(agent.busy) }
                if !reviewing {
                    Button("Review access") { reviewing = true }.keyboardShortcut(.defaultAction)
                        .disabled(slug.isEmpty).accessibilityIdentifier("agents.new.review")
                } else {
                    Button("Create agent") { Task {
                        if agent.reachability != .connected { await agent.turnOn() }
                        if await agent.createAgent(name: name, baseFolder: chosenFolder, cli: cli) {
                            if let id = agent.selectedAgentId {
                                ui.accountAgents.requestRefresh()
                                created(id)
                            }
                            dismiss()
                        }
                    } }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Amb.primary)
                        .disabled(slug.isEmpty || agent.busy || agent.bundleProblem != nil).accessibilityIdentifier("agents.new.create")
                }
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
