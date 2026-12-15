import AmbulandoCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

// Scope and channel management opened from the sidebar, as on the web (sol `index.html` New channel, Channel settings,
// Settings › Scopes). Each change is one confirmed request to Tower through `ScopeChannelManager`; the sheet keeps what
// was typed until Tower answers, and says why if it refused. Channel and scope access (grants), the scope template
// wizard, starting channels and access controls are available in Manage Workspace.

/// Ends text editing so a result shown at the top of the form is not behind the keyboard.
@MainActor func endEditing() {
    #if os(iOS)
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    #else
    NSApp.keyWindow?.makeFirstResponder(nil)
    #endif
}

/// A Done button above the keyboard, so the actions under a text field can be reached.
struct KeyboardDone: ViewModifier {
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { endEditing() }.accessibilityIdentifier("keyboard.done")
            }
        }
    }
}

/// What a management action is doing now.
enum ManagementPhase: Equatable {
    case idle
    case working(String)
    case failed(ManagementError)
    case done(String)

    var isWorking: Bool { if case .working = self { true } else { false } }
}

/// Progress, refusal (with Retry when trying again can help) or confirmation under a management form.
/// Pins a management result above a form, where it stays visible however far the form is scrolled.
struct ManagementStatusInset: ViewModifier {
    let phase: ManagementPhase
    var retry: (() -> Void)?
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if phase != .idle {
                ManagementStatusView(phase: phase, retry: retry)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
        }
    }
}

struct ManagementStatusView: View {
    let phase: ManagementPhase
    var retry: (() -> Void)?

    var body: some View {
        switch phase {
        case .idle:
            EmptyView()
        case .working(let text):
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground) }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("manage.working")
        case .failed(let error):
            VStack(alignment: .leading, spacing: 6) {
                Notice(tone: error == .locked || isSaved(error) ? .warning : .error, text: error.localizedDescription)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("manage.error")
                if error.retryable, let retry {
                    Button { retry() } label: { Label("Retry", systemImage: "arrow.clockwise") }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("manage.retry")
                }
            }
        case .done(let text):
            Notice(tone: .success, text: text).accessibilityElement(children: .combine).accessibilityIdentifier("manage.done")
        }
    }

    private func isSaved(_ error: ManagementError) -> Bool { if case .savedButNotRefreshed = error { true } else { false } }
}

// MARK: New channel

extension View {
    /// A multi-line content editor inside an `AmbFormSheet` on the Mac: the same padded, bordered box as `AmbFormTextField`.
    /// The iPhone keeps the plain `Form` row.
    @ViewBuilder func ambFormEditorBox() -> some View {
        #if os(macOS)
        padding(8)
            .background(Amb.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Amb.borderStrong, lineWidth: 1).allowsHitTesting(false))
        #else
        self
        #endif
    }
}

