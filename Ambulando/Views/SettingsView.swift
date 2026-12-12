import AmbulandoCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("autopilotAdministrationOrigin") private var autopilotAdministrationOrigin = ""
    @AppStorage("appearance") private var appearance = AppearancePreference.system.rawValue
    @AppStorage(AppMode.chatPreference) private var showChat = true
    @AppStorage(AppMode.agentsPreference) private var showAgents = false
    @AppStorage(AppMode.contextPreference) private var showContext = false
    @State private var showWorkspaceManagement = false
    @State private var confirmRemove = false
    @State private var showBackup = false
    @State private var confirmDisconnect = false
    @State private var unsent = 0
    @State private var live: LiveStatus?

    /// A value from the installed app's Info.plist (the version and build actually running).
    private func bundleValue(_ key: String) -> String { Bundle.main.infoDictionary?[key] as? String ?? "Unknown" }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                if let account = model.me.value, let npub = model.identity.npub {
                    Section("Profile") { ProfileHeader(account: account, npub: npub) }
                }
                if let workspace = model.selectedWorkspace, model.connection != nil {
                    Section("Workspace") {
                        Button("Manage Workspace") { showWorkspaceManagement = true }.accessibilityIdentifier("settings.manageWorkspace")
                        Text(workspace.label).font(.amb(.caption)).foregroundStyle(.secondary)
                    }
                }
                #if os(macOS)
                MacUsageSettings()
                #endif
                Section("Identity") {
                    LabeledContent("Public key", value: model.identity.npub.map(shortNpub) ?? "None")
                    switch model.identity {
                    case .unlocked:
                        Button("Lock now") { Task { await model.lock() } }
                        if !Product.isGrandparentChat { Button("Back up identity (encrypted)…") { showBackup = true }.accessibilityIdentifier("settings.backupIdentity") }
                    case .locked, .none, .unavailable: EmptyView()
                    }
                    if model.identity.npub != nil {
                        Button("Remove identity from this \(Device.name)", role: .destructive) { confirmRemove = true }
                    }
                }
                if let connection = model.connection {
                    Section("Connection") {
                        LabeledContent("Tower", value: connection.origin)
                        LabeledContent("Transport", value: (try? TowerOrigin(connection.origin).isFips) == true ? "FIPS + NIP-98" : "HTTPS + NIP-98")
                        LabeledContent("Workspaces", value: "\(model.workspaces.value.count)")
                        ConnectionStatusRow()
                        Button("Refresh now") { model.refresh(force: true) }.disabled(model.identity.npub == nil)
                        if !Product.isGrandparentChat { OnboardingEntry(origin: connection.origin) }
                        if !Product.isGrandparentChat { TopupEntry(origin: connection.origin) }
                        Button("Disconnect and clear local data", role: .destructive) {
                            Task { unsent = await model.unsentCount(); confirmDisconnect = true }
                        }
                    }
                }
                #if os(iOS)
                if !Product.isGrandparentChat {
                    Section("FIPS") { FipsVPNControls(vpn: model.fipsVPN) }
                }
                #endif
                #if os(macOS)
                MacLocalAgentSettingsSection().id(model.agentAccount)
                #endif
                AppDataSettingsSection()
                Section {
                    TextField("Autopilot HTTPS origin", text: $autopilotAdministrationOrigin)
                } header: { Text("Advanced connection") } footer: {
                    Text("Optional origin for managed app activation. Catalog and activation requests require explicit confirmation before signing to this host. It is a device preference, not a workspace authority grant.")
                }
                Section("Sync") {
                    LabeledContent("Running", value: "\(model.syncStatus.running.count)")
                    LabeledContent("Queued", value: "\(model.syncStatus.queued.count)")
                    ForEach(model.syncStatus.errors.sorted(by: { $0.key < $1.key }), id: \.key) { key, message in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(key.split(separator: ":").first.map(String.init) ?? key).font(.amb(.caption).weight(.semibold))
                            Text(message).font(.amb(.caption)).foregroundStyle(Amb.destructive)
                        }
                    }
                }
                Section {
                    ShareLink(item: DiagnosticsExport(model: model), preview: SharePreview("Ambulando diagnostics")) {
                        Label("Export diagnostics", systemImage: "square.and.arrow.up")
                    }
                        .accessibilityIdentifier("settings.diagnostics.export")
                } header: { Text("Diagnostics") } footer: {
                    Text("Export diagnostics shares a short text log of recent connection attempts: times (UTC), the kind of request, how long it took and the error code. It contains your Tower's address but no keys, messages, names or record ids, and nothing is sent unless you share it.")
                }
                Section {
                    Toggle("Public Nostr profiles", isOn: Binding(get: { model.publicProfilesEnabled },
                                                                  set: { on in Task { await model.setPublicProfiles(on) } }))
                        .accessibilityIdentifier("settings.profiles.toggle")
                    Button("Refresh Nostr profiles") { model.refreshProfiles(force: true) }
                        .disabled(!model.publicProfilesEnabled || model.connection == nil)
                        .accessibilityIdentifier("settings.profiles.refresh")
                    LabeledContent("Saved on this \(Device.name)", value: "\(model.me.value?.savedProfiles ?? 0)")
                        .accessibilityIdentifier("settings.profiles.saved")
                } header: { Text("Nostr profiles") } footer: {
                    Text("Names and pictures from people's public Nostr profiles are saved on this \(Device.name) and shown offline. A name set in the workspace comes first. Profiles are read from relay.primal.net, nos.lol and purplepag.es, as in the web app, and each picture is fetched from the address in the profile, which sees this \(Device.name)'s network address. Nothing is signed or sent with them. Turning this off stops all of these requests; saved names and pictures stay until you disconnect.")
                }
                #if os(iOS)
                BackgroundSection(live: live)
                #else
                Section {
                    LabeledContent("Live updates", value: live.map(BackgroundSection.liveLabel) ?? "—")
                        .accessibilityIdentifier("settings.liveStatus")
                } header: { Text("Updates") } footer: {
                    Text("While Ambulando is running on this Mac, changes arrive live and unsent work is retried. Closing the window keeps it running; quitting stops updates until it is opened again.")
                }
                #endif
                if let fixture = model.fixture { FixtureControls(fixture: fixture, model: model) }
                AttentionTypesSettingsSection()
                NotificationSettingsSection()
                Section {
                    Toggle("Show Chat", isOn: $showChat).accessibilityIdentifier("settings.sections.chat")
                    #if !os(macOS)
                    Toggle("Agents", isOn: $showAgents).accessibilityIdentifier("settings.sections.agents")
                    #endif
                    Toggle("Context", isOn: $showContext).accessibilityIdentifier("settings.sections.context")
                } header: { Text("Sections") } footer: {
                    #if os(macOS)
                    Text("Chat and Context navigation buttons are hidden unless you turn them on. Agents is always in the sidebar. Hiding Chat keeps your conversations available from Deck and links.")
                    #else
                    Text("Chat, Agents and Context navigation buttons are hidden unless you turn them on. Hiding Chat keeps your conversations available from Deck and links.")
                    #endif
                }
                Section {
                    Picker("Default document opening mode", selection: Binding(get: { model.documentOpeningMode },
                        set: { mode in Task { await model.setDocumentOpeningMode(mode) } })) {
                        Text("View").tag(DocumentOpeningMode.view)
                        Text("Edit").tag(DocumentOpeningMode.edit)
                    }
                    .accessibilityIdentifier("settings.documentOpeningMode")
                    .disabled(model.identity.npub == nil)
                } header: { Text("Documents") } footer: {
                    Text("Choose how existing documents open. Saved for your user on this device across workspaces. You can still switch View and Edit in a document.")
                }
                Section("Appearance") {
                    Picker("Theme", selection: $appearance) {
                        ForEach(AppearancePreference.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    AboutRow(label: "Version", value: bundleValue("CFBundleShortVersionString"), id: "settings.version")
                    AboutRow(label: "Build", value: bundleValue("CFBundleVersion"), id: "settings.build")
                    AboutRow(label: "Platform", value: Device.name, id: "settings.platform")
                    Text("FIPS transport is not part of this build. This app uses HTTPS only; notifications are read from Tower's inbox.")
                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                } header: { Text("About") }
                }
                .ambListRows()
            }
            .macGroupedForm()
            .scrollContentBackground(.hidden)
            .background(Amb.canvas)   // grouped rows (white) on the recessed surface
            .navigationTitle("Settings")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                while !Task.isCancelled {
                    live = await model.liveStatus()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .sheet(isPresented: $showBackup) { ExportBackupView() }
            .sheet(isPresented: $showWorkspaceManagement) {
                if let workspace = model.selectedWorkspace, let connection = model.connection {
                    WorkspaceManagementView(workspace: workspace, connection: connection)
                        .id("\(connection.id):\(workspace.id)")

                }
            }
            .confirmationDialog("Remove identity?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove identity", role: .destructive) { Task { await model.removeIdentity() } }
            } message: {
                Text("This deletes the encrypted identity from this app only. Keep your own backup of your nsec; Ambulando cannot recover it.")
            }
            .confirmationDialog("Disconnect?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { Task { await model.disconnect(); dismiss() } }
            } message: {
                Text((unsent > 0 ? "\(unsent) unsent \(unsent == 1 ? "message" : "messages") will be discarded. " : "")
                     + "Removes saved workspaces, channels, messages and drafts for this Tower from this \(Device.name). Nothing on the server changes.")
            }
        }
    }
}

