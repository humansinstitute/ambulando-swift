import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

private func tilde(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

/// Agents > "On this Mac": every agent configured on this computer, each with its own identity, base folder and status, as the
/// device's helper reports them. Rows are real per-agent records; the helper is not a single shared row.
struct MacLocalAgentsSection: View {
    @Environment(MacUI.self) private var ui
    @State private var detail: String?
    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        Section {
            if agent.reachability != .connected {
                VStack(alignment: .leading, spacing: 6) {
                    Text(helperText).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    if let error = agent.lastError { Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
                    HStack {
                        if agent.registrationStatus == .requiresApproval { Button("Open Login Items") { agent.openLoginItems() } }
                        Button(agent.optedIn ? "Retry" : "Turn on local agents") { Task { await agent.turnOn() } }
                            .disabled(agent.busy).accessibilityIdentifier("agents.local.turnOn")
                    }
                }
            }
            ForEach(agent.agents) { row in
                Button { detail = row.id } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").foregroundStyle(Amb.primary).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                            Text(row.baseFolder.map(tilde) ?? "Folders set in its settings")
                                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(1).truncationMode(.middle)
                            Text("\(shortNpub(row.agentNpub)) · \(row.deviceName)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(status(row)).font(.amb(.caption).weight(.semibold)).foregroundStyle(color(row))
                            Text(row.enrolledWorkspaceCount == 0 ? "Not enrolled" : "\(row.enrolledWorkspaceCount) workspace\(row.enrolledWorkspaceCount == 1 ? "" : "s")")
                                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agents.local.\(row.slug)")
            }
        } header: {
            Text(agent.device.map { "On this Mac · \($0.name)" } ?? "On this Mac")
        } footer: {
            Text("Each agent has its own signing key, base folder, model access and workspace enrolments. This device's ID is stored on this Mac and names where each agent runs.")
        }
        .task { agent.activate(); await agent.refresh() }
        .sheet(item: Binding(get: { detail.map { SheetId(id: $0) } }, set: { detail = $0?.id })) { sheet in
            MacLocalAgentDetail(agentId: sheet.id)
        }
    }

    private struct SheetId: Identifiable { let id: String }

    private var helperText: String {
        switch agent.registrationStatus {
        case .requiresApproval: "Allow Ambulando Agent in System Settings > General > Login Items & Extensions so agents also start at login."
        case .notFound: agent.bundleProblem ?? "The agent helper is not part of this app."
        default: agent.bundleProblem ?? (agent.optedIn ? "Starting the agent helper…" : "Agents run in a helper that starts with Ambulando. Turn it on to see and create agents on this Mac.")
        }
    }

    private func status(_ row: LocalAgentSummary) -> String {
        if row.desiredState == .stopped { return "Stopped" }
        switch row.connectionState {
        case .connected: return row.lastError == nil ? "Running" : "Error"
        case .connecting: return "Starting…"
        case .reconnecting: return "Reconnecting…"
        case .offline: return "Offline"
        case .error: return "Error"
        case .stopped: return "Stopped"
        }
    }

    private func color(_ row: LocalAgentSummary) -> Color {
        status(row) == "Running" ? Amb.brandOrange : status(row) == "Error" ? Amb.destructive : Amb.mutedForeground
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
                if let row = agent.selectedAgent {
                    Section {
                        LabeledContent("Name", value: row.name)
                        if let folder = row.baseFolder { LabeledContent("Base folder", value: tilde(folder)) }
                        LabeledContent("Runs on", value: row.deviceName)
                        LabeledContent("Agent key", value: shortNpub(row.agentNpub))
                    }
                }
                MacLocalAgentSettingsSection()
                if agentId != "primary" {
                    Section {
                        Button("Remove agent", role: .destructive) { confirmRemove = true }
                    } footer: { Text("Deletes this agent's keys from this Mac and unsubscribes it. Its base folder and files stay where they are.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(agent.selectedAgent?.name ?? "Agent")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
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
        Button { creating = true } label: { Image(systemName: "plus.circle.fill").font(.amb(.title2)).foregroundStyle(Amb.primary) }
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
                Text("The agent works inside this folder and keeps its private state in a hidden .ambulando-agent folder there. Existing files are never touched.")
                    .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            }
            LabeledContent("Runs on", value: agent.device.map { "\($0.name) (this computer)" } ?? "This computer")
            Text("It gets its own signing key. Next you enrol it in a workspace and choose how it reaches a model.")
                .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
            if agent.reachability != .connected {
                Text("The agent helper is not running. Turn it on from the Agents list first.").font(.amb(.caption)).foregroundStyle(Amb.destructive)
            }
            if let error = agent.lastError { Text(error).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create agent") { Task { if await agent.createAgent(name: name, baseFolder: chosenFolder) { dismiss() } } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Amb.primary)
                    .disabled(slug.isEmpty || agent.busy || agent.reachability != .connected).accessibilityIdentifier("agents.new.create")
            }
        }
        .padding(24).frame(width: 480)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Use folder"
        if panel.runModal() == .OK, let url = panel.url { chosenFolder = url.path }
    }
}