/// sol "New channel": name, optional description and channel context prompt; in a DM scope, a member to message.
struct NewChannelSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let scope: ScopeRecord
    /// Called with the channel to open once the sheet has gone.
    let onCreated: (ChannelRecord) -> Void
    @State private var name = ""
    @State private var description = ""
    @State private var prompt = ""
    @State private var person: String?
    @State private var members: [MemberRecord] = []
    @State private var directoryLoading = true
    @State private var directoryError: String?
    @State private var accessMembers: [AdministrationRow] = []
    @State private var accessGroups: [AdministrationRow] = []
    @State private var grants: [InitialChannelGrant] = []
    #if os(macOS)
    @State private var loadingAccess = true
    @State private var actorsFresh = false
    @State private var groupsFresh = false
    @State private var confirmSharing = false
    @State private var showDescription = false
    @State private var showInstructions = false
    @State private var uncertain = false
    private var recipients: [MacRecipient] {
        MacRecipient.directory(accessMembers.filter { $0.fields["npub"] != model.connection?.signerNpub }, accessGroups)
    }
    #endif
    @State private var accessRecipient = ""
    @State private var accessLoadError: String?
    @State private var phase = ManagementPhase.idle

    private var isDirect: Bool { ManagementPermissions.isDirectMessageScope(scope) }
    private var candidates: [DirectMessagePlanner.Candidate] { DirectMessagePlanner.candidates(members: members, viewerNpub: model.connection?.signerNpub) }
    private var directoryKey: String { "directory:" + (model.selectedWorkspace?.id ?? "") }

    @FocusState private var nameFocused: Bool

    private var canCreate: Bool {
        #if os(macOS)
        if uncertain || (!grants.isEmpty && (loadingAccess || grants.contains { grant in !recipients.contains { $0.id == grant.id } })) { return false }
        #endif
        return !phase.isWorking && (isDirect ? person != nil : !name.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        presentation
            .interactiveDismissDisabled(phase.isWorking)
            .task {
                if isDirect { await loadDirectory() } else { await loadAccessRecipients() }
            }
            .task {
                guard isDirect, let store = model.store, let workspace = model.selectedWorkspace else { return }
                let changes = await store.changes.stream()
                for await keys in changes {
                    guard !Task.isCancelled else { return }
                    if keys.contains(where: { $0.table == .members && $0.workspaceId == workspace.id }) { await readDirectory() }
                }
            }
            .onChange(of: model.syncStatus) { _, status in
                guard isDirect else { return }
                Task { await readDirectory(status: status) }
            }
            .onChange(of: model.selectedWorkspaceBoundary) { _, _ in dismiss() }
            .onChange(of: model.connection?.id) { _, _ in dismiss() }
    }

    @ViewBuilder private var presentation: some View {
        #if os(macOS)
        AmbFormSheet(
            title: isDirect ? "New direct message" : "New channel", message: isDirect ? nil : scope.name + (name.isEmpty ? "" : "  /  #" + name), confirmTitle: "Create", confirmEnabled: canCreate,
            working: phase.isWorking, confirmIdentifier: "newChannel.create", cancelIdentifier: "newChannel.cancel",
            width: 520, scrolls: true,
            onCancel: { dismiss() }, onConfirm: create
        ) {
            fields
        }
        .disabled(phase.isWorking)
        .modifier(ManagementStatusInset(phase: phase, retry: uncertain ? nil : { create() }))
        .confirmationDialog("Create with these grants?", isPresented: $confirmSharing, titleVisibility: .visible) {
            Button("Create and share") { submitCreation() }
        } message: {
            Text("Managers can change settings and share access. Group access can extend to future members. Full membership is unverified.")
        }
        .onAppear { if !isDirect { nameFocused = true } }
        #else
        NavigationStack {
            Form { fields }
                .modifier(KeyboardDone())
                .modifier(ManagementStatusInset(phase: phase, retry: create))
                .navigationTitle(isDirect ? "New direct message" : "New channel")
                .inlineTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(phase.isWorking).accessibilityIdentifier("newChannel.cancel") }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") { create() }
                            .disabled(!canCreate)
                            .accessibilityIdentifier("newChannel.create")
                    }
                }
        }
        #endif
    }

    @ViewBuilder private var fields: some View {
        #if os(macOS)
        if isDirect { AmbFormSection(title: "Scope") { Text(scope.name).foregroundStyle(Amb.mutedForeground) } }
        #else
        AmbFormSection(title: "Scope") { Text(scope.name).foregroundStyle(Amb.mutedForeground) }
        #endif
        if isDirect {
            AmbFormSection(title: "Direct message", footer: "An existing conversation with this person opens instead of a new one.") {
                if directoryLoading && candidates.isEmpty {
                    HStack(spacing: 8) { ProgressView(); Text("Loading people and agents…").foregroundStyle(Amb.mutedForeground) }
                        .accessibilityIdentifier("newChannel.loading")
                } else if candidates.isEmpty {
                    Text(directoryError ?? "No other people or agents are available in this workspace yet.")
                        .foregroundStyle(Amb.mutedForeground).accessibilityIdentifier("newChannel.empty")
                } else {
                    #if os(macOS)
                    MacIdentitySearch(label: "Find a person or agent", choices: candidates.map {
                        MacRecipient(id: $0.id, name: $0.title, kind: $0.isAgent ? "Agent" : "Person")
                    }, selected: person, direct: true) { person = $0 }
                    #else
                    ForEach(candidates) { candidate in
                        Button { person = candidate.id } label: {
                            HStack {
                                Text(candidate.title + (candidate.isAgent ? " · agent" : ""))
                                Spacer()
                                if person == candidate.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(person == candidate.id ? .isSelected : [])
                        .accessibilityIdentifier("newChannel.recipient.\(candidate.id)")
                    }
                    #endif
                }
                if let directoryError, !candidates.isEmpty {
                    Text(directoryError).font(.amb(.caption)).foregroundStyle(.secondary)
                }
                if directoryError != nil {
                    Button("Retry people") { Task { await loadDirectory() } }.accessibilityIdentifier("newChannel.retryPeople")
                }
            }
        } else {
            #if os(macOS)
            // The Mac sheet leads with what is being created; access follows, so the name is never scrolled away.
            channelContentFields
            #else
            accessSection
            channelContentFields
            #endif
        }
    }

    @ViewBuilder private var accessSection: some View {
        AmbFormSection(title: "Channel access") {
            Text("You receive Manage access. Add people or groups below; leaving this list empty keeps the channel private to you. Scope roles do not share channel content.")
                .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            AmbFormRow(label: "Add person or group") {
                Picker("Add person or group", selection: $accessRecipient) {
                    Text("Choose a recipient").tag("")
                    ForEach(accessMembers.filter { $0.fields["npub"] != model.connection?.signerNpub }) { row in Text("Person or agent · " + row.title).tag("actor:" + row.id) }
                    ForEach(accessGroups) { row in Text("Group · " + row.title).tag("group:" + row.id) }
                }.accessibilityIdentifier("newChannel.accessRecipient")
            }
            Button("Add access") {
                let parts = accessRecipient.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return }
                let row = InitialChannelGrant(principalType: parts[0], principalId: parts[1])
                if !grants.contains(where: { $0.id == row.id }) { grants.append(row) }
                accessRecipient = ""
            }.disabled(accessRecipient.isEmpty).accessibilityIdentifier("newChannel.addAccess")
            ForEach($grants) { $grant in
                VStack(alignment: .leading) {
                    Text((grant.principalType == "group" ? accessGroups : accessMembers).first { $0.id == grant.principalId }?.title ?? grant.principalId)
                    Picker("Access", selection: $grant.access) {
                        Text("View").tag("view"); Text("Contribute").tag("contribute"); Text("Manage").tag("manage")
                    }
                    Button("Remove", role: .destructive) { grants.removeAll { $0.id == grant.id } }
                }
            }
            if let accessLoadError {
                Text(accessLoadError).font(.amb(.caption)).foregroundStyle(.secondary)
                Button("Retry recipients") { Task { await loadAccessRecipients() } }.accessibilityIdentifier("newChannel.retryRecipients")
            }
        }
    }

    @ViewBuilder private var channelContentFields: some View {
        #if os(macOS)
        AmbFormTextField(label: "Channel name", text: $name, prompt: "e.g. general, design, ops", identifier: "newChannel.name",
                         focus: $nameFocused, onSubmit: create)
        AmbFormSection(title: "Who has access?") {
            Text("You · Manage").fontWeight(.medium)
            if grants.isEmpty { Text("Private to you").foregroundStyle(.secondary) }
            MacSharingDraft(choices: recipients, rows: $grants, loading: loadingAccess)
            if let accessLoadError {
                Text(accessLoadError)
                Button("Retry recipients") { Task { await loadAccessRecipients() } }.disabled(loadingAccess)
            }
        }
        Button("Description", systemImage: showDescription ? "chevron.down" : "chevron.right") {
            nameFocused = false
            showDescription.toggle()
        }.buttonStyle(.plain).font(.headline)
            .accessibilityValue(showDescription ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("newChannel.showDescription")
        if showDescription {
            WorkspaceContentTextEntry(text: $description, placeholder: "What's this channel about?", field: "new-channel-description-\(scope.id)", focusWhenExpanded: true)
                .accessibilityIdentifier("newChannel.description")
                .ambFormEditorBox()
        }
        Button("Agent instructions", systemImage: showInstructions ? "chevron.down" : "chevron.right") {
            nameFocused = false
            showInstructions.toggle()
        }.buttonStyle(.plain).font(.headline)
            .accessibilityValue(showInstructions ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("newChannel.showPrompt")
        if showInstructions {
            WorkspaceContentTextEntry(text: $prompt, placeholder: "Context agents get in this channel", field: "channel-context-\(scope.id)", focusWhenExpanded: true).lineLimit(2...6)
                .accessibilityIdentifier("newChannel.prompt")
                .ambFormEditorBox()
        }
        #else
        Section("Channel name") {
            TextField("Channel name", text: $name, prompt: Text("e.g. general, design, ops"))
                .noCapitalization()
                .accessibilityIdentifier("newChannel.name")
        }
        Section("Description (optional)") {
            WorkspaceContentTextEntry(text: $description, placeholder: "What's this channel about?", field: "new-channel-description-\(scope.id)").accessibilityIdentifier("newChannel.description")
        }
        Section {
            WorkspaceContentTextEntry(text: $prompt, placeholder: "Context agents get in this channel", field: "channel-context-\(scope.id)").lineLimit(2...6)
                .accessibilityIdentifier("newChannel.prompt")
        } header: { Text("Channel context prompt (optional)") }
        #endif
    }

    /// Shows the cached directory at once, then asks Tower for the current one; the sheet re-reads when that finishes.
    private func loadDirectory() async {
        guard let workspace = model.selectedWorkspace, let connection = model.connection,
              let sync = model.sync, model.canRead, workspace.id == scope.workspaceId else {
            directoryLoading = false
            directoryError = "Unlock and reopen this workspace to load people and agents."
            return
        }
        let boundary = model.selectedWorkspaceBoundary
        let key = directoryKey
        directoryError = nil
        await readDirectory()
        guard model.selectedWorkspaceBoundary == boundary, model.connection?.id == connection.id else { return }
        directoryLoading = true
        // Subscribe before enqueueing, then inspect the actual keyed state (UI status is throttled).
        let changes = await sync.engine.statusStream()
        await sync.refreshDirectory(connection, workspace, priority: .visible, force: true)
        for await _ in changes {
            let status = await sync.engine.snapshot
            guard !Task.isCancelled, model.selectedWorkspaceBoundary == boundary,
                  model.connection?.id == connection.id else { return }
            await readDirectory(status: status)
            if !status.running.contains(key), !status.queued.contains(key) { return }
        }
    }

    private func readDirectory(status: SyncSnapshot? = nil) async {
        guard let store = model.store, let workspace = model.selectedWorkspace, let connection = model.connection,
              workspace.id == scope.workspaceId else { return }
        let boundary = model.selectedWorkspaceBoundary
        let rows = (try? await store.reader.directoryMembers(workspaceId: workspace.id)) ?? []
        guard !Task.isCancelled, model.selectedWorkspaceBoundary == boundary,
              model.selectedWorkspace?.id == workspace.id, model.connection?.id == connection.id else { return }
        // Reassigning equal data can dismiss the system Picker while its menu is open.
        if members != rows { members = rows }
        if let selected = person, !rows.contains(where: { $0.npub == selected }) { person = nil }
        let state = status ?? model.syncStatus
        directoryLoading = state.running.contains(directoryKey) || state.queued.contains(directoryKey)
        if !directoryLoading, let error = state.errors[directoryKey] {
            directoryError = "People could not be refreshed: \(error)"
        } else if !directoryLoading, state.connectionFailures.contains(directoryKey) {
            directoryError = "People could not be refreshed. Check your connection and retry."
        } else if !directoryLoading { directoryError = nil }
    }

    private func loadAccessRecipients() async {
        #if os(macOS)
        loadingAccess = true
        actorsFresh = false
        groupsFresh = false
        defer { loadingAccess = false }
        #endif
        guard let store = model.store, let workspace = model.selectedWorkspace, let connection = model.connection, let manager = model.manager else { return }
        #if os(macOS)
        if accessMembers.isEmpty {
            accessMembers = (try? await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .members)) ?? []
            accessGroups = (try? await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)) ?? []
        }
        #endif
        accessLoadError = nil
        do {
            try await manager.refreshAdministration(connection, workspace, list: .members)
            let rows = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .members)
            guard model.selectedWorkspace?.id == workspace.id, model.connection?.id == connection.id else { return }
            accessMembers = rows
            #if os(macOS)
            actorsFresh = true
            #endif
        } catch { accessLoadError = "Recipients could not be refreshed. Retry below; your channel draft is kept." }
        #if os(macOS)
        if (try? await manager.refreshAdministration(connection, workspace, list: .groups)) != nil,
           let rows = try? await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups),
           model.selectedWorkspace?.id == workspace.id, model.connection?.id == connection.id {
            accessGroups = rows
            groupsFresh = true
            return
        }
        #endif
        // Group choices come from existing management routes, never inferred ownership or guessed membership.
        if let access = try? await manager.scopeAccess(connection, workspace, scope: scope.id), !access.groups.isEmpty {
            guard model.selectedWorkspace?.id == workspace.id, model.connection?.id == connection.id else { return }
            accessGroups = access.groups
            #if os(macOS)
            groupsFresh = true
            #endif
        } else if (try? await manager.refreshAdministration(connection, workspace, list: .groups)) != nil {
            let rows = (try? await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)) ?? []
            guard model.selectedWorkspace?.id == workspace.id, model.connection?.id == connection.id else { return }
            accessGroups = rows
        } else {
            accessLoadError = accessLoadError ?? "Group choices are unavailable with your current access. You can retry or choose individual recipients."
        }
    }

    private func create() {
        #if os(macOS)
        if grants.contains(where: { $0.access == "manage" || $0.principalType == "group" }) {
            confirmSharing = true
            return
        }
        #endif
        submitCreation()
    }

    private func submitCreation() {
        guard canCreate else { return }
        let scopeId = scope.id, name = name, description = description, prompt = prompt, grants = grants
        let expectedWorkspace = scope.workspaceId, expectedConnection = model.connection?.id
        guard !isDirect || person != nil else { return }
        guard !phase.isWorking else { return }
        endEditing(); phase = .working(isDirect ? "Opening the conversation…" : "Creating the channel…")
        let person = person
        Task {
            #if os(macOS)
            if !grants.isEmpty {
                let beforeGroups = accessGroups, beforeMembers = accessMembers
                await loadAccessRecipients()
                let valid = grants.allSatisfy { grant in
                    if grant.principalType == "group" {
                        return groupsFresh && accessGroups == beforeGroups && accessGroups.contains { $0.id == grant.principalId }
                    }
                    guard actorsFresh, let actor = accessMembers.first(where: { $0.id == grant.principalId }) else { return false }
                    return beforeMembers.contains(actor)
                }
                guard valid, !Task.isCancelled else {
                    phase = .failed(.invalid("Recipients changed or could not be verified. Review the refreshed draft before creating."))
                    return
                }
            }
            #endif
            let result = await model.manage { manager, connection, workspace in
                guard workspace.id == expectedWorkspace, connection.id == expectedConnection else {
                    throw ManagementError.invalid("The workspace changed. Reopen the recipient picker.")
                }
                if let person {
                    return try await manager.createDirectMessage(connection, workspace, scopeId: scopeId, participantNpub: person)
                }
                return try await manager.createChannel(connection, workspace, scopeId: scopeId, name: name, description: description, contextPrompt: prompt, grants: grants)
            }
            switch result {
            case .success(let channel): onCreated(channel); dismiss()
            case .failure(let error):
                #if os(macOS)
                if !isDirect {
                    switch error {
                    case .offline, .unexpected, .savedButNotRefreshed:
                        uncertain = true
                        phase = .failed(.unexpected(error.localizedDescription + " Check the channel list before creating again. Automatic retry is disabled."))
                        return
                    default: break
                    }
                }
                #endif
                phase = .failed(error)
            }
        }
    }
}