/// Controls for the local sample data used by UI automation. Only present when the app runs on sample data.
private struct FixtureControls: View {
    @Bindable var fixture: FixtureEnvironment
    let model: AppModel
    var body: some View {
        Section {
            Toggle("Simulate offline", isOn: $fixture.offline).accessibilityIdentifier("fixture.offline")
            Toggle("Reject next send", isOn: $fixture.rejectNextSend).accessibilityIdentifier("fixture.reject")
            Toggle("Fail scope lists", isOn: $fixture.failScopes).accessibilityIdentifier("fixture.failScopes")
            Button("Simulate incoming notification") { fixture.tower.simulateNotification() }.accessibilityIdentifier("fixture.notification")
            Button("Store workspace list again") { Task { await model.fixtureStoreWorkspacesAgain() } }
                .accessibilityIdentifier("fixture.storeWorkspaces")
            LabeledContent("Context restores", value: "\(model.contextRestores)").accessibilityIdentifier("fixture.restores")
        } header: { Text("Sample data") } footer: {
            Text("This build is running on sample data stored on this \(Device.name). Nothing is sent to a Tower.")
        }
    }
}

/// Avatar, name and where the name comes from (the profile menu header).
private struct ProfileHeader: View {
    let account: AccountProfile
    let npub: String

