import AmbulandoCore
import SwiftUI

/// Remote creation and configuration of Ambulando agents on any enrolled machine (storage 7; spec revision 3, rows 01–19).
/// The editor only saves signed editions in the workspace; the machine's owner session validates, asks its local owner
/// where required and applies them. Purpose, personality, AGENTS.md, memory, files and keys never appear here.
///
/// Views render the last snapshot held in memory; every read and save runs in a background task.
@MainActor @Observable
final class MacRemoteAgentEditorModel {
    struct Person: Identifiable, Hashable {
        let actorId: String
        let npub: String
        let label: String
        var id: String { actorId }
    }

    private(set) var snapshot: RemoteAgentEditorSnapshot?
    private(set) var people: [Person] = []
    private(set) var note: String?
    private(set) var boundaryId: String?
    private(set) var service: RemoteAgentEditorService?
    private var generation = UUID()

    /// The editor service of one enabled workspace on the current connection, or nil where it doesn't apply (generic
    /// workspace, not a member yet). Reads and writes are signed by this session's own key only.
    static func service(_ entry: EnabledWorkspaceEntry, reads: AgentWorkspaceReadCoordinator? = nil,
                        force: Bool = false) async throws -> RemoteAgentEditorService? {
        guard entry.enabled, let runtime = entry.runtime, let typed = runtime.typedInbox,
              let ownerNpub = entry.workspace.ownerNpub else { return nil }
        let reader = runtime.store.reader
        let workspaceId = entry.boundary.workspaceId
        let members = try await reader.members(workspaceId: workspaceId)
        guard let owner = members.first(where: { $0.npub == ownerNpub })?.actorId,
              let me = members.first(where: { $0.npub == entry.boundary.signerNpub })?.actorId else { return nil }
        let tables = try typed.remoteAgentEditorTables(ownerActorId: owner)
        let store: any RemoteAgentEditorStore = if let reads {
            CoalescedAgentDefinitionStore(base: tables, boundary: entry.boundary, ownerActorId: owner,
                                          coordinator: reads, forceReads: force)
        } else {
            tables
        }
        let boundary = entry.boundary
        return RemoteAgentEditorService(workspaceId: workspaceId, ownerActorId: owner, selfActorId: me, store: store, devices: {
            let list: [WorkspaceRoutineDevice]
            if let reads {
                list = try await reads.devices(for: boundary, force: force) { try await typed.routineDevices(.list) }
            } else {
                list = try await typed.routineDevices(.list)
            }
            return list.map { (id: $0.id, name: $0.name, revoked: $0.revoked, modelIds: $0.modelIds) }
        })
    }

    static func note(_ error: Error, owner: Bool) -> String? {
        switch (error as? FreshCoreError)?.code {
        case "agents_profile_unavailable":
            return owner ? "This workspace needs the Agents tables (version 7). Review them in NStack Schema." : nil
        case "standard_workspace_required": return "Remote agent setup is available in standard (unencrypted) workspaces."
        case let code?: return "Agent settings are unavailable right now (\(code))."
        case nil: return "Agent settings are unavailable right now. Check the connection."
        }
    }

    func refresh(_ model: AppModel, reads: AgentWorkspaceReadCoordinator? = nil, force: Bool = false) async {
        guard model.fixture == nil, let boundary = model.selectedWorkspaceBoundary,
              let entry = model.enabledWorkspaceEntries.first(where: { $0.boundary == boundary }) else {
            snapshot = nil
            service = nil
            note = nil
            boundaryId = nil
            return
        }
        let token = UUID()
        generation = token
        if boundaryId != boundary.id {
            snapshot = nil
            note = nil
            people = []
            boundaryId = boundary.id
        }
        let owner = entry.workspace.ownerNpub == boundary.signerNpub
        do {
            guard let service = try await Self.service(entry, reads: reads, force: force) else {
                guard generation == token else { return }
                self.service = nil
                note = nil
                return
            }
            let members = try await entry.runtime?.store.reader.members(workspaceId: boundary.workspaceId) ?? []
            let loaded = try await service.load()
            guard generation == token, model.selectedWorkspaceBoundary == boundary else { return }
            self.service = service
            snapshot = loaded
            note = nil
            people = members.filter { NostrKeys.isValidNpub($0.npub) && $0.npub == $0.npub.lowercased() }
                .map { Person(actorId: $0.actorId.lowercased(), npub: $0.npub, label: $0.kind == "agent" ? $0.label + " (agent)" : $0.label) }
                .sorted { ($0.label.lowercased(), $0.npub) < ($1.label.lowercased(), $1.npub) }
        } catch {
            guard generation == token else { return }
            note = Self.note(error, owner: owner)
        }
    }