// MARK: Channel settings

/// sol "Channel settings": name, position, context prompt and archive for members with Manage access; everyone sees the
/// channel's name, participants and scope.
struct ChannelSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let channelId: String
    @State private var name = ""
    @State private var prompt = ""
    @State private var position = 1
    @State private var phase = ManagementPhase.idle
    @State private var confirmArchive = false
    @State private var loaded = false
    @State private var showMoveScope = false

    var body: some View {
        let nav = model.navigation.value
        NavigationStack {
            Group {
                if let channel = nav.channel(channelId) {
                    form(channel, nav)
                } else {
                    EmptyNote(title: "Channel not available", systemImage: "number", detail: "It was archived or you no longer have access.")
                }
            }
            .modifier(KeyboardDone())
            .modifier(ManagementStatusInset(phase: phase))
            #if os(macOS)
            .navigationTitle("Manage channel")
            #else
            .navigationTitle("Channel settings")
            #endif
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(phase.isWorking) } }
            .interactiveDismissDisabled(phase.isWorking)
        }
        #if os(macOS)
        .macSheetSize(minWidth: min(500, (NSScreen.main?.visibleFrame.width ?? 860) - 80),
                      idealWidth: 860, minHeight: 420, idealHeight: 680)
        #endif
        .onAppear { model.loadMembership(force: true) }
    }

    @ViewBuilder private func form(_ channel: ChannelRecord, _ nav: NavigationSnapshot) -> some View {
        let siblings = nav.groups.first { $0.id == channel.scopeId }?.channels ?? []
        let index = (siblings.firstIndex { $0.id == channel.id } ?? 0) + 1
        let canManage = ManagementPermissions.canManage(channel, membership: model.membership)
        Form {
            Section {
                #if os(macOS)
                Text("General").font(.headline)
                if !SidebarNavigation.isDirectMessageChannel(channel) {
                    LabeledContent("Description", value: channel.channelDescription ?? "None")
                }
                #endif
                LabeledContent("Channel", value: "#" + nav.label(channel))
                LabeledContent("Scope", value: nav.scope(channel.scopeId)?.name ?? "—")
                let participants = SidebarNavigation.participants(channel)
                if !participants.isEmpty {
                    LabeledContent("Participants", value: "\(participants.count)")
                } else if SidebarNavigation.isDirectMessageChannel(channel) {
                    Text("Participant identity unavailable. Refresh before starting a new conversation.").foregroundStyle(.secondary)
                }
            }
            #if !os(macOS)
            if !SidebarNavigation.isDirectMessageChannel(channel) {
                ChannelNotificationSettingsSection(channel: channel)
            }
            #endif
            if canManage {
                #if os(macOS)
                macManageSections(channel, nav, siblings: siblings, index: index)
                #else
                Section {
                    TextField("Channel name", text: $name).noCapitalization().accessibilityIdentifier("channelSettings.name")
                    Button("Rename channel") { rename(channel) }
                        .disabled(phase.isWorking || name.trimmingCharacters(in: .whitespaces).isEmpty || name == channel.name)
                        .accessibilityIdentifier("channelSettings.rename")
                } header: { Text("Channel name") }
                Section {
                    Stepper("Position \(position) of \(siblings.count)", value: $position, in: 1...max(1, siblings.count))
                        .accessibilityIdentifier("channelSettings.position")
                    Button("Move to position \(position)") { move(channel) }
                        .disabled(phase.isWorking || position == index)
                        .accessibilityIdentifier("channelSettings.move")
                } header: { Text("Order in \(nav.scope(channel.scopeId)?.name ?? "scope")") }
                Section {
                    WorkspaceContentTextEntry(text: $prompt, placeholder: "Context agents get in this channel", field: "channel-context-\(channel.id)").lineLimit(2...8)
                        .accessibilityIdentifier("channelSettings.prompt")
                    Button("Save context prompt") { savePrompt(channel) }
                        .disabled(phase.isWorking || prompt == channel.contextPrompt)
                        .accessibilityIdentifier("channelSettings.savePrompt")
                } header: { Text("Channel context prompt") }
                #endif
            } else {
                Section {
                    Text(model.membership == nil && model.isUnlocked ? "Checking your access…"
                         : "You need Manage access to rename, reorder or archive this channel.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                        .accessibilityIdentifier("channelSettings.readOnly")
                    if !channel.contextPrompt.isEmpty { LabeledContent("Context prompt", value: channel.contextPrompt) }
                }
            }
            #if os(macOS)
            if !canManage { macAccessLink(channel) }
            #endif
            if canManage && ChannelMoveEligibility.supports(channel, source: nav.scope(channel.scopeId)) {
                Section {
                    #if os(macOS)
                    Text("Advanced").font(.headline)
                    #endif
                    Button("Move to scope…") { showMoveScope = true }
                        .disabled(phase.isWorking)
                        .accessibilityIdentifier("channelSettings.moveToScope")
                }
            }
            #if !os(macOS)
            Section {
                if let workspace = model.selectedWorkspace, let connection = model.connection {
                    NavigationLink("Review and edit channel access") {
                        ChannelAccessSettingsPage(channel: channel, workspace: workspace, connection: connection)
                    }.accessibilityIdentifier("channelSettings.access")
                }
            } header: { Text("Channel access") }
            #endif
            if canManage {
                Section {
                    Button("Archive channel", role: .destructive) { confirmArchive = true }
                        .disabled(phase.isWorking)
                        .accessibilityIdentifier("channelSettings.archive")
                }
            }
            #if os(macOS)
            if !SidebarNavigation.isDirectMessageChannel(channel) {
                ChannelNotificationSettingsSection(channel: channel)
            }
            #endif
        }
        .macGroupedForm()
        .sheet(isPresented: $showMoveScope) { ChannelMoveScopeSheet(channelId: channelId) }
        .onAppear {
            guard !loaded else { return }
            loaded = true; name = channel.name; prompt = channel.contextPrompt; position = index
        }
        // A sync or a successful move changes the stored position: the stepper follows unless the user is choosing.
        .onChange(of: index) { _, now in if !phase.isWorking { position = now } }
        .confirmationDialog("Archive #\(nav.label(channel))?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive channel", role: .destructive) {
                run("Archiving…", done: "Channel archived.") { m, c, w in try await m.archiveChannel(c, w, channel: channel) }
            }
        } message: {
            Text("This archives the channel, including nonempty channels. Stored tasks, documents, messages and files remain intact in Tower; the channel is no longer accessible to anyone.")
        }
    }

    #if os(macOS)
    @ViewBuilder private func macAccessLink(_ channel: ChannelRecord) -> some View {
        if let workspace = model.selectedWorkspace, let connection = model.connection {
            Section("Access") {
                NavigationLink("Who has access?") {
                    ChannelAccessSettingsPage(channel: channel, workspace: workspace, connection: connection)
                }.accessibilityIdentifier("channelSettings.access")
            }
        }
    }

    /// The Mac form: each value with its action on the same row, and a context editor tall enough to read and edit
    /// (the column form clipped it and repeated the section names as row labels).
    @ViewBuilder private func macManageSections(_ channel: ChannelRecord, _ nav: NavigationSnapshot, siblings: [ChannelRecord], index: Int) -> some View {
        Section {
            HStack(spacing: 8) {
                TextField("Channel name", text: $name, prompt: Text("Channel name"))
                    .labelsHidden().textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("channelSettings.name")
                Button("Rename") { rename(channel) }
                    .disabled(phase.isWorking || name.trimmingCharacters(in: .whitespaces).isEmpty || name == channel.name)
                    .accessibilityIdentifier("channelSettings.rename")
            }
        } header: { Text("Channel name") }
        macAccessLink(channel)
        Section {
            WorkspaceContentTextEntry(text: $prompt, placeholder: "Context agents get in this channel", field: "channel-context-\(channel.id)",
                                      macEditorHeight: 150)
                .padding(8)
                .overlay(RoundedRectangle(cornerRadius: Amb.radiusControl).stroke(Amb.border, lineWidth: 1))
                .accessibilityIdentifier("channelSettings.prompt")
            HStack {
                Text("Agents get this context in the channel.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                Spacer(minLength: 8)
                Button("Save context prompt") { savePrompt(channel) }
                    .disabled(phase.isWorking || prompt == channel.contextPrompt)
                    .accessibilityIdentifier("channelSettings.savePrompt")
            }
        } header: { Text("Agents · Instructions") }
        Section {
            HStack(spacing: 8) {
                Text("Position \(position) of \(siblings.count)").monospacedDigit()
                Stepper("Position", value: $position, in: 1...max(1, siblings.count)).labelsHidden()
                    .accessibilityLabel("Position \(position) of \(siblings.count)")
                    .accessibilityIdentifier("channelSettings.position")
                Spacer(minLength: 8)
                Button("Move to position \(position)") { move(channel) }
                    .disabled(phase.isWorking || position == index)
                    .accessibilityIdentifier("channelSettings.move")
            }
        } header: { Text("Order in \(nav.scope(channel.scopeId)?.name ?? "scope")") }
    }
    #endif

    private func rename(_ channel: ChannelRecord) {
        let name = name
        run("Renaming…", done: "Channel renamed.") { m, c, w in _ = try await m.renameChannel(c, w, channelId: channel.id, name: name) }
    }

    private func move(_ channel: ChannelRecord) {
        let position = position
        run("Moving…", done: "Channel order saved.") { m, c, w in try await m.moveChannel(c, w, channel: channel, position: position) }
    }

    private func savePrompt(_ channel: ChannelRecord) {
        let prompt = prompt
        run("Saving…", done: "Channel context settings saved.") { m, c, w in _ = try await m.saveContextPrompt(c, w, channel: channel, prompt: prompt) }
    }

    private func run(_ working: String, done: String, _ body: @escaping @Sendable (ScopeChannelManager, ConnectionRecord, WorkspaceRecord) async throws -> Void) {
        endEditing(); phase = .working(working)
        Task {
            switch await model.manage(body) {
            case .success: phase = .done(done)
            case .failure(let error): phase = .failed(error)
            }
        }
    }
}