    private var source: String {
        switch account.person.nameSource {
        case .workspace: "Your name in this workspace"
        case .agent: "Agent name in this workspace"
        case .message: "Name from Tower"
        case .nostr: "From your public Nostr profile"
        case .npub: account.profileCheckedAt == nil ? "Looking for your public profile…" : "No name in this workspace or your public profile"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            PersonAvatar(person: account.person, size: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.person.name).font(.amb(.headline)).foregroundStyle(Amb.foreground).accessibilityIdentifier("profile.name")
                Text(source).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground).accessibilityIdentifier("profile.source")
                if let publicName = account.publicName, account.person.nameSource != .nostr, publicName != account.person.name {
                    Text("Public profile: \(publicName)").font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("profile.publicName")
                }
                Text(shortNpub(npub)).font(.amb(.caption, design: .monospaced)).foregroundStyle(Amb.mutedForeground)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("profile.header")
    }
}

/// An About value that can be selected and copied (for reporting which build is installed).
private struct AboutRow: View {
    let label: String
    let value: String
    let id: String

    var body: some View {
        LabeledContent(label) { Text(value).textSelection(.enabled) }
            .accessibilityIdentifier(id)
    }
}

/// Per-Tower opt-in for App Data (advanced). Off, a Tower is only ever asked typed Flight Deck questions. On, each personal-state family
/// (pins, scope order, read positions) is generic only where this workspace answers it generically; the rest stays typed.
private struct AppDataSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var enabled = false
    @State private var routes: [AppDataFamily: AppDataRoute] = [:]
    @State private var reasons: [AppDataFamily: String] = [:]
    private var origin: TowerOrigin? { model.connection.flatMap { try? TowerOrigin($0.origin) } }
    private var boundary: AppDataBoundary? {
        guard let origin, let workspace = model.selectedWorkspace, let npub = model.identity.npub else { return nil }
        return AppDataBoundary(origin: origin, signerNpub: npub, appNpub: workspace.appNpub, workspaceId: workspace.id)
    }
    var body: some View {
        if let origin {
            Section {
                Toggle("Use App Data on this Tower", isOn: Binding(get: { enabled }, set: { on in
                    enabled = on
                    Task {
                        if on { AppDataCapabilities.shared.optIn.enable(origin) } else { AppDataCapabilities.shared.optIn.disable(origin) }
                        await AppDataCapabilities.shared.forgetAll()
                        model.refresh(force: true)
                        try? await Task.sleep(for: .seconds(2))
                        await load()
                    }
                })).accessibilityIdentifier("settings.appData.toggle")
                if enabled {
                    ForEach(AppDataFamily.allCases, id: \.self) { family in
                        LabeledContent(family.rawValue, value: label(routes[family]) + (routes[family] == .suspended ? reasons[family].map { " (\($0))" } ?? "" : "")).font(.amb(.caption))
                            .accessibilityIdentifier("settings.appData.\(family.rawValue)")
                    }
                }
            } header: { Text("App Data (advanced)") } footer: {
                Text("Off by default. Turn on only for a Tower whose workspaces serve personal state through App Data. Read positions use it only in a workspace whose own capabilities report the approved App Data release; everything else stays on the usual routes. Other Towers are never asked.")
            }
            .task(id: model.selectedWorkspace?.id) { enabled = AppDataCapabilities.shared.optIn.allows(origin); await load() }
        }
    }
    private func load() async { if let boundary { routes = await AppDataCapabilities.shared.summary(boundary); reasons = await AppDataCapabilities.shared.reasons(boundary) } }
    private func label(_ route: AppDataRoute?) -> String {
        switch route { case .generic: "App Data"; case .typed: "Typed"; case .suspended: "Unavailable now"; case nil: "Not checked yet" }
    }
}

