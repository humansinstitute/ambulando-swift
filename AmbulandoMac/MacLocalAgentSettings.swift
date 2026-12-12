import AppKit
import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI

/// Settings > Local agent: turn the integrated Pi Durable agent on, see its connection and errors, enrol the selected workspace,
/// grant folders and direct internet, choose how it reaches a model, and run a first folder task. Every control reflects state the
/// host persists; nothing here claims inference works until the host reports a real result.
struct MacLocalAgentSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    var showsAgentKey = true
    @State private var modelId = ""
    @State private var apiKey = ""
    @State private var taskPrompt = "List the files in this folder and summarise what it is for."
    @State private var taskFolder = ""

    private var agent: MacLocalAgentBridge { ui.localAgent }

    var body: some View {
        Group {
            if let state = agent.state {
                MacLocalAgentProfileSection(agent: agent).id(state.health.agentNpub)
            }
            statusSection
            if let state = agent.state {
                enrolSection(state)
                foldersSection(state)
                internetSection(state)
                providerSection(state)
                taskSection(state)
            }
        }
        .task { agent.observe(); await agent.refresh() }
        .onDisappear { if !agent.optedIn { agent.stopPolling() } }
    }

    // MARK: Status

    private var statusSection: some View {
        Section {
            if let row = agent.selectedAgent { LabeledContent("Agent", value: row.name) }
            LabeledContent("Status", value: statusText).accessibilityIdentifier("localAgent.status")
            if let state = agent.state {
                if showsAgentKey {
                    MacAgentKeyRow(npub: state.health.agentNpub)
                }
                LabeledContent("Runtime", value: runtimeText(state))
                LabeledContent("Starts at login", value: loginText)
                if let error = state.health.lastError { errorRow(error) }
            }
            if let error = agent.lastError { errorRow(error) }
            if let notice = agent.notice { Text(notice).font(.amb(.caption)).foregroundStyle(.secondary) }
            HStack {
                if agent.registrationStatus == .requiresApproval {
                    Button("Open Login Items") { agent.openLoginItems() }
                }
                if let state = agent.state, state.health.desiredState == .enabled {
                    Button("Stop") { Task { await agent.stop() } }.accessibilityIdentifier("localAgent.stop")
                } else if agent.state != nil {
                    Button("Start") { Task { await agent.start() } }.accessibilityIdentifier("localAgent.start")
                } else if agent.reachability == .connected {
                    Text("Loading this agent…").font(.amb(.caption)).foregroundStyle(.secondary)
                } else {
                    Button(agent.optedIn ? "Retry" : "Turn on local agent") { Task { await agent.turnOn() } }
                        .disabled(agent.busy).accessibilityIdentifier("localAgent.turnOn")
                }
                if agent.optedIn || agent.registrationStatus == .enabled {
                    Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
                }
            }
        } header: { Text("Local agent") } footer: {
            Text("Keeps running after you close the window and reconnects after sleep. Stop keeps it off until you start it again.")
        }
    }

    private var statusText: String {
        if let state = agent.state {
            switch (state.health.desiredState, state.health.connectionState) {
            case (.stopped, _): return "Stopped by you"
            // "Running" is only the helper process and its loop; a workspace is watched only once an enrolment exists, and only a
            // real mention or task proves the path end to end.
            case (_, .connected):
                let n = state.health.enrolledWorkspaceCount
                return n == 0 ? "Helper running, no workspace enrolled" : "Helper running, watching \(n) workspace\(n == 1 ? "" : "s")"
            case (_, .connecting): return "Connecting…"
            case (_, .reconnecting): return "Reconnecting…"
            case (_, .offline): return "Offline, waiting for network"
            case (_, .error): return "Error"
            case (_, .stopped): return "Stopped"
            }
        }
        switch agent.registrationStatus {
        case .requiresApproval: return "Running; allow it in Login Items to start at login"
        case .notFound: return "Helper missing from this build"
        default: break
        }
        switch agent.reachability {
        case .unreachable(let reason): return reason
        case .connected: return "Connected"
        default: return agent.optedIn ? "Starting…" : "Off"
        }
    }

    private var loginText: String {
        switch agent.loginItem {
        case .enabled: "Yes"
        case .requiresApproval: "Waiting for your approval in Login Items"
        case .notRegistered, .notFound: "No"
        default: "Unknown"
        }
    }

    private func runtimeText(_ state: LocalAgentStateSnapshot) -> String {
        guard state.piRuntimeAvailable else { return "Pi Durable runtime missing from this build" }
        // The helper's own build shows whether the running helper is this app's (a stale one keeps its old behaviour).
        let helper = state.health.build.map { "Helper \($0) · " } ?? "Helper (old build) · "
        return helper + "Pi Durable \(state.health.piDurableVersion ?? "?") · Node \(state.health.nodeVersion ?? "?")"
    }

    private func errorRow(_ text: String) -> some View {
        Text(text).font(.amb(.caption)).foregroundStyle(Amb.destructive).textSelection(.enabled)
            .accessibilityIdentifier("localAgent.error")
    }

    // MARK: Enrolment

    @ViewBuilder private func enrolSection(_ state: LocalAgentStateSnapshot) -> some View {
        Section {
            ForEach(state.bindings) { binding in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.workspaces.value.first { $0.id == binding.workspaceId }?.label ?? shortNpub(binding.workspaceId))
                        Text(binding.cursorGap.map { "Missed notifications: \($0)" } ?? (binding.enabled ? "Listening for mentions and assigned tasks" : "Paused"))
                            .font(.amb(.caption)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { Task { await agent.revokeEnrolment(binding.id) } }
                }
            }
            if let workspace = model.selectedWorkspace {
                let enrolled = state.bindings.contains { $0.workspaceId == workspace.id }
                Button(enrolled ? "Re-enrol in \(workspace.label)" : "Enrol in \(workspace.label)") { Task { await agent.enrol(model: model) } }
                    .disabled(agent.busy || !model.isUnlocked || state.health.desiredState != .enabled)
                    .accessibilityIdentifier("localAgent.enrol")
                if let failure = agent.enrolmentError, failure.workspaceId == workspace.id { errorRow(failure.message) }
            }
        } header: { Text("Workspace") } footer: {
            Text("The agent only acts in workspaces you enrol it in, on requests signed by you.")
        }
    }

    // MARK: Folders

    @ViewBuilder private func foldersSection(_ state: LocalAgentStateSnapshot) -> some View {
        Section {
            ForEach(state.folders) { folder in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(fileURLWithPath: folder.path).lastPathComponent)
                        Text(folder.canonicalPath).font(.amb(.caption)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { Task { await agent.setFolders(state.folders.filter { $0.id != folder.id }) } }
                }
            }
            Button("Add folder…") { Task { await agent.chooseFolder() } }.accessibilityIdentifier("localAgent.addFolder")
        } header: { Text("Folders") } footer: {
            Text("The agent reads and edits files only inside these folders.")
        }
    }

    // MARK: Internet

    @ViewBuilder private func internetSection(_ state: LocalAgentStateSnapshot) -> some View {
        Section {
            Picker("Direct internet", selection: Binding(get: { state.health.internetAllowed ? state.internet.mode : .off },
                                                         set: { mode in Task { await agent.setInternet(mode) } })) {
                Text("Off").tag(InternetPermissionMode.off)
                Text("24 hours").tag(InternetPermissionMode.hours24)
                Text("7 days").tag(InternetPermissionMode.days7)
                Text("Always").tag(InternetPermissionMode.always)
            }
            .pickerStyle(.segmented).accessibilityIdentifier("localAgent.internet")
            if state.health.internetAllowed {
                if let expires = state.internet.expiresAt {
                    Text("Allowed until \(expires.formatted(date: .abbreviated, time: .shortened)).").font(.amb(.caption)).foregroundStyle(.secondary)
                } else {
                    Text("Allowed until you turn it off.").font(.amb(.caption)).foregroundStyle(.secondary)
                }
                Button("Revoke now", role: .destructive) { Task { await agent.revokeInternet() } }
            }
        } header: { Text("Internet") } footer: {
            Text("Lets the agent's tools reach the internet while allowed. Revoke stops it immediately.")
        }
    }

    // MARK: Provider

    @ViewBuilder private func providerSection(_ state: LocalAgentStateSnapshot) -> some View {
        let provider = state.provider
        Section {
            Picker("Model access", selection: Binding(get: { provider.mode }, set: { mode in
                var next = provider; next.mode = mode
                if mode == .byoOpenRouter, provider.modelId == ProviderConfiguration.managedDefault.modelId {
                    next.modelId = ProviderConfiguration().modelId
                }
                if mode == .managedTinfoil { next.modelId = ProviderConfiguration.managedDefault.modelId }
                if mode == .byoCLISDK, next.cliKind == nil { next.cliKind = state.installedCLIs.first }
                Task { await agent.setProvider(next) }
            })) {
                Text("My OpenRouter key").tag(ProviderMode.byoOpenRouter)
                Text("Installed CLI").tag(ProviderMode.byoCLISDK)
                Text("Managed Tinfoil (development preview)").tag(ProviderMode.managedTinfoil)
            }
            switch provider.mode {
            case .byoOpenRouter:
                TextField("Model", text: $modelId, prompt: Text(provider.modelId))
                    .onSubmit { saveModel(provider) }.onAppear { if modelId.isEmpty { modelId = provider.modelId } }
                if state.openRouterKeyStored {
                    LabeledContent("API key", value: "Stored in the helper's Keychain")
                    Button("Remove key", role: .destructive) { Task { await agent.clearOpenRouterKey() } }
                } else {
                    SecureField("OpenRouter API key", text: $apiKey)
                    Button("Save key") { let key = apiKey; apiKey = ""; Task { await agent.saveOpenRouterKey(key) } }
                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("localAgent.saveKey")
                }
                Button("Use model") { saveModel(provider) }.disabled(modelId.isEmpty || modelId == provider.modelId)
            case .byoCLISDK:
                if state.installedCLIs.isEmpty {
                    Text("No Claude Code or Codex command was found in ~/.local/bin, /opt/homebrew/bin, /usr/local/bin or ~/.bun/bin.")
                        .font(.amb(.caption)).foregroundStyle(Amb.destructive)
                } else {
                    Picker("CLI", selection: Binding(get: { provider.cliKind ?? state.installedCLIs[0] }, set: { kind in
                        var next = provider; next.cliKind = kind; Task { await agent.setProvider(next) }
                    })) {
                        ForEach(state.installedCLIs, id: \.self) { Text($0 == .claudeCode ? "Claude Code" : "Codex").tag($0) }
                    }
                }
            case .managedTinfoil:
                managedPreview(state)
            }
        } header: { Text("Model access") } footer: {
            Text("Your own key or an installed CLI needs no Ambulando account. Keys stay in this Mac's Keychain.")
        }
    }

    @ViewBuilder private func managedPreview(_ state: LocalAgentStateSnapshot) -> some View {
        Text("Development preview: no checkout. You sign a spending grant for this agent; usage is metered against test credit on your account.")
            .font(.amb(.caption)).foregroundStyle(.secondary)
        LabeledContent("Relay", value: agent.relayOrigin)
        if let status = agent.relayStatus { Text(status).font(.amb(.caption)) }
        if let account = agent.relayAccount {
            LabeledContent("Available credit", value: account.availableDisplay)
            LabeledContent("Relay admission", value: account.admissionState)
            if account.admissionState != "ok" {
                errorRow("The relay will refuse requests (\(account.admissionState)); it needs at least \(account.minimumDisplay ?? "its minimum") available. Test credit has to be allocated to your account; this build does not purchase credit.")
            }
        }
        if let error = agent.relayError { errorRow(error) }
        if state.provider.mode == .managedTinfoil, let grant = state.provider.tinfoilGrantId {
            LabeledContent("Spending grant", value: shortNpub(grant))
        } else {
            errorRow("No spending grant yet.")
        }
        HStack {
            Button("Check relay and balance") { Task { await agent.checkRelay(model: model) } }
            Button("Create 7-day spending grant") { Task { await agent.setUpManagedPreview(model: model, days: 7) } }
                .disabled(agent.busy || !model.isUnlocked).accessibilityIdentifier("localAgent.managedGrant")
        }
    }

    private func saveModel(_ provider: ProviderConfiguration) {
        var next = provider; next.modelId = modelId.trimmingCharacters(in: .whitespaces)
        Task { await agent.setProvider(next) }
    }

    // MARK: First task

    @ViewBuilder private func taskSection(_ state: LocalAgentStateSnapshot) -> some View {
        Section {
            if state.folders.isEmpty {
                Text("Add a folder above to try a first task.").font(.amb(.caption)).foregroundStyle(.secondary)
            } else {
                Picker("Folder", selection: $taskFolder) {
                    ForEach(state.folders) { Text(URL(fileURLWithPath: $0.path).lastPathComponent).tag($0.path) }
                }
                .onAppear { if taskFolder.isEmpty { taskFolder = state.folders[0].path } }
                TextField("What should the agent do?", text: $taskPrompt, axis: .vertical).lineLimit(2...5)
                HStack {
                    Button(agent.taskRunning ? "Running…" : "Run task") { Task { await agent.runTask(prompt: taskPrompt, folder: taskFolder) } }
                        .disabled(agent.taskRunning || taskPrompt.isEmpty || taskFolder.isEmpty || state.health.desiredState != .enabled)
                        .accessibilityIdentifier("localAgent.runTask")
                    if agent.taskRunning { Button("Cancel") { Task { await agent.cancelTask() } } }
                }
            }
            if let job = agent.lastTask ?? state.recentJobs.first(where: { $0.kind == "local" }) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.status.capitalized).font(.amb(.caption).weight(.semibold))
                    if let code = job.errorCode { Text(code).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
                    Text(job.result.isEmpty ? job.transcript.suffix(600).description : job.result).font(.amb(.caption)).textSelection(.enabled)
                }
                .accessibilityIdentifier("localAgent.taskResult")
            }
        } header: { Text("First task") } footer: {
            Text("Runs with the model access chosen above.")
        }
    }
}