// MARK: Manage scopes

/// sol Settings › Scopes: your personal scope order (Move up / Move down), and for scopes you manage, rename and
/// archive; New scope where you may create one.
struct ScopeManagementSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var phase = ManagementPhase.idle

    var body: some View {
        let nav = model.navigation.value
        let ordered = nav.groups.map(\.scope).filter(ManagementPermissions.isPersonallyOrdered)
        let others = nav.groups.map(\.scope).filter { !ManagementPermissions.isPersonallyOrdered($0) }
        NavigationStack {
            List {
                Section {
                    ForEach(Array(ordered.enumerated()), id: \.element.id) { index, scope in
                        HStack(spacing: 6) {
                            NavigationLink(value: scope.id) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(scope.name).foregroundStyle(Amb.foreground).appRowTextSize()
                                    Text(ManagementPermissions.canManage(scope, membership: model.membership) ? "You manage this scope" : "View only")
                                        .font(.amb(.caption)).foregroundStyle(Amb.mutedForeground)
                                }
                            }
                            .accessibilityIdentifier("scopes.row.\(scope.name)")
                            moveButton("chevron.up", "Move \(scope.name) up", enabled: index > 0) { move(ordered, from: index, by: -1) }
                            moveButton("chevron.down", "Move \(scope.name) down", enabled: index < ordered.count - 1) { move(ordered, from: index, by: 1) }
                        }
                    }
                } header: { Text("Your scope order") } footer: {
                    Text("This order is yours: it changes the sidebar on every device you use, not for anyone else.")
                }
                if !others.isEmpty {
                    Section("Direct messages and system scopes") { ForEach(others) { Text($0.name).foregroundStyle(Amb.mutedForeground).appRowTextSize() } }
                }
                Section {
                    if ManagementPermissions.canCreateScope(model.membership) {
                        NavigationLink("New scope", value: "new").accessibilityIdentifier("scopes.new")
                    } else {
                        Text(model.membership == nil ? "Checking your access…" : "You don't have permission to create scopes in this workspace.")
                            .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    }
                } footer: {
                    Text("Use Manage Workspace › Scopes & Channels for staged template setup, and Permissions for scope and channel access.")
                }
            }
            .modifier(ManagementStatusInset(phase: phase))
            .navigationTitle("Manage scopes")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(phase.isWorking) } }
            .navigationDestination(for: String.self) { id in
                if id == "new" { ScopeEditView(scope: nil) } else if let scope = nav.scope(id) { ScopeEditView(scope: scope) }
                else { EmptyNote(title: "Scope not available", systemImage: "square.stack", detail: "It was archived or you no longer have access.") }
            }
            .interactiveDismissDisabled(phase.isWorking)
        }
        .onAppear { model.loadMembership(force: true) }
    }

    private func moveButton(_ icon: String, _ label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 30, height: 30) }
            .buttonStyle(.borderless)
            .disabled(!enabled || phase.isWorking)
            .accessibilityLabel(label)
            .accessibilityIdentifier(label.replacingOccurrences(of: " ", with: "."))
    }

    private func move(_ scopes: [ScopeRecord], from index: Int, by offset: Int) {
        var order = scopes.map(\.id)
        order.swapAt(index, index + offset)
        let ids = order
        endEditing(); phase = .working("Saving your scope order…")
        Task {
            switch await model.manage({ m, c, w in try await m.saveScopeOrder(c, w, scopeIds: ids) }) {
            case .success: phase = .done("Personal scope order saved.")
            case .failure(let error): phase = .failed(error)
            }
        }
    }
}