    /// Other enabled workspaces this account owns, for passive backups.
    func backupTargets(_ model: AppModel) -> [EnabledWorkspaceEntry] {
        model.enabledWorkspaceEntries.filter {
            $0.boundary.id != boundaryId && $0.workspace.ownerNpub == $0.boundary.signerNpub && $0.runtime?.typedInbox != nil
        }.sorted { $0.workspace.label.lowercased() < $1.workspace.label.lowercased() }
    }
}

/// The Agents screen entry point: agents set up from this workspace, create, Chief of Staff and machine offers.
struct MacRemoteAgentsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui: MacUI?
    @State private var editor = MacRemoteAgentEditorModel()
    @State private var sheet: Sheet?

    enum Sheet: Identifiable {
        case create(RemoteAgentDraft), edit(String), delegates, machines
        var id: String {
            switch self {
            case .create: "create"
            case let .edit(id): "edit:" + id
            case .delegates: "delegates"
            case .machines: "machines"
            }
        }
    }

    private var visible: Bool {
        guard let snapshot = editor.snapshot else { return editor.note != nil }
        return snapshot.canEdit
    }

    var body: some View {
        Group {
            if visible { content }
        }
        .task(id: model.selectedWorkspaceBoundary?.id) {
            await editor.refresh(model, reads: ui?.agentDefinitions.reads)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await editor.refresh(model, reads: ui?.agentDefinitions.reads)
            }
        }
        .sheet(item: $sheet) { item in
            sheetView(item).frame(minWidth: 520, minHeight: 560)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Set up on enrolled machines").font(.amb(.footnote).weight(.semibold)).foregroundStyle(Amb.mutedForeground)
                Spacer()
                Button { Task { await editor.refresh(model, reads: ui?.agentDefinitions.reads, force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh agent settings").accessibilityIdentifier("agents.remote.refresh")
            }
            if let note = editor.note {
                Text(note).font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agents.remote.note")
            }
            if let snapshot = editor.snapshot {
                ForEach(snapshot.agents) { agent in row(agent, snapshot) }
                HStack {
                    Button("Create agent on a machine…") { sheet = .create(RemoteAgentDraft()) }
                        .disabled(!snapshot.canEdit).accessibilityIdentifier("agents.remote.create")
                    if snapshot.isOwner {
                        Button("Chief of Staff…") { sheet = .delegates }.accessibilityIdentifier("agents.remote.delegates")
                        Button("Machines…") { sheet = .machines }.accessibilityIdentifier("agents.remote.machines")
                    }
                }.font(.amb(.caption))
            }
        }
        .padding(12)
        .background(Amb.card, in: RoundedRectangle(cornerRadius: Amb.radiusPanel))
        .overlay(RoundedRectangle(cornerRadius: Amb.radiusPanel).stroke(Amb.border))
        .accessibilityIdentifier("agents.remote.section")
    }

    private func row(_ agent: RemoteAgentView, _ snapshot: RemoteAgentEditorSnapshot) -> some View {
        Button { sheet = .edit(agent.agentId) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.name).font(.amb(.subheadline).weight(.semibold)).foregroundStyle(Amb.foreground)
                Text(MacRemoteAgentEditorSheet.machineName(agent, snapshot) + " · " + agent.statusLine)
                    .font(.amb(.caption)).foregroundStyle(.secondary)
                let notes = [agent.chain.conflicts.isEmpty ? nil : "\(agent.chain.conflicts.count) superseded",
                             agent.chain.requested.rejected.isEmpty ? nil : "\(agent.chain.requested.rejected.count) not authorised",
                             agent.chain.ignored.isEmpty ? nil : "\(agent.chain.ignored.count) ignored"].compactMap { $0 }
                if !notes.isEmpty { Text(notes.joined(separator: " · ")).font(.amb(.caption)).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agents.remote.row." + agent.agentId)
    }

    @ViewBuilder private func sheetView(_ item: Sheet) -> some View {
        if let snapshot = editor.snapshot, let service = editor.service {
            switch item {
            case let .create(draft):
                MacRemoteAgentEditorSheet(editor: editor, service: service, snapshot: snapshot, agent: nil, initial: draft,
                                          close: { sheet = nil }, copy: { _ in })
            case let .edit(id):
                if let agent = snapshot.agent(id) {
                    MacRemoteAgentEditorSheet(editor: editor, service: service, snapshot: snapshot, agent: agent,
                                              initial: RemoteAgentDraft(editing: agent), close: { sheet = nil },
                                              copy: { sheet = .create(RemoteAgentDraft.copy(of: $0)) })
                } else { closedNote }
            case .delegates:
                MacRemoteAgentDelegatesSheet(editor: editor, service: service, snapshot: snapshot, close: { sheet = nil })
            case .machines:
                MacRemoteAgentMachinesSheet(editor: editor, service: service, snapshot: snapshot, close: { sheet = nil })
            }
        } else { closedNote }
    }

    private var closedNote: some View {
        VStack {
            Text("Agent settings changed. Close and open them again.")
            Button("Close") { sheet = nil }
        }.padding()
    }
}

/// Create (agent nil) or edit one agent. Save signs one edition and closes; the machine applies it in the background.
struct MacRemoteAgentEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui: MacUI?
    let editor: MacRemoteAgentEditorModel
    let service: RemoteAgentEditorService
    let snapshot: RemoteAgentEditorSnapshot
    let agent: RemoteAgentView?
    let initial: RemoteAgentDraft
    let close: () -> Void
    let copy: (RemoteAgentView) -> Void
    @State private var draft = RemoteAgentDraft()
    @State private var started = false
    @State private var newFolder = ""
    @State private var search = ""
    @State private var working = false
    @State private var error: String?

    static func machineName(_ agent: RemoteAgentView, _ snapshot: RemoteAgentEditorSnapshot) -> String {
        if agent.isBackupOnly { return "Homed in another workspace" }
        return snapshot.machines.first { $0.bindingId == agent.machineBindingId }?.name ?? "Machine " + agent.machineBindingId.prefix(8)
    }

    private var machines: [RemoteAgentMachine] {
        snapshot.machines.filter { ($0.bindingId == agent?.machineBindingId) || (!$0.revoked && (snapshot.isOwner || $0.offered)) }
    }
    private var delegate: Bool { !snapshot.isOwner }
    private var backupOnly: Bool { agent?.isBackupOnly == true }
    private var problem: String? { backupOnly ? nil : draft.problem(machines, editing: agent, delegate: delegate) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(agent == nil ? "Create agent" : (agent?.name ?? "Agent")).font(.amb(.title3).weight(.semibold)).padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if backupOnly { promoteForm } else { form }
                    if let message = error ?? problem {
                        Text(message).foregroundStyle(.secondary).accessibilityIdentifier("agents.remote.problem")
                    }
                }.padding().frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions.padding()
        }
        .onAppear {
            guard !started else { return }
            started = true
            draft = initial
        }
        .accessibilityIdentifier("agents.remote.editor")
    }

    @ViewBuilder private var header: some View {
        if let agent {
            Text(agent.statusLine).font(.amb(.caption)).foregroundStyle(.secondary).accessibilityIdentifier("agents.remote.status")
            if let npub = agent.status?.agentNpub, !npub.isEmpty {
                Text(npub).font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
            }
            if !agent.chain.conflicts.isEmpty {
                Text(agent.chain.conflicts.count == 1
                     ? "Another save of the same revision won, so one save was superseded and not applied. Save again to apply its settings on top of the current revision."
                     : "\(agent.chain.conflicts.count) saves were superseded by other saves of the same revision and were not applied. Save again to apply settings on top of the current revision.")
                    .font(.amb(.caption)).foregroundStyle(.orange).accessibilityIdentifier("agents.remote.superseded")
            }
        }
        Text("Purpose, personality and AGENTS.md stay on the machine, as do memory, files and keys. Saving is your approval; the machine checks it before applying.")
            .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var form: some View {
        TextField("Name", text: $draft.name).textFieldStyle(.roundedBorder).accessibilityIdentifier("agents.remote.name")
        if agent == nil {
            Picker(delegate ? "Machine the owner offers (permanent)" : "Machine (permanent)", selection: Binding(
                get: { draft.machineId ?? "" },
                set: { draft.machineId = $0.isEmpty ? nil : $0; draft.modelId = draft.modelChoices(machines).count == 1 ? draft.modelChoices(machines).first?.modelId : nil })) {
                Text("Choose…").tag("")
                ForEach(machines) { Text($0.name).tag($0.bindingId) }
            }.accessibilityIdentifier("agents.remote.machine")
            if machines.isEmpty {
                Text(delegate ? "The owner hasn't offered any machine for drafting yet." : "No machine is enrolled in Routines in this workspace yet.")
                    .font(.amb(.caption)).foregroundStyle(.secondary)
            }
        } else if let agent {
            LabeledContent("Machine (permanent)", value: Self.machineName(agent, snapshot))
        }
        Picker("Harness", selection: Binding(get: { draft.harness }, set: { harness in
            let keep = agent?.current?.settings.harness == harness ? agent?.current?.settings.modelId : nil
            draft.harness = harness
            draft.modelId = keep ?? (draft.modelChoices(machines).count == 1 ? draft.modelChoices(machines).first?.modelId : nil)
        })) {
            ForEach(AgentHarness.allCases, id: \.self) { Text(RemoteAgentEditor.label($0)).tag($0) }
        }.accessibilityIdentifier("agents.remote.harness")
        modelPicker
        Picker("Internet", selection: $draft.internet) {
            ForEach(AgentInternetMode.allCases, id: \.self) { Text(RemoteAgentEditor.label($0)).tag($0) }
        }.accessibilityIdentifier("agents.remote.internet")
        folders
        instructors
        if snapshot.isOwner, let agent, let widening = Optional(draft.widening(from: agent.baseline?.settings)), !widening.isEmpty {
            Text("Saving approves wider " + widening.joined(separator: ", ") + " than the last approved settings.")
                .font(.amb(.caption)).accessibilityIdentifier("agents.remote.widening")
        }
    }

    @ViewBuilder private var modelPicker: some View {
        let unchanged = agent?.current?.settings.harness == draft.harness ? agent?.current?.settings.modelId : nil
        let reported = draft.modelChoices(machines)
        let choices = reported + (unchanged.map { id in reported.contains { $0.modelId == id } ? [] : [(modelId: id, label: id.isEmpty ? "default" : id)] } ?? [])
        Picker("Model", selection: Binding(get: { draft.modelId ?? "\u{0}" }, set: { draft.modelId = $0 == "\u{0}" ? nil : $0 })) {
            Text("Choose…").tag("\u{0}")
            ForEach(choices, id: \.modelId) { Text($0.label).tag($0.modelId) }
        }.accessibilityIdentifier("agents.remote.model")
        if let note = draft.modelNote(machines) { Text(note).font(.amb(.caption)).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var folders: some View {
        Text("Folders on the machine").font(.amb(.subheadline).weight(.semibold))
        ForEach(Array(draft.folders.enumerated()), id: \.element.path) { index, folder in
            HStack {
                Text(folder.path).font(.caption.monospaced()).textSelection(.enabled)
                Spacer()
                Picker("", selection: Binding(get: { folder.mode }, set: { mode in
                    if let f = try? AgentFolder(path: folder.path, mode: mode) { draft.folders[index] = f }
                })) {
                    Text("Read only").tag(AgentFolder.Mode.readOnly)
                    Text("Read and write").tag(AgentFolder.Mode.readWrite)
                }.labelsHidden().fixedSize()
                Button("Remove") { draft.folders.remove(at: index) }.buttonStyle(.borderless)
            }
        }
        HStack {
            TextField("Absolute folder path", text: $newFolder).textFieldStyle(.roundedBorder).accessibilityIdentifier("agents.remote.folder")
            Button("Add") {
                guard let folder = try? AgentFolder(path: newFolder.trimmingCharacters(in: .whitespaces), mode: .readOnly) else {
                    error = "Use an absolute folder path without . or .. parts."
                    return
                }
                guard !draft.folders.contains(where: { $0.path == folder.path }) else { error = "Each folder can appear once."; return }
                draft.folders.append(folder)
                newFolder = ""
                error = nil
            }.disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    @ViewBuilder private var instructors: some View {
        let people = editor.people.filter { $0.actorId != snapshot.ownerActorId }
        let shown = people.filter { search.isEmpty || $0.label.localizedCaseInsensitiveContains(search) || $0.npub.localizedCaseInsensitiveContains(search) }
        DisclosureGroup("Instructors (\(draft.instructors.count))") {
            Text("The workspace owner can always instruct the agent. Instructors can send instructions and assign work; that grants no extra tools.")
                .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Find a name or npub", text: $search)
            ForEach(shown) { person in
                Toggle(isOn: Binding(get: { draft.instructors.contains(person.npub) }, set: { on in
                    if on { if !draft.instructors.contains(person.npub) { draft.instructors.append(person.npub) } }
                    else { draft.instructors.removeAll { $0 == person.npub } }
                })) {
                    VStack(alignment: .leading) {
                        Text(person.label)
                        Text(person.npub).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(draft.instructors.filter { npub in !people.contains { $0.npub == npub } }, id: \.self) { npub in
                Toggle(isOn: Binding(get: { true }, set: { if !$0 { draft.instructors.removeAll { $0 == npub } } })) {
                    Text(npub + " · no longer a member").font(.caption.monospaced())
                }
            }
        }.accessibilityIdentifier("agents.remote.instructors")
    }

    @ViewBuilder private var promoteForm: some View {
        Text("A backup of an agent based in another workspace. It's never applied unless the workspace owner makes this workspace its home.")
            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("agents.remote.backup")
        if let settings = agent?.current?.settings {
            LabeledContent("Name", value: settings.name)
            LabeledContent("Harness", value: RemoteAgentEditor.label(settings.harness))
            LabeledContent("Model", value: settings.modelId.isEmpty ? "default" : settings.modelId)
            if let created = agent?.head?.meta.createdAt { LabeledContent("Saved", value: created) }
        }
        if snapshot.isOwner {
            Picker("The machine's enrolment in this workspace", selection: Binding(get: { draft.machineId ?? "" },
                                                                                  set: { draft.machineId = $0.isEmpty ? nil : $0 })) {
                Text("Choose…").tag("")
                ForEach(machines.filter { !$0.revoked }) { Text($0.name).tag($0.bindingId) }
            }.accessibilityIdentifier("agents.remote.promote.machine")
            Text("The machine shows its own current settings and switches home only after its local owner approves. The previous home can no longer change the agent.")
                .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        HStack {
            Button("Close", action: close).keyboardShortcut(.cancelAction).disabled(working)
            Spacer()
            if working { ProgressView().controlSize(.small) }
            if let agent, backupOnly {
                if snapshot.isOwner {
                    Button("Make this workspace its home") {
                        run { _ = try await service.promote(agent.agentId, machineBindingId: draft.machineId ?? "") }
                    }.disabled(working || draft.machineId == nil).accessibilityIdentifier("agents.remote.promote")
                }
            } else {
                if let agent, agent.requested != nil {
                    let targets = editor.backupTargets(model)
                    if !targets.isEmpty {
                        Menu("Back up to…") {
                            ForEach(targets) { entry in
                                Button(entry.workspace.label) {
                                    run {
                                        guard let target = try await MacRemoteAgentEditorModel.service(entry, reads: ui?.agentDefinitions.reads) else { throw FreshCoreError("not_member") }
                                        _ = try await target.backup(agent)
                                    }
                                }
                            }
                        }.fixedSize().disabled(working).accessibilityIdentifier("agents.remote.backup.targets")
                    }
                    Button("Copy to another machine…") { copy(agent) }.disabled(working).accessibilityIdentifier("agents.remote.copy")
                }
                Button(agent == nil ? "Create" : "Save") { save() }
                    .keyboardShortcut(.defaultAction).disabled(working || problem != nil).accessibilityIdentifier("agents.remote.save")
            }
        }
    }

    private func save() {
        guard let settings = try? draft.settings() else { error = "Check the settings."; return }
        if let agent {
            guard let head = agent.head?.id else { return }
            run { _ = try await service.edit(agent.agentId, settings: settings, expectedHeadId: head) }
        } else {
            guard let machine = draft.machineId else { return }
            run { _ = try await service.create(settings, machineBindingId: machine) }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await work()
                if let workspaceId = model.selectedWorkspaceBoundary?.workspaceId {
                    ui?.agentDefinitions.requestRefresh(workspaceId: workspaceId)
                }
                await editor.refresh(model, reads: ui?.agentDefinitions.reads, force: true)
                close()
            } catch {
                let code = (error as? FreshCoreError)?.code ?? ""
                self.error = code.isEmpty ? "Couldn't save. Check the connection and try again."
                    : "Couldn't save: " + RemoteAgentEditor.reasonLabel(code) + "."
                if code == "conflict" { await editor.refresh(model, reads: ui?.agentDefinitions.reads, force: true) }
            }
        }
    }
}

/// Owner only: explicit read-and-write delegation of agent settings (`agent_grants`). Only the owner sees them.
struct MacRemoteAgentDelegatesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui: MacUI?
    let editor: MacRemoteAgentEditorModel
    let service: RemoteAgentEditorService
    let snapshot: RemoteAgentEditorSnapshot
    let close: () -> Void
    @State private var working = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Chief of Staff for agent settings").font(.amb(.title3).weight(.semibold))
            Text("A Chief of Staff can see these agents, draft new ones on machines you offer and make edits that don't widen access. Wider folders, internet access or new instructors still need your own save.")
                .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    let granted = Set((editor.snapshot ?? snapshot).grants.map(\.granteeId))
                    ForEach(editor.people.filter { $0.actorId != snapshot.ownerActorId }) { person in
                        Toggle(isOn: Binding(get: { granted.contains(person.actorId) }, set: { on in change(person, on) })) {
                            VStack(alignment: .leading) {
                                Text(person.label)
                                Text(person.npub).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }.disabled(working)
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction).disabled(working) }
        }
        .padding()
        .accessibilityIdentifier("agents.remote.delegates.sheet")
    }

    private func change(_ person: MacRemoteAgentEditorModel.Person, _ on: Bool) {
        working = true
        Task {
            defer { working = false }
            do {
                try await service.setDelegate(person.actorId, enabled: on)
                message = nil
                if let workspaceId = model.selectedWorkspaceBoundary?.workspaceId {
                    ui?.agentDefinitions.requestRefresh(workspaceId: workspaceId)
                }
                await editor.refresh(model, reads: ui?.agentDefinitions.reads, force: true)
            } catch {
                message = "Not changed: " + RemoteAgentEditor.reasonLabel((error as? FreshCoreError)?.code ?? "") + ". Try again when connected."
            }
        }
    }
}

/// Owner only: which enrolled machines a Chief of Staff may draft agents on. A machine appears once its own owner session
/// has reported its usable models; offering changes nothing else on its record.
struct MacRemoteAgentMachinesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(MacUI.self) private var ui: MacUI?
    let editor: MacRemoteAgentEditorModel
    let service: RemoteAgentEditorService
    let snapshot: RemoteAgentEditorSnapshot
    let close: () -> Void
    @State private var working = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Machines").font(.amb(.title3).weight(.semibold))
            Text("Machines enrolled in this workspace and the models each reports as usable. Offer a machine to let a Chief of Staff draft agents on it; you still approve each new agent on that machine.")
                .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach((editor.snapshot ?? snapshot).machines) { machine in
                        VStack(alignment: .leading, spacing: 2) {
                            Toggle(isOn: Binding(get: { machine.offered }, set: { on in change(machine, on) })) {
                                Text(machine.name + (machine.revoked ? " · revoked" : ""))
                            }.disabled(working || machine.revoked || machine.offerRowId == nil)
                            Text(machine.modelIds.map { $0.isEmpty ? "No usable models reported" : $0.joined(separator: ", ") }
                                 ?? "Models not reported yet. Open Ambulando on that machine as the owner.")
                                .font(.amb(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityIdentifier("agents.remote.machine." + machine.bindingId)
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction).disabled(working) }
        }
        .padding()
    }

    private func change(_ machine: RemoteAgentMachine, _ on: Bool) {
        working = true
        Task {
            defer { working = false }
            do {
                try await service.setOffered(machine.bindingId, offered: on)
                message = nil
                if let workspaceId = model.selectedWorkspaceBoundary?.workspaceId {
                    ui?.agentDefinitions.requestRefresh(workspaceId: workspaceId)
                }
                await editor.refresh(model, reads: ui?.agentDefinitions.reads, force: true)
            } catch {
                message = "Not changed: " + RemoteAgentEditor.reasonLabel((error as? FreshCoreError)?.code ?? "") + "."
            }
        }
    }
}