private struct MacLocalAgentProfileSection: View {
    let agent: MacLocalAgentBridge
    @State private var draft = LocalAgentProfile()
    @State private var loaded = false
    @State private var saving = false
    @State private var status: String?
    @State private var failed = false

    var body: some View {
        Section {
            if loaded {
                TextField("Name", text: $draft.name).accessibilityIdentifier("localAgent.profile.name")
                TextField("Display name", text: $draft.displayName).accessibilityIdentifier("localAgent.profile.displayName")
                TextField("Avatar URL", text: $draft.picture, prompt: Text("https://…")).accessibilityIdentifier("localAgent.profile.picture")
                TextField("Bio", text: $draft.about, axis: .vertical).lineLimit(2...5).accessibilityIdentifier("localAgent.profile.about")
                Button(saving ? "Saving…" : "Save profile") { Task { await save() } }
                    .disabled(saving).accessibilityIdentifier("localAgent.profile.save")
            } else if failed {
                Button("Retry loading profile") { Task { await load() } }
            } else {
                ProgressView("Loading profile…").controlSize(.small)
            }
            if let status {
                Text(status).font(.amb(.caption))
                    .foregroundStyle(failed ? Color.red : Color.secondary)
                    .accessibilityIdentifier("localAgent.profile.status")
            }
        } header: { Text("Nostr profile") } footer: {
            Text("Saving publishes these fields to public Nostr relays. You can edit them before or after enrolling.")
        }
        .task { await load() }
    }

    private func load() async {
        failed = false
        status = nil
        do {
            draft = try await agent.loadProfile()
            loaded = true
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            let result = try await agent.saveProfile(draft)
            failed = !result.published
            status = result.published ? "Profile saved and published." : "Profile saved on this Mac. No relay confirmed publication. Save again to retry."
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }
}

struct MacAgentKeyRow: View {
    let npub: String
    @State private var feedback: String?

    var body: some View {
        LabeledContent("Agent key") {
            if AmbulandoCore.NostrKeys.isValidNpub(npub) {
                HStack {
                    Text(shortNpub(npub))
                    Button(feedback ?? "Copy Agent Npub") {
                        feedback = Self.copy(npub) ? "Copied" : "Copy failed"
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("localAgent.copyNpub")
                }
            } else {
                Text("Unavailable")
            }
        }
        .onChange(of: npub) { feedback = nil }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                feedback = nil
            } catch { return }
        }
    }

    static func copy(_ npub: String, to pasteboard: NSPasteboard = .general) -> Bool {
        guard AmbulandoCore.NostrKeys.isValidNpub(npub) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(npub, forType: .string)
    }
}
