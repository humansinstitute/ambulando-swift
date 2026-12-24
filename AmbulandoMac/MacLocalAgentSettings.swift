import AppKit
import AmbulandoCore
import AmbulandoLocalAgent
import SwiftUI
import UniformTypeIdentifiers

/// Settings > Local agent: turn the integrated Pi Durable agent on, see its connection and errors, enrol the selected workspace,
/// grant folders and direct internet, choose how it reaches a model, and run a first folder task. Every control reflects state the
/// host persists; nothing here claims inference works until the host reports a real result.
struct MacLocalAgentSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui
    let tab: MacAgentTab
    var maintenance = false
    @State private var confirmRouter = false
    @State private var managedModels: [String]?
    @State private var catalogueError: String?
    @State private var catalogueRefresh = 0
    @State private var taskPrompt = "List the files in this folder and summarise what it is for."
    @State private var taskFolder = ""

    private var agent: MacLocalAgentBridge { ui.localAgent }

    private var canManage: Bool {
        #if DEBUG
        if agent.layoutSample { return true }
        #endif
        guard let account = model.agentAccount, ui.accountAgents.account == account else { return false }
        guard let row = agent.selectedAgent else { return agent.state == nil }
        return ui.accountAgents.linked[row.id] == row.agentNpub && agent.state?.health.agentNpub == row.agentNpub
    }

    var body: some View {
        if canManage, maintenance, let state = agent.state {
            if !state.bindings.contains(where: { $0.enabled }) {
                enrolSection(state)
            }
            Section("OpenRouter") { RouterKeyControls() }
            providerSection(state).disabled(agent.busy)
            if agent.optedIn || agent.registrationStatus == .enabled {
                Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
            }
        } else if canManage, maintenance {
            statusSection
        } else if canManage {
            controls
        } else {
            Section("Local agent") {
                Text("Open Agents to link or select an agent for this account.")
            }
        }
    }

    private var controls: some View {
        Group {
            if tab == .overview {
                statusSection
                if let state = agent.state {
                    MacLocalAgentProfileSection(agent: agent, npub: state.health.agentNpub).id(state.health.agentNpub)
                }
            } else if let state = agent.state {
                switch tab {
                case .access:
                    enrolSection(state)
                    foldersSection(state)
                    internetSection(state)
                    Section("OpenRouter") { RouterKeyControls() }
                case .activity: taskSection(state)
                case .advanced:
                    Section("Default agent directory") {
                        Text(state.defaultDirectory ?? "No default directory").textSelection(.enabled)
                        LocalDirectoryEditor(agent: agent, npub: state.health.agentNpub, folders: state.folders)
                            .id(state.health.agentNpub)
                    }
                    Section("Technical details") {
                        MacAgentKeyRow(npub: state.health.agentNpub)
                        LabeledContent("Runtime", value: runtimeText(state)).accessibilityIdentifier("localAgent.runtime")
                        if agent.optedIn || agent.registrationStatus == .enabled {
                            Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
                        }
                    }
                    providerSection(state).disabled(agent.busy)
                case .overview: EmptyView()
                }
            } else {
                statusSection
            }
        }
    }

    // MARK: Status

    private var statusSection: some View {
        Section {
            LabeledContent("Status", value: statusText).accessibilityIdentifier("localAgent.status")
            if let state = agent.state {
                LabeledContent("Inference", value: state.provider.mode == .byoOpenRouter ? "OpenRouter · " + state.provider.modelId : (state.provider.mode == .managedTinfoil ? "Tinfoil" : "Installed CLI"))
                LabeledContent("Starts at login", value: loginText)
                if let error = state.health.lastError { errorRow(error) }
            }
            if agent.needsAgentImport {
                Text("Unlock the login Keychain and retry with the original signed helper. Your previous agent key is preserved.")
                Button("Retry previous agent key") { Task { await agent.exchangeAgentKey(userImport: true) } }
                    .disabled(!model.isUnlocked || agent.exchangingKey || agent.busy)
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
                if agent.state == nil && (agent.optedIn || agent.registrationStatus == .enabled) {
                    Button("Remove helper", role: .destructive) { Task { await agent.removeHelper() } }
                }
            }
        } header: { Text("Local agent") } footer: {
            Text("Keeps running after you close the window and reconnects after sleep. Stop keeps it off until you start it again.")
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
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
                return n == 0 ? "Helper running, no workspace enrolled" : "Helper running, enrolled in \(n) workspace\(n == 1 ? "" : "s")"
            case (_, .connecting): return state.health.enrolledWorkspaceCount == 0 ? "Helper running, no workspace enrolled" : "Connecting…"
            case (_, .reconnecting): return "Reconnecting…"
            case (_, .offline): return "Offline, waiting for network"
            case (_, .error): return "Error"
            case (_, .stopped): return "Helper not running"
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
                        Text(binding.cursorGap.map { "Missed notifications: \($0)" } ?? (binding.enabled ? (binding.subscriptionId == nil || binding.cursor == nil ? "Enrolment incomplete" : "Subscription saved") : "Paused"))
                            .font(.amb(.caption)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Disconnect", role: .destructive) { Task { await agent.revokeEnrolment(binding.id) } }
                }
            }
            if let workspace = model.selectedWorkspace {
                let boundary = model.selectedWorkspaceBoundary
                let binding = state.bindings.first {
                    $0.workspaceId == workspace.id && $0.appNpub == workspace.appNpub &&
                    $0.origin == boundary?.origin && $0.agentNpub == state.health.agentNpub &&
                    $0.trustedAuthors.first == boundary?.signerNpub
                }
                let retry = binding != nil || agent.enrolmentError.map { $0.boundary == boundary } == true
                Button(retry ? "Retry enrolment in \(workspace.label)" : "Enrol in \(workspace.label)") { Task { await agent.enrol(model: model) } }
                    .disabled(agent.busy || !model.isUnlocked || workspace.ownerNpub == nil || workspace.ownerNpub != boundary?.signerNpub || state.health.desiredState != .enabled)
                    .accessibilityIdentifier("localAgent.enrol")
                if let binding, let boundary, let connection = model.connection, model.isUnlocked,
                   let summary = agent.selectedAgent, summary.agentNpub == state.health.agentNpub {
                    MacAgentGroups(connection: connection, workspace: workspace, boundary: boundary,
                                   npub: summary.agentNpub, name: summary.name)
                        .id(boundary.id + summary.agentNpub)
                    if workspace.ownerNpub == boundary.signerNpub, binding.enabled {
                        MacAgentDefinitionAdopt(localId: summary.id).id(boundary.id + summary.id)
                        MacAgentDefinitionPromote(localId: summary.id).id("promote" + boundary.id + summary.id)
                    }
                }
                if let progress = agent.enrolmentProgress, progress.boundary == boundary {
                    ProgressView(progress.message)
                }
                if let failure = agent.enrolmentError, failure.boundary == boundary { errorRow(failure.message) }
            }
        } header: { Text("Workspace") } footer: {
            Text("Only you and the authors you trust in this workspace can instruct this agent. Existing folder, internet and model permissions still apply.")
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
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
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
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
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Provider

    @ViewBuilder private func providerSection(_ state: LocalAgentStateSnapshot) -> some View {
        let provider = state.provider
        Section {
            Toggle("Default Approve All", isOn: Binding(
                get: { provider.defaultApproveAll },
                set: { enabled in
                    var next = provider
                    next.defaultApproveAll = enabled
                    Task { await agent.setProvider(next, for: state.health.agentNpub) }
                }
            ))
            .toggleStyle(.checkbox)
            .disabled(provider.mode != .byoCLISDK)
            .accessibilityIdentifier("localAgent.defaultApproveAll")
            Text("From the next launch, this agent can run tools and commands without asking in every workspace, including for trusted authors. Installed CLIs have network access and may reach files outside granted folders. Helper sandbox and read-only limits still apply. Turn off to restore CLI defaults on the next launch.")
                .font(.amb(.caption))
            if provider.mode != .byoCLISDK {
                Text("Pi already runs its enabled tools unattended. This preference only affects installed CLIs.")
                    .font(.amb(.caption))
            } else if provider.cliKind == .codex {
                Text("Codex can already run commands unattended. Approval failures stop the command without escalation.")
                    .font(.amb(.caption))
            } else if (provider.cliKind ?? .claudeCode) == .claudeCode {
                Text("Isolated Claude subscription tokens allow file tools only. Shell commands stay blocked.")
                    .font(.amb(.caption))
            }
            Picker("Provider", selection: Binding(get: { provider.mode }, set: { mode in
                if mode == .byoOpenRouter { confirmRouter = true; return }
                var next = provider.switching(to: mode)
                if mode == .byoCLISDK, next.cliKind == nil { next.cliKind = next.cliExecutablePath == nil ? state.installedCLIs.first : .claudeCode }
                Task { await agent.setProvider(next, for: state.health.agentNpub); ui.accountAgents.requestRefresh() }
            })) {
                Text("OpenRouter").tag(ProviderMode.byoOpenRouter)
                Text("Installed CLI").tag(ProviderMode.byoCLISDK)
                Text("Tinfoil").tag(ProviderMode.managedTinfoil)
            }
            .pickerStyle(.segmented)
            .confirmationDialog("Use OpenRouter for this agent?", isPresented: $confirmRouter) {
                Button("Use OpenRouter") {
                    Task {
                        await agent.setProvider(provider.switching(to: .byoOpenRouter), for: state.health.agentNpub)
                        ui.accountAgents.requestRefresh()
                    }
                }
            } message: {
                Text("Prompts and context go to OpenRouter and its selected provider. Retention may differ from Tinfoil. OpenRouter bills you directly. The next request uses \(provider.switching(to: .byoOpenRouter).modelId) once connected.")
            }
            switch provider.mode {
            case .byoOpenRouter:
                RouterControls(state: state).id(state.health.agentNpub)
            case .byoCLISDK:
                let selected = provider.cliKind ?? .claudeCode
                Picker("CLI", selection: Binding(get: { selected }, set: { kind in
                    guard kind != selected else { return }
                    var next = provider
                    next.cliKind = kind
                    next.cliExecutablePath = nil
                    Task { await agent.setProvider(next, for: state.health.agentNpub) }
                })) {
                    ForEach(BYOCLIKind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                if selected == .claudeCode {
                    ClaudeSubscriptionSettings(stored: state.claudeTokenStored == true) { token in
                        await agent.updateClaudeToken(token, for: state.health.agentNpub)
                    }.id(state.health.agentNpub).disabled(agent.busy)
                }
                CLIPathEditor(kind: selected, saved: provider.cliExecutablePath) { path in
                    var next = provider
                    next.cliKind = selected
                    next.cliExecutablePath = path
                    Task { await agent.setProvider(next, for: state.health.agentNpub) }
                }
                .id("\(state.health.agentNpub):\(selected.rawValue):\(provider.cliExecutablePath ?? "")")
                .disabled(agent.busy)
                if !state.installedCLIs.contains(selected) {
                    Text("\(selected.title) executable unavailable. Choose an executable or check the installation.")
                        .font(.amb(.caption)).foregroundStyle(Amb.destructive)
                }
                Text(selected.accessNotice)
                    .font(.amb(.caption))
            case .managedTinfoil:
                managedPreview(state)
            }
        } header: { Text("Model access") } footer: {
            Text("Provider and model changes apply to this agent’s next request on this Mac.")
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func managedPreview(_ state: LocalAgentStateSnapshot) -> some View {
        let current = state.provider.modelId
        let options = managedModels ?? []
        Picker("Tinfoil model", selection: Binding(get: { current }, set: { choice in
            guard choice != current, options.contains(choice) else { return }
            var next = state.provider
            next.modelId = choice
            Task { await agent.setProvider(next, for: state.health.agentNpub) }
        })) {
            if !options.contains(current) { Text(current).tag(current).disabled(true) }
            ForEach(options, id: \.self) { id in Text(id).tag(id) }
        }
        .disabled(options.isEmpty)
        .accessibilityIdentifier("localAgent.tinfoilModel")
        .task(id: catalogueRefresh) {
            managedModels = nil
            catalogueError = nil
            do {
                let list = try await ManagedRelayPayerClient.activeModels(origin: agent.relayOrigin)
                if !Task.isCancelled { managedModels = list }
            } catch {
                if !Task.isCancelled { catalogueError = "Couldn’t refresh Tinfoil models. Your saved choice is unchanged." }
            }
        }
        HStack {
            if let catalogueError {
                errorRow(catalogueError)
            } else if let managedModels {
                if managedModels.isEmpty {
                    errorRow("No models are enabled on this relay.")
                } else if !managedModels.contains(current) {
                    errorRow("Your saved model is unavailable. Choose an enabled model.")
                } else {
                    Text(managedModels.count == 1 ? "Only one model is enabled on this relay." : "Changes apply to this agent’s next request.")
                        .font(.amb(.caption)).foregroundStyle(.secondary)
                }
            } else {
                Text("Checking available models…").font(.amb(.caption)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Refresh models") { catalogueRefresh += 1 }
                .disabled(managedModels == nil && catalogueError == nil)
        }
        ManagedCallEditor(value: state.provider.managedCallLimit) { limit in
            var next = state.provider
            next.managedCallLimit = limit
            Task { await agent.setProvider(next, for: state.health.agentNpub) }
        }
        .id("\(state.health.agentNpub)-\(state.provider.managedCallLimit)")
        Text("Tool rounds and context summaries can each use another call. Changes apply to the next request. Usage is metered even with unlimited credit.")
            .font(.amb(.caption)).foregroundStyle(.secondary)
        spendingControls(state)
    }

    @ViewBuilder private func spendingControls(_ state: LocalAgentStateSnapshot) -> some View {
        let provider = state.provider
        let key = (model.selectedWorkspaceBoundary?.id ?? "") + state.health.agentNpub
        let currentCredit = agent.creditScope == key
        let account = currentCredit ? agent.relayAccount : nil
        LabeledContent("Paid by", value: "Owner (you)")
        LabeledContent("Available credit", value: account.map { $0.unlimited ? "Unlimited" : $0.availableDisplay } ?? "Unavailable")
            .task(id: key + (provider.tinfoilGrantId ?? "") + String(provider.spendingRevoked == true)) {
                await agent.checkRelay(model: model)
            }
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let expired = provider.spendingUntil.map { $0 <= context.date } ?? false
            let status = provider.spendingRevoked == true ? "Revoked" :
                provider.tinfoilGrantId == nil ? "Off" : expired ? "Expired" :
                (currentCredit ? agent.spendingStatus : nil) ?? "Checking…"
            LabeledContent("Spending", value: status)
        }
        if let account, account.admissionState != "ok" { errorRow("Check your credit balance. " + account.admissionState) }
        if let error = agent.relayError { errorRow(error) }
        HStack {
            Button("Off") { Task { await agent.changeSpending(nil, model: model, key: key, expected: provider) } }
                .disabled(provider.tinfoilGrantId == nil)
            ForEach(SpendingTerm.allCases, id: \.self) { term in
                Button(term.rawValue) { Task { await agent.changeSpending(term, model: model, key: key, expected: provider) } }
            }
        }.disabled(agent.busy || !model.isUnlocked)
        HStack {
            Button("Refresh credit") { Task { await agent.checkRelay(model: model) } }
            if provider.tinfoilGrantId != nil {
                if currentCredit, agent.canRenewSpending, provider.spendingRevoked != true {
                    let term = provider.spendingTerm ?? .day
                    Button("Renew · " + term.rawValue) {
                        Task { await agent.changeSpending(term, model: model, key: key, expected: provider) }
                    }
                }
                Button("Revoke spending", role: .destructive) { Task { await agent.changeSpending(nil, model: model, key: key, expected: provider) } }
            }
        }.disabled(agent.busy || !model.isUnlocked)
    }

    // MARK: Activity

    @ViewBuilder private func taskSection(_ state: LocalAgentStateSnapshot) -> some View {
        Section {
            if state.folders.isEmpty {
                Text("Add a folder in Access to try a first task.").font(.amb(.caption)).foregroundStyle(.secondary)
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
                }
            }
            ForEach(state.recentJobs.filter { ["queued", "running"].contains($0.status) }) { job in
                HStack {
                    Text(job.status.capitalized).foregroundStyle(.secondary)
                    Text(job.prompt).lineLimit(1)
                    Spacer()
                    Button("Cancel") { Task { await agent.cancelTask(job.id) } }
                }
            }
            if let job = LocalAgentJob.latestActivity(state.recentJobs, submitting: agent.taskRunning) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Latest \(job.kind == "local" ? "local task" : "workspace job") · \(job.status.capitalized)").font(.amb(.caption).weight(.semibold))
                    if let code = job.errorCode { Text(code).font(.amb(.caption)).foregroundStyle(Amb.destructive) }
                    Text(job.result.isEmpty && job.kind == "local" ? job.transcript.suffix(600).description : job.result).font(.amb(.caption)).textSelection(.enabled)
                }
                .accessibilityIdentifier("localAgent.taskResult")
            }
        } header: { Text("Activity") } footer: {
            Text("Runs with the model selected in Advanced.")
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}


private struct MacLocalAgentProfileSection: View {
    let agent: MacLocalAgentBridge
    let npub: String
    @State private var choosing = false
    @State private var selectedFile: URL?
    @State private var uploading: Task<Void, Never>?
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
                    .disabled(uploading != nil || saving)
                if uploading != nil {
                    HStack {
                        ProgressView("Uploading to Primal…").controlSize(.small)
                        Button("Cancel") { cancelUpload() }
                    }
                } else {
                    Button("Upload to Primal Blossom…") { choosing = true }
                        .disabled(saving)
                        .accessibilityIdentifier("localAgent.profile.upload")
                }
                TextField("Bio", text: $draft.about, axis: .vertical).lineLimit(2...5).accessibilityIdentifier("localAgent.profile.about")
                Button(saving ? "Saving…" : "Save profile") { Task { await save() } }
                    .disabled(saving || uploading != nil).accessibilityIdentifier("localAgent.profile.save")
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
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await load() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.jpeg, .png, .heic]) { result in
            switch result {
            case .success(let url): selectedFile = url
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    failed = true
                    status = "Could not select that image."
                }
            }
        }
        .alert("Upload a public avatar?", isPresented: Binding(
            get: { selectedFile != nil }, set: { if !$0 { selectedFile = nil } }
        ), presenting: selectedFile) { file in
            Button("Upload publicly", role: .destructive) { upload(file) }
            Button("Cancel", role: .cancel) {}
        } message: { file in
            Text("Primal Blossom will host a public copy of “\(file.lastPathComponent)” immediately, signed by this agent (\(npub)). It may remain public even if you cancel or never save. Save profile separately to publish the URL on Nostr.")
        }
        .onDisappear {
            selectedFile = nil
            if uploading != nil { cancelUpload() }
        }
    }

    private func cancelUpload() {
        uploading?.cancel()
        uploading = nil
        failed = false
        status = "Cancelled. An image already sent may remain public."
    }

    private func upload(_ file: URL) {
        guard agent.agentNpub == npub, uploading == nil, !saving else { return }
        failed = false
        status = nil
        uploading = Task {
            defer { if !Task.isCancelled { uploading = nil } }
            let image: PrimalAvatar
            do {
                image = try await Self.prepare(file)
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                status = "Could not read this image. Choose a single JPEG, PNG or HEIC up to 10 MB, 40 megapixels and 16,384 pixels per side."
                return
            }
            do {
                try Task.checkCancellation()
                let url = try await agent.uploadAvatar(image, npub: npub)
                try Task.checkCancellation()
                draft.picture = url.absoluteString
                status = "Public image uploaded. Save profile to publish the new URL."
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                status = "Upload unconfirmed. Check your connection and local agent, then retry. An image already sent may remain public."
            }
        }
    }

    nonisolated private static func prepare(_ file: URL) async throws -> PrimalAvatar {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        return try PrimalAvatar(file: file)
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
        guard agent.agentNpub == npub, uploading == nil, !saving else { return }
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

struct ClaudeSubscriptionField: View {
    @Binding var draft: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Run `claude setup-token` in Terminal, then paste the token here.")
                .textSelection(.enabled)
            Link("How to generate a Claude token ↗", destination: URL(string: "https://code.claude.com/docs/en/authentication#generate-a-long-lived-token")!)
            SecureField("Claude subscription token", text: $draft)
                .font(.body).textFieldStyle(.roundedBorder).accessibilityIdentifier("localAgent.claudeToken")
            Text("Saved for this agent in the Keychain-protected vault on this Mac. Requires Anthropic’s signed native Claude CLI. Token sessions use built-in file tools only.")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ClaudeSubscriptionSettings: View {
    let stored: Bool
    let update: (String?) async -> Void
    @State private var draft = ""

    var body: some View {
        LabeledContent("Subscription token", value: stored ? "Saved for this agent" : "None saved")
        ClaudeSubscriptionField(draft: $draft)
        Button(stored ? "Replace token" : "Save token") {
            let token = draft
            draft = ""
            Task { await update(token) }
        }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if stored {
            Button("Clear saved token", role: .destructive) {
                draft = ""
                Task { await update(nil) }
            }
        }
        Text("Claude uses the saved token first, then a managed launch token if available. Otherwise it uses its own sign-in.")
            .font(.caption)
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

/// Online management actions are additive. Leaving this section alone changes no group access.
struct MacAgentGroups: View {
    @Environment(AppModel.self) private var model
    let connection: ConnectionRecord
    let workspace: WorkspaceRecord
    let boundary: WorkspaceBoundary
    let npub: String
    let name: String
    @State private var groups = LiveQuery<[AdministrationRow]>(initial: [])
    @State private var members = LiveQuery<[AdministrationRow]>(initial: [])
    @State private var selected: Set<String> = []
    @State private var newName = ""
    @State private var groupQuery = ""
    @State private var working = false
    @State private var failure: String?
    @State private var confirmed = false
    @State private var expanded = true

    private var member: AdministrationRow? {
        members.value.first { $0.fields["npub"] == npub && ($0.fields["kind"] == "agent" || ($0.fields["kind"] == "human" && $0.fields["role"] == "agent")) }
    }

    private var canEdit: Bool { model.membership?.isAdmin == true && confirmed && member != nil && !working }
    private var draft: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var available: Set<String> {
        Set(groups.value.filter { AgentGroupStatus.status($0, npub: npub) == .available }.map(\.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Workspace groups").font(.headline)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Refresh") { Task { await run(.refresh) } }.disabled(working)
            }
            if let member {
                if let display = member.fields["display_name"], !display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Directory name · \(display)").foregroundStyle(.secondary)
                } else {
                    Button("Use \(name) as directory name") { Task { await run(.name) } }.disabled(!canEdit)
                }
            } else if confirmed {
                Text("No agent membership found in \(workspace.label). Check enrolment.")
            }
            if let failure { Text(failure).foregroundStyle(Amb.destructive).textSelection(.enabled) }
            if model.membership?.isAdmin == false {
                Text("A workspace administrator can change custom group membership.").foregroundStyle(.secondary)
            }
            Text("Automatic groups follow workspace membership and roles. Choose additional groups below.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(groups.value.filter { $0.automaticGroup }) { group in
                LabeledContent(group.title, value: GroupDirectory.contains(group, npub: npub) ? "Member · automatic" : "Not listed")
            }
            DisclosureGroup("Choose groups for \(name)", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Groups can grant access to channels and other workspace content. Select only the groups this agent needs.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Find a group", text: $groupQuery).textFieldStyle(.roundedBorder)
                    ForEach(GroupDirectory.search(groups.value.filter { $0.allowsManualMembership }, query: groupQuery)) { group in
                        groupRow(group)
                    }
                    Divider()
                    TextField("New group name (optional)", text: $newName).textFieldStyle(.roundedBorder).disabled(!canEdit)
                    HStack {
                        Button(draft.isEmpty ? "Add to selected groups" : "Create group and add agent") {
                            Task { await run(.groups) }
                        }
                        .disabled(!canEdit || (selected.isDisjoint(with: available) && draft.isEmpty))
                        Button("Skip") {
                            selected.removeAll()
                            newName = ""
                            expanded = false
                        }.disabled(working)
                    }
                }.padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            guard let store = model.store else { return }
            let c = connection.id, w = workspace.id
            groups.start(store: store, matches: { $0.table == .appState || $0.table == .access },
                         load: { try await store.reader.administrationRows(connection: c, workspace: w, list: .groups) })
            members.start(store: store, matches: { $0.table == .appState || $0.table == .access },
                          load: { try await store.reader.administrationRows(connection: c, workspace: w, list: .members) })
            await run(.refresh)
        }
        .onDisappear { groups.stop(); members.stop() }
        .onChange(of: available) { _, ids in selected.formIntersection(ids) }
    }

    @ViewBuilder private func groupRow(_ group: AdministrationRow) -> some View {
        switch AgentGroupStatus.status(group, npub: npub) {
        case .member: LabeledContent(group.title, value: "Member")
        case .inherited: LabeledContent(group.title, value: "Via another group")
        case .managed: LabeledContent(group.title, value: "Managed by workspace")
        case .available:
            Toggle(group.title, isOn: Binding(get: { selected.contains(group.id) }, set: { checked in
                if checked { selected.insert(group.id) } else { selected.remove(group.id) }
            })).toggleStyle(.checkbox).disabled(!canEdit)
        }
    }

    private enum Action { case refresh, name, groups }

    private func run(_ action: Action) async {
        guard !working, model.selectedWorkspaceBoundary == boundary, model.isUnlocked, let manager = model.manager else { return }
        guard action == .refresh || canEdit else { return }
        working = true
        defer { working = false }
        failure = nil
        confirmed = false
        do {
            switch action {
            case .refresh:
                model.loadMembership(force: true)
                try await manager.refreshAdministration(connection, workspace, list: .members)
                try await manager.refreshAdministration(connection, workspace, list: .groups)
            case .name:
                try await manager.fillAgentName(connection, workspace, npub: npub, name: name)
            case .groups:
                try await manager.addAgentToGroups(connection, workspace, npub: npub,
                                                   selected: selected.intersection(available), newName: draft)
                selected.removeAll()
                newName = ""
            }
            confirmed = true
        } catch {
            failure = action == .refresh
                ? "Directory unavailable. Saved entries may be out of date. \(error.localizedDescription)"
                : "Check the directory before retrying. Some changes may have been saved. \(error.localizedDescription)"
            if action != .refresh {
                if case ManagementError.savedButNotRefreshed = error { newName = "" }
                do {
                    try await manager.refreshAdministration(connection, workspace, list: .members)
                    try await manager.refreshAdministration(connection, workspace, list: .groups)
                    confirmed = true
                } catch { failure = (failure ?? "") + " Refresh to retry." }
            }
        }
    }
}

private struct LocalDirectoryEditor: View {
    let agent: MacLocalAgentBridge
    let npub: String
    let folders: [FolderGrant]
    @State private var draft = ""

    private var path: String? {
        let expanded = (draft as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/"), !expanded.utf8.contains(0) else { return nil }
        let resolved = canonicalFilesystemPath(expanded)
        var directory: ObjCBool = false
        let files = FileManager.default
        guard files.fileExists(atPath: resolved, isDirectory: &directory), directory.boolValue,
              files.isReadableFile(atPath: resolved), files.isExecutableFile(atPath: resolved),
              files.isWritableFile(atPath: resolved) else { return nil }
        return resolved
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("Absolute path or ~/folder", text: $draft)
                Button("Browse…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { draft = url.path }
                }
            }
            if let path {
                Text(path).textSelection(.enabled)
                let granted = folders.contains { $0.canonicalPath.utf8.elementsEqual(path.utf8) && $0.mode == .readWrite }
                if granted {
                    Button("Use directory") {
                        Task { await agent.useLocalDirectory(path, npub: npub) }
                    }
                } else {
                    Text("This directory needs read and write access. Check folder grants in Access.")
                }
            } else if !draft.isEmpty {
                Text("Choose an existing, readable and writable directory.")
            }
            Text("New jobs use this folder and its AGENTS.md. Previous folder grants remain in Access.").font(.caption)
            if let error = agent.lastError { Text(error).foregroundStyle(.red) }
        }.disabled(agent.busy)
    }
}

struct MacTrustedAuthors: View {
    @Environment(AppModel.self) private var model
    let change: ([String], Bool) -> Void
    let store: LocalStore
    let trusted: [String]
    let agentNpub: String
    let boundary: WorkspaceBoundary
    @State private var names = LiveQuery<[String: String]>(initial: [:])
    @State private var search = ""

    @State private var groups = LiveQuery<[AdministrationRow]>(initial: [])
    @State private var members = LiveQuery<[AdministrationRow]>(initial: [])
    @State private var groupID = ""

    private func candidates(_ group: AdministrationRow) -> [String] {
        let excluded = Set(trusted + [agentNpub, boundary.signerNpub])
        return Set(members.value.compactMap { row -> String? in
            guard row.fields["kind"] == "agent" ||
                    (row.fields["kind"] == "human" && row.fields["role"] == "agent"),
                  let key = row.fields["npub"], !excluded.contains(key), names.value[key] != nil,
                  [.member, .inherited].contains(AgentGroupStatus.status(group, npub: key)) else { return nil }
            return key
        }).sorted()
    }

    private var groupPicker: some View {
        VStack(alignment: .leading) {
            Picker("Workspace group", selection: $groupID) {
                Text("Choose a group").tag("")
                ForEach(groups.value.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) {
                    Text($0.title).tag($0.id)
                }
            }
            if let group = groups.value.first(where: { $0.id == groupID }) {
                let keys = candidates(group)
                ForEach(keys, id: \.self) { key in
                    Text((names.value[key] ?? "") + " · " + key).textSelection(.enabled)
                }
                if keys.isEmpty {
                    Text("No additional agents in the cached group.")
                } else {
                    Text("These agents can send instructions and assign tasks to this agent. Grants are individual and remain until removed. Future members need separate approval.")
                    Button("Trust these \(keys.count) agents") {
                        change(keys, true)
                    }.disabled(keys.joined(separator: ",").utf8.count > 2048)
                    if keys.joined(separator: ",").utf8.count > 2048 {
                        Text("This group exceeds the signed edit size. Add agents individually.")
                    }
                }
            }

        }
    }

    private func author(_ key: String, selected: Bool) -> some View {
        let name = names.value[key] ?? "Outside the cached directory"
        return HStack(spacing: 6) {
            Text(name).lineLimit(1).frame(maxWidth: 150, alignment: .leading)
            Text(shortNpub(key)).font(.caption.monospaced()).foregroundStyle(.secondary)
            Button {
                change([key], !selected)
            } label: {
                Image(systemName: selected ? "xmark.circle.fill" : "plus.circle.fill")
                    .padding(3).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(selected ? "Remove" : "Trust") \(name) \(shortNpub(key))")

        }
        .help("\(name)\n\(key)")
    }

    var body: some View {
        let picker = TrustedAuthorPicker(directory: names.value, trusted: trusted,
                                         owner: boundary.signerNpub, agent: agentNpub, search: search)
        DisclosureGroup("Trusted authors (\(trusted.count))") {
            Text("You · Always trusted").font(.headline)
            Text(boundary.signerNpub).font(.caption.monospaced()).textSelection(.enabled)
            Text("Trusted people and agents can send instructions and assign tasks. Changes apply once the home Mac verifies your signature.")
            VStack(alignment: .leading, spacing: 8) {
                if !picker.selected.isEmpty {
                    ComposerFlow {
                        ForEach(picker.selected, id: \.self) { key in
                            author(key, selected: true)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Amb.primary.opacity(0.12), in: Capsule())
                        }
                    }
                }
                TextField("Find a name, group or npub", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: search) { _, _ in groupID = "" }
                groupPicker
                if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if picker.matches.isEmpty { Text("No other matching workspace members.") }
                    ForEach(picker.matches, id: \.self) { key in
                        author(key, selected: false)
                    }
                }
            }

        }
        .onAppear {
            let id = boundary.workspaceId, store = store
            if let c = model.connection?.id {
                groups.start(store: store, matches: { $0.table == .appState || $0.table == .access },
                             load: { try await store.reader.administrationRows(connection: c, workspace: id, list: .groups) })
                members.start(store: store, matches: { $0.table == .appState || $0.table == .access },
                              load: { try await store.reader.administrationRows(connection: c, workspace: id, list: .members) })
            }
            names.start(store: store, matches: {
                $0.table == .profiles || ($0.workspaceId == id && [.members, .agents].contains($0.table))
            }) {
                let members = try await store.reader.directoryMembers(workspaceId: id)
                var result = Dictionary(members.filter { AmbulandoLocalAgent.NostrKeys.isValidNpub($0.npub) }
                    .map { ($0.npub, $0.label) }, uniquingKeysWith: { first, _ in first })
                for agent in try await store.reader.workspaceAgents(workspaceId: id) where !agent.archived && result[agent.agentNpub] != nil {
                    result[agent.agentNpub] = agent.displayName + " · Agent"
                }
                return result
            }
        }
        .onDisappear { names.stop(); groups.stop(); members.stop() }
    }
}

extension BYOCLIKind {
    var accessNotice: String {
        if self == .claudeCode {
            return "Claude has network access. With ordinary CLI sign-in, recognized installs run your login shell startup files. In that mode Claude and its descendants can use Keychain services beyond sign-in under macOS permissions. Only /usr/bin/security in that process tree can read the encrypted login.keychain-db file. Direct Keychain file writes stay blocked. Unrecognized paths get no Keychain exception."
        }
        return "Uses the CLI’s own sign-in and network access. The Mac helper blocks Keychain access."
    }
}

private struct ManagedCallEditor: View {
    let value: Int
    let save: (Int) -> Void
    @State private var draft: String?

    var body: some View {
        let text = draft ?? String(value)
        let parsed = ProviderConfiguration.parseManagedCalls(text)
        LabeledContent("Model calls per request") {
            TextField("", text: Binding(get: { text }, set: { draft = $0 }), prompt: Text("Enter a limit"))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Model calls per request")
                .accessibilityIdentifier("localAgent.managedCallLimit")
                .frame(width: 164)
                .onSubmit { if let parsed, parsed != value { save(parsed) } }
            Button("Apply") { if let parsed { save(parsed) } }
                .disabled(parsed == nil || parsed == value)
        }
        LabeledContent("Presets") {
            HStack(spacing: 6) {
                ForEach(ProviderConfiguration.managedCallPresets, id: \.self) { preset in
                    Button(String(preset)) {
                        draft = String(preset)
                        if preset != value { save(preset) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        if parsed == nil {
            Text("Enter a positive whole number up to 9007199254740991. Current limit is \(String(value)).")
                .foregroundStyle(Amb.destructive)
        }
    }
}

private struct CLIPathEditor: View {
    let kind: BYOCLIKind
    let saved: String?
    let save: (String?) -> Void
    @State private var draft = ""
    @State private var matches: [String] = []
    @State private var invalid = false
    @State private var pending: String?
    @FocusState private var editing: Bool

    var body: some View {
        LabeledContent("Current executable", value: saved ?? "Automatic")
        TextField("Executable", text: $draft, prompt: Text("/path/to/tool or ~/.bun/bin/tool"))
            .focused($editing)
            .onAppear { draft = saved ?? "" }
            .onChange(of: draft) {
                pending = nil
                invalid = false
                matches = []
            }
            .onSubmit { pending = draft }
            .task(id: pending) {
                guard let input = pending else { return }
                let result = await Task.detached { CLIExecutablePath.validated(input) }.value
                guard !Task.isCancelled, input == draft else { return }
                pending = nil
                guard let path = result else { invalid = true; return }
                invalid = false
                editing = false
                draft = path
                if path != saved { save(path) }
            }
            .onKeyPress(.tab) {
                guard let first = matches.first else { return .ignored }
                draft = first
                return .handled
            }
            .task(id: editing ? draft : "") {
                guard editing, !draft.isEmpty else { matches = []; return }
                let input = draft
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let lookup = Task.detached(priority: .userInitiated) { CLIExecutablePath.completions(input) }
                let results = await withTaskCancellationHandler {
                    await lookup.value
                } onCancel: { lookup.cancel() }
                if !Task.isCancelled, draft == input { matches = results }
            }
        if editing, !matches.isEmpty {
            VStack(alignment: .leading) {
                ForEach(Array(matches.enumerated()), id: \.offset) { index, path in
                    Button {
                        draft = path
                        editing = true
                    } label: {
                        Text("⌥⌘\(index + 1)  \(path)").lineLimit(1).truncationMode(.middle)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.option, .command])
                }
            }.buttonStyle(.link)
        }
        if invalid {
            Text("Enter an executable file starting with / or ~/. Check the path and execute permission.")
                .font(.amb(.caption)).foregroundStyle(Amb.destructive)
        }
        HStack {
            Button("Browse…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.showsHiddenFiles = true
                panel.resolvesAliases = false
                panel.message = "Choose a trusted \(kind.title) executable."
                guard panel.runModal() == .OK, let url = panel.url else { return }
                draft = url.path
            }
            Button("Save path") { pending = draft }.disabled(draft.isEmpty || draft == saved || pending != nil)
            Button("Use automatic discovery") {
                draft = ""
                if saved != nil { save(nil) }
            }.disabled(saved == nil && draft.isEmpty)
        }
    }
}