/// Create a scope, or rename / describe / archive one you manage (sol scope form and delete confirmation).
struct ScopeEditView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let scope: ScopeRecord?
    @State private var name = ""
    @State private var description = ""
    @State private var phase = ManagementPhase.idle
    @State private var confirmArchive = false
    @State private var loaded = false

    var body: some View {
        let canManage = scope.map { ManagementPermissions.canManage($0, membership: model.membership) } ?? true
        Form {
            if scope == nil {
                Section {
                    Label("Scope settings", systemImage: "person.badge.key").font(.amb(.subheadline).weight(.semibold))
                    Text("This form creates a scope with your Manage access. Manage Workspace offers staged template/channel setup and permission controls.")
                        .font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scopeEdit.limited")
            }
            Section("Name") {
                TextField("Scope name", text: $name).disabled(!canManage).accessibilityIdentifier("scopeEdit.name")
            }
            Section("Description (optional)") {
                WorkspaceContentTextEntry(text: $description, placeholder: "What this scope is for", field: "scope-description-\(scope?.id ?? "new")").lineLimit(2...6).disabled(!canManage)
                    .accessibilityIdentifier("scopeEdit.description")
            }
            if !canManage {
                Section { Text("You need Manage access to change this scope.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground) }
            }
            if let scope, canManage {
                Section {
                    Button("Archive scope", role: .destructive) { confirmArchive = true }.disabled(phase.isWorking)
                        .accessibilityIdentifier("scopeEdit.archive")
                }
                .confirmationDialog("Archive \(scope.name)?", isPresented: $confirmArchive, titleVisibility: .visible) {
                    Button("Archive scope", role: .destructive) { archive(scope) }
                } message: {
                    Text("This archives the scope and all its channels, including nonempty channels. Stored tasks, documents, messages and files remain intact in Tower; archived channels are no longer accessible. There is no restore control in Flight Deck.")
                }
            }
        }
        .macGroupedForm()
        .modifier(KeyboardDone())
            .modifier(ManagementStatusInset(phase: phase))
            .navigationTitle(scope == nil ? "New scope" : scope!.name)
        .inlineTitle()
        .toolbar {
            if canManage {
                ToolbarItem(placement: .confirmationAction) {
                    Button(scope == nil ? "Create" : "Save") { save() }
                        .disabled(phase.isWorking || name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || (scope != nil && name == scope!.name && description == (scope!.description ?? "")))
                        .accessibilityIdentifier("scopeEdit.save")
                }
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true; name = scope?.name ?? ""; description = scope?.description ?? ""
        }
    }

    private func save() {
        let name = name, description = description, id = scope?.id
        endEditing(); phase = .working(id == nil ? "Creating the scope…" : "Saving…")
        Task {
            let result = await model.manage { m, c, w in
                if let id { try await m.updateScope(c, w, scopeId: id, name: name, description: description) }
                else { _ = try await m.createScope(c, w, name: name, description: description) }
            }
            switch result {
            case .success: if id == nil { dismiss() } else { phase = .done("Scope saved.") }
            case .failure(let error): phase = .failed(error)
            }
        }
    }

    private func archive(_ scope: ScopeRecord) {
        endEditing(); phase = .working("Archiving…")
        Task {
            switch await model.manage({ m, c, w in try await m.archiveScope(c, w, scopeId: scope.id) }) {
            case .success: dismiss()
            case .failure(let error): phase = .failed(error)
            }
        }
    }
}


/// A personal preference, available to readers as well as channel managers. Tower owns the saved choice.
private struct ChannelNotificationSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let channel: ChannelRecord
    @State private var preferences: ChannelNotificationPreferences?
    @State private var busy = false
    @State private var error: String?
    @State private var unsupported = false
    private var contextKey: String {
        [model.connection?.id ?? "", model.connection?.signerNpub ?? "", model.identity.npub ?? "", model.selectedWorkspace?.id ?? "", channel.workspaceId, channel.id].joined(separator: ":")
    }

    var body: some View {
        Section {
            if preferences != nil {
                Toggle("Mute except mentions", isOn: Binding(
                    get: { preferences?.entry(channel.id)?.mentionsOnly ?? false },
                    set: { save($0) }
                ))
                .disabled(busy || !model.isUnlocked || unsupported)
                .accessibilityIdentifier("channelSettings.mentionsOnly")
            } else if busy {
                ProgressView("Loading notification choice…")
            }
            if busy && preferences != nil {
                ProgressView("Updating notification choice…")
                    .accessibilityIdentifier("channelSettings.notificationProgress")
            }
            if let error {
                Text(error).font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
                    .accessibilityIdentifier("channelSettings.notificationError")
                if !unsupported { Button("Retry notification choice") { Task { await load() } }.disabled(busy) }
            }
            if !model.isUnlocked {
                Text("Unlock to change your notification choice.").font(.amb(.footnote)).foregroundStyle(Amb.mutedForeground)
            }
        } header: { Text("Your notifications") } footer: {
            Text("Quiet this channel’s push alerts and notification bell entries, except direct mentions of you. Saved across your devices. Messages and unread channel activity stay unchanged.")
        }
        .task(id: contextKey) { preferences = nil; busy = false; error = nil; unsupported = false; await load() }
        .onChange(of: scenePhase) { _, phase in if phase == .active && !busy { Task { await load() } } }
        .onChange(of: model.isUnlocked) { _, unlocked in if unlocked && !busy { Task { await load() } } }
    }

    @MainActor private func load() async {
        guard !busy, model.selectedWorkspace?.id == channel.workspaceId else { return }
        let key = contextKey
        busy = true; error = nil
        defer { if key == contextKey { busy = false } }
        do {
            let result = try await model.loadChannelNotificationPreferences()
            guard key == contextKey else { return }
            preferences = result; unsupported = false
        } catch {
            guard key == contextKey else { return }
            self.error = error.localizedDescription
            if case ChannelNotificationPreferenceError.unsupported = error { unsupported = true }
        }
    }

    private func save(_ mentionsOnly: Bool) {
        guard !busy, let known = preferences else { return }
        let key = contextKey
        busy = true; error = nil
        Task { @MainActor in
            defer { if key == contextKey { busy = false } }
            guard key == contextKey else { return }
            do {
                let updated = try await model.setChannelNotifications(channel, mentionsOnly: mentionsOnly, known: known)
                guard key == contextKey else { return }
                preferences = updated
            } catch {
                guard key == contextKey else { return }
                self.error = error.localizedDescription
                if case ChannelNotificationPreferenceError.changedElsewhere(let current) = error { preferences = current }
                if case ChannelNotificationPreferenceError.unsupported = error { unsupported = true }
            }
        }
    }
}

/// Shared iPhone/Mac flow: destination → authoritative access preview → explicit confirmation.
private struct ChannelMoveScopeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let channelId: String
    @State private var destination = ""
    @State private var preview: ChannelMovePreview?
    @State private var working = false
    @State private var error: String?
    @State private var uncertain = false

    var body: some View {
        NavigationStack {
            Form {
                if let channel = model.navigation.value.channel(channelId) {
                    Section {
                        Text("Move #\(model.navigation.value.label(channel)) with its conversations, tasks, documents and files. IDs and direct access grants stay the same.")
                        if preview == nil {
                            Picker("Destination scope", selection: $destination) {
                                Text("Choose a scope").tag("")
                                ForEach(model.navigation.value.groups.filter { ChannelMoveEligibility.destination($0.scope, channel: channel, membership: model.membership) }) { group in
                                    Text(group.scope.name).tag(group.scope.id)
                                }
                            }.accessibilityIdentifier("channelMove.destination")
                            Text("Tower checks management access to the channel and both scopes, plus permission to review channel grants, before a move is allowed.")
                                .font(.amb(.footnote)).foregroundStyle(.secondary)
                            Button("Preview access changes") { loadPreview() }
                                .disabled(destination.isEmpty || working)
                                .accessibilityIdentifier("channelMove.preview")
                        }
                    }
                    if let preview {
                        Section("Review access changes") {
                            Text("Destination: \(model.navigation.value.scope(preview.destinationScopeId)?.name ?? "Unavailable scope")")
                            Text(preview.accessSummary).textSelection(.enabled)
                            ForEach(Array(preview.warnings.enumerated()), id: \.offset) { _, warning in Text(warning) }
                            if uncertain {
                                Text("The response was interrupted. Retry the same confirmation to recover its result. Do not start a different move until the result is known.")
                            }
                            Button(uncertain ? "Retry same confirmation" : "Confirm move") { confirm(preview) }
                                .disabled(working).accessibilityIdentifier("channelMove.confirm")
                            if !uncertain {
                                Button("Choose another scope") { self.preview = nil; error = nil }.disabled(working)
                            }
                        }
                    }
                } else {
                    Text("This channel is no longer available. Refresh to check its location and access.")
                }
                if let error { Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("channelMove.error") } }
                if working { ProgressView("Checking Tower…") }
            }
            .macGroupedForm()
            .navigationTitle("Move to scope")
            .inlineTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(working) } }
            .interactiveDismissDisabled(working)
        }
        .macSheetSize(minWidth: 520, idealWidth: 620, minHeight: 420, idealHeight: 640)
    }

    private func loadPreview() {
        working = true; error = nil
        let destination = destination
        Task {
            let result = await model.manage { m, c, w in
                try await m.previewChannelMove(c, w, channelId: channelId, destinationScopeId: destination)
            }
            working = false
            switch result {
            case .success(let value): preview = value; uncertain = false
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func confirm(_ value: ChannelMovePreview) {
        working = true; error = nil
        Task {
            let result = await model.manage { m, c, w in try await m.confirmChannelMove(c, w, preview: value) }
            working = false
            switch result {
            case .success: dismiss()
            case .failure(let failure):
                error = failure.localizedDescription
                switch failure {
                case .offline, .unexpected, .savedButNotRefreshed: uncertain = true
                default: preview = nil; uncertain = false
                }
            }
        }
    }
}

/// Deck's scope-level plus starts a private conversation; a selected channel keeps its thread composer.
extension AppModel {
    var directMessageCreationScope: ScopeRecord? {
        guard context.channelId == nil, let scope = navigation.value.scope(context.scopeId),
              ManagementPermissions.isDirectMessageScope(scope) else { return nil }
        return scope
    }
}

private struct DirectMessageSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var scope: ScopeRecord?
    @State private var created: ChannelRecord?
    @State private var createdBoundary: WorkspaceBoundary?

    func body(content: Content) -> some View {
        content.sheet(item: $scope, onDismiss: {
            guard let channel = created else { return }
            created = nil
            let boundary = createdBoundary
            createdBoundary = nil
            guard boundary == model.selectedWorkspaceBoundary, channel.workspaceId == model.selectedWorkspace?.id else { return }
            model.selectContext(WorkContext(scopeId: channel.scopeId, channelId: channel.id))
            model.show(.chat)
        }) { scope in
            NewChannelSheet(scope: scope) {
                createdBoundary = model.selectedWorkspaceBoundary
                created = $0
            }
        }
    }
}

extension View {
    func newDirectMessageSheet(scope: Binding<ScopeRecord?>) -> some View {
        modifier(DirectMessageSheet(scope: scope))
    }
}