/// Connection status with Retry: the one place connection trouble is spelled out, instead of raw errors on each screen.
private struct ConnectionStatusRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let status = model.connectionStatus
        LabeledContent("Status") {
            HStack(spacing: 6) {
                if status == .reconnecting { ProgressView().controlSize(.small) }
                Text(status.label).foregroundStyle(status == .lost ? Amb.warning : Amb.foreground)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.connection.status")
        if status != .connected {
            Button("Retry") { model.retryConnection() }
                .accessibilityIdentifier("settings.connection.retry")
        }
    }
}

/// The diagnostics text, built when the share sheet asks for it.
private struct DiagnosticsExport: Transferable {
    let model: AppModel
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { item in
            Data(await item.model.diagnosticsText().utf8)
        }
    }
}

/// Both Mac and iPhone use this section and the selected workspace's existing sync owner/store.
private struct AttentionTypesSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var snapshot = LiveQuery<AttentionPreferenceState>(initial: AttentionPreferenceState())
    @State private var busy = false
    @State private var error: String?
    private var boundary: WorkspaceBoundary? { model.selectedWorkspaceBoundary }
    var body: some View {
        Section {
            if let workspace = model.selectedWorkspace, boundary != nil {
                Text(workspace.label).font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                ForEach(AttentionTypes.kinds, id: \.self) { kind in
                    Toggle(label(kind), isOn: Binding(get: { snapshot.value.types.allows(kind) }, set: { on in save(kind, on: on) }))
                        .disabled(busy || !snapshot.value.loaded || snapshot.value.pending != nil || !snapshot.value.types.editable || !model.canRead)
                        .accessibilityIdentifier("settings.attentionTypes.\(kind)")
                }
                if busy { ProgressView() }
                if let message = error ?? snapshot.value.error { Text(message).font(.amb(.caption)).foregroundStyle(Amb.warning) }
                if !snapshot.value.types.editable { Text(AttentionPreferenceError.incompatible.localizedDescription).font(.amb(.caption)) }
                if snapshot.value.pending != nil { Text("Save not confirmed. The last confirmed choice remains active; Retry sends the same change safely.").font(.amb(.caption)) }
                Button("Retry sync") { refresh() }.disabled(busy)
                    .accessibilityIdentifier("settings.attentionTypes.retry")
            } else { Text("Select a workspace to choose attention types.") }
        } header: { Text("Unread and Mentions") } footer: {
            Text("Choose record types for attention lists, badges and unread Deck activity. Saved privately for your account in this workspace and shared across devices. Hidden records stay unread.")
        }
        .task(id: boundary?.id) {
            busy = false; error = nil
            guard let boundary, let store = model.store else { snapshot.pause(); return }
            snapshot.start(store: store, keepingValue: false, matches: { $0.table == .appState }) {
                try await store.reader.attentionPreference(boundary)
            }
            refresh()
        }
        .onChange(of: snapshot.value) { _, state in
            if state.loaded && state.pending == nil && state.error == nil { error = nil }
        }
        .onDisappear { snapshot.pause() }
    }
    private func label(_ kind: String) -> String {
        switch kind { case "chat": "Chats"; case "document": "Documents"; case "task": "Tasks"; case "file": "Files"; default: "Other" }
    }
    private func refresh() {
        guard let sync = model.sync, let connection = model.connection, let workspace = model.selectedWorkspace else { return }
        error = nil
        Task { await sync.refreshAttentionTypes(connection, workspace, force: true) }
    }
    private func save(_ kind: String, on: Bool) {
        guard !busy, let sync = model.sync, let connection = model.connection, let workspace = model.selectedWorkspace else { return }
        let selected = boundary
        busy = true; error = nil
        Task {
            do { try await sync.setAttentionType(connection, workspace, kind: kind, on: on) }
            catch { if boundary == selected { self.error = error.localizedDescription } }
            if boundary == selected { busy = false }
        }
    }
}
