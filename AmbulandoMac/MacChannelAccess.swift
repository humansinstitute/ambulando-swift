import AmbulandoCore
import SwiftUI

/// A display-only projection. The editor and revoke action always receive the original grant.
struct MacChannelGrant {
    enum Section: String, CaseIterable {
        case groups = "Groups", agents = "Agents", people = "People", other = "Other recipients"

        var icon: String {
            switch self {
            case .groups: "person.3.fill"
            case .agents: "cpu"
            case .people: "person.fill"
            case .other: "questionmark"
            }
        }
    }

    let row: AdministrationRow
    let section: Section
    let name: String
    let identity: String

    struct Directory {
        let actors: [String: [AdministrationRow]]
        let groups: [String: [AdministrationRow]]
        let cached: [String: [MemberRecord]]

        init(actors: [AdministrationRow], groups: [AdministrationRow], cached: [MemberRecord]) {
            self.actors = Dictionary(grouping: actors, by: \.id)
            self.groups = Dictionary(grouping: groups, by: \.id)
            self.cached = Dictionary(grouping: cached, by: \.actorId)
        }
    }

    init(_ row: AdministrationRow, directory: Directory) {
        self.row = row
        let type = row.fields["principal_type"]
        let id = row.fields["principal_id"] ?? row.id
        let key = row.fields["npub"]
        // Keep actor and group namespaces separate. Never match by display name or key prefix.
        let valid = !id.isEmpty && !id.hasPrefix("unavailable:")
        let isActor = valid && type == "actor"
        let candidates: [AdministrationRow]?
        switch type {
        case "actor" where valid: candidates = directory.actors[id]
        case "group" where valid: candidates = directory.groups[id]
        default: candidates = nil
        }
        let matches = (candidates ?? []).filter { candidate in
            guard let key, let other = candidate.fields["npub"] else { return true }
            return key == other
        }
        let cached = isActor ? (directory.cached[id] ?? []).filter { key == nil || $0.npub == key } : []
        let kinds = Set(matches.compactMap { $0.fields["kind"] } + cached.compactMap(\.kind))
        let kind = row.fields["kind"] ?? (kinds.count == 1 ? kinds.first : nil)
        switch (type, kind) {
        case ("group", _): section = .groups
        case ("actor", "agent"): section = .agents
        case ("actor", "human"), ("actor", "person"): section = .people
        default: section = .other
        }
        func label(_ item: AdministrationRow) -> String? {
            let value = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value != item.id, value != item.fields["npub"],
                  !value.hasPrefix("npub1"), UUID(uuidString: value) == nil else { return nil }
            return value
        }
        let names = Set(matches.compactMap(label))
        let cachedNames = Set(cached.compactMap { member -> String? in
            guard let value = member.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, !value.hasPrefix("npub1"), value != id else { return nil }
            return value
        })
        let resolved = names.isEmpty ? cachedNames : names
        let fallback = key.flatMap { $0.isEmpty ? nil : $0 } ?? id
        identity = fallback == id ? id : "\(fallback)\n\(id)"
        name = label(row) ?? (resolved.count == 1 ? resolved.first : nil)
            ?? (fallback.count > 28 ? "\(fallback.prefix(12))…\(fallback.suffix(8))" : fallback)
    }

    var role: (title: String, summary: String) {
        switch row.fields["access_level"] {
        case "view": ("View", "Read channel content")
        case "contribute": ("Contribute", "Read and add content")
        case "manage": ("Manage", "Manage the channel and access")
        case "custom": ("Custom", "Expand to see permissions")
        default: (row.fields["access_level"] ?? "Unspecified", "See grant details")
        }
    }
}

struct MacChannelAccess: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let connection: ConnectionRecord
    let channel: ChannelRecord
    let grants: [AdministrationRow]
    let members: [AdministrationRow]
    let groups: [AdministrationRow]
    let cachedMembers: [MemberRecord]
    let scope: ScopeAdministrationAccess?
    let canManage: Bool
    let refresh: () async -> Void

    @State private var draft: [InitialChannelGrant] = []
    @State private var original: AdministrationRow?
    @State private var removing = false
    @State private var busy = false
    @State private var confirm = false
    @State private var status = ""
    @State private var directoryGroups: [AdministrationRow]?
    @State private var directoryActors: [AdministrationRow]?
    @State private var directoryMessage = ""
    @State private var verifiedActors = false
    @State private var discrepancy = false
    @State private var source: AdministrationRow?

    private var actors: [AdministrationRow] { directoryActors ?? members }
    private var availableGroups: [AdministrationRow] { directoryGroups ?? groups }
    private var choices: [MacRecipient] {
        let saved = Set(grants.map(\.grantKey))
        return MacRecipient.directory(actors, availableGroups).filter { item in
            item.id == original?.grantKey || !saved.contains(item.id)
        }
    }

    var body: some View {
        let directory = MacChannelGrant.Directory(actors: actors + (scope?.actors ?? []),
                                                 groups: availableGroups, cached: cachedMembers)
        VStack(alignment: .leading) {
            HStack {
                Text(workspace.label + " / #" + channel.name).font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Text("Who has access?").font(.title2.bold())
                    Text("These are direct grants. Group membership and other permissions may also provide access. Effective access is unverified.")
                    if canManage && !discrepancy {
                        if !directoryMessage.isEmpty { Text(directoryMessage) }
                        if removing, let original {
                            Text("Remove direct access for " + MacChannelGrant(original, directory: directory).name + "?")
                            Button("Cancel removal") { reset() }
                        } else {
                            MacSharingDraft(choices: choices, rows: $draft, single: true)
                        }
                        if let original {
                            Text("Saved direct access · " + MacChannelGrant(original, directory: directory).role.title)
                            paths(original)
                        }
                    } else { Text("Read only").foregroundStyle(.secondary) }
                    ForEach(MacChannelGrant.Section.allCases, id: \.self) { section in
                        let items = grants.map { MacChannelGrant($0, directory: directory) }.filter { $0.section == section }
                        if !items.isEmpty {
                            Text(section.rawValue).font(.headline)
                            ForEach(items.indices, id: \.self) { index in
                                grantRow(items[index])
                                Divider()
                            }
                        }
                    }
                    DisclosureGroup("Scope administration") {
                        Text("Scope roles alone do not grant channel content access.")
                        ForEach(scope?.grants ?? []) { Text($0.title + " · " + $0.detail) }
                    }
                }.padding(4)
            }
            if let change = draft.first, canManage, !discrepancy {
                HStack {
                    Text(removing ? "Other paths may remain." : "Proposed direct grant · " + change.access.capitalized)
                    Spacer()
                    Button("Save") {
                        if !removing && (change.access == "manage" || change.principalType == "group") { confirm = true }
                        else { Task { await save(change) } }
                    }.buttonStyle(.borderedProminent)
                    .disabled(!removing && original?.fields["access_level"] == change.access)
                }
            }
        }.padding(16).disabled(busy).interactiveDismissDisabled(busy)
        .task { await readDirectory() }
        .sheet(item: $source, onDismiss: { Task { await reload() } }) { group in
            NavigationStack {
                GroupMembershipDetail(workspace: workspace, connection: connection, groupId: group.id,
                                      groups: availableGroups, members: actors, people: PeopleDirectory(), admin: false)
                    .toolbar { Button("Done") { source = nil } }
            }.frame(minWidth: 440, minHeight: 400)
        }
        .onChange(of: draft) { if draft.isEmpty { reset() } }
        .confirmationDialog("Save this access change?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Save access") { if let change = draft.first { Task { await save(change) } } }
        } message: { Text("Managers can share this channel. Group grants may include current and future members. The full audience is unverified.") }
    }

    private func grantRow(_ grant: MacChannelGrant) -> some View {
        let row = grant.row
        return DisclosureGroup {
            Text("Why they have access · Direct " + grant.role.title)
            MacGrantDetails(grant: grant, canManage: false)
            paths(row)
            if row.fields["principal_type"] == "group", let group = directoryGroups?.first(where: { $0.id == row.fields["principal_id"] }) {
                Button("Members of " + group.title) { source = group }
            }
            if canManage && !discrepancy && row.editableGrant && grants.filter({ $0.grantKey == row.grantKey }).count == 1 {
                HStack {
                    Button("Change access") { edit(row, remove: false) }
                    Button("Remove direct access", role: .destructive) { edit(row, remove: true) }
                }.disabled(!draft.isEmpty)
            } else if canManage {
                Text("Preserved. Custom, ambiguous and manager grants cannot be reduced here.")
            }
        } label: {
            HStack {
                Label(grant.name, systemImage: grant.section.icon)
                Spacer()
                Text(grant.role.title).fontWeight(.medium)
            }
        }
    }

    @ViewBuilder private func paths(_ row: AdministrationRow) -> some View {
        let sources = MacGrantPaths.sources(for: row.fields["principal_id"] ?? row.id,
                                           group: row.fields["principal_type"] == "group", groups: directoryGroups ?? [])
        ForEach(grants.filter { $0.fields["principal_type"] == "group" && sources.contains($0.fields["principal_id"] ?? $0.id) }, id: \.raw) { other in
            if let group = availableGroups.first(where: { $0.id == other.fields["principal_id"] }) {
                Button("Separate grant via " + group.title + " · " + (other.fields["access_level"] ?? "Unspecified").capitalized) {
                    source = group
                }.buttonStyle(.link)
            }
        }
    }

    private func edit(_ row: AdministrationRow, remove: Bool) {
        guard let type = row.fields["principal_type"], let id = row.fields["principal_id"], let role = row.fields["access_level"] else { return }
        original = row
        removing = remove
        draft = [.init(principalType: type, principalId: id, access: role)]
        status = ""
    }

    private func reset() {
        original = nil
        removing = false
        draft = []
    }

    private var current: Bool {
        model.connection?.id == connection.id && model.selectedWorkspace?.id == workspace.id &&
        model.selectedWorkspace?.appNpub == workspace.appNpub && model.connection?.signerNpub == connection.signerNpub
    }

    private func reload() async {
        await refresh()
        await readDirectory()
    }

    private func readDirectory() async {
        guard current, let manager = model.manager, let store = model.store else { return }
        verifiedActors = false
        directoryMessage = "Refreshing recipients…"
        do {
            try await manager.refreshAdministration(connection, workspace, list: .members)
            directoryActors = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .members)
            verifiedActors = true
            try await manager.refreshAdministration(connection, workspace, list: .groups)
            directoryGroups = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)
            directoryMessage = ""
        } catch { directoryGroups = nil; directoryMessage = "Directory incomplete. Refresh to retry. Your draft is kept." }
    }

    private func save(_ change: InitialChannelGrant) async {
        guard !busy, current, canManage, let manager = model.manager else { return }
        busy = true
        defer { busy = false }
        status = "Checking current grants…"
        let expected = grants
        let before = directoryGroups
        let actor = actors.first { $0.id == change.principalId }
        do {
            let latest = try await manager.channelGrants(connection, workspace, channel: channel.id)
            let matching = latest.filter { $0.grantKey == change.id }
            guard latest == expected, matching == (original.map { [$0] } ?? []) else {
                status = "Grants changed. Cancel this edit and review the updated list."
                return
            }
            await readDirectory()
            guard current, canManage, draft.first == change else { return }
            if !removing && change.principalType == "actor" && (!verifiedActors || actor == nil || actor != actors.first(where: { $0.id == change.principalId })) {
                status = "Recipient changed or could not be verified. Refresh and review again."
                return
            }
            if before != directoryGroups || (change.principalType == "group" && !directoryMessage.isEmpty) {
                status = "Group membership changed or could not be checked. Review and confirm again after refresh."
                return
            }
            guard removing || choices.contains(where: { $0.id == change.id }) else {
                status = "Recipient unavailable. Refresh and review the directory."
                return
            }
            let command: AdministrationCommand = removing
                ? .revokeChannelGrant(channel: channel.id, principalType: change.principalType, principal: change.principalId)
                : .channelGrant(channel: channel.id, principalType: change.principalType, principal: change.principalId,
                                access: change.access, update: original != nil)
            try await manager.administer(connection, workspace, command: command)
            let saved = try await manager.channelGrants(connection, workspace, channel: channel.id)
            let matches = saved.filter { $0.grantKey == change.id }
            guard removing ? matches.isEmpty : (matches.count == 1 && matches.first?.fields["access_level"] == change.access) else {
                discrepancy = true
                status = "Readback differs. Check the saved grant before editing again."
                return
            }
            reset()
            status = "Direct grant change verified."
        } catch {
            status = "Could not verify this change. Refresh before retrying. " + error.localizedDescription
        }
    }
}

private struct MacGrantDetails: View {
    let grant: MacChannelGrant
    let canManage: Bool

    private func description(_ permission: String) -> String {
        switch permission {
        case "channel.grants.manage": "Manage channel access"
        case "channel.grants.read": "Review channel access"
        case "channel.grant": "Grant channel access"
        case "channel.manage": "Manage channel settings"
        case "channel.read": "Read channel content"
        case "channel.write": "Post in the channel"
        case "task.comment": "Comment on tasks"
        case "task.create": "Create tasks"
        case "task.read": "Read tasks"
        case "task.update": "Update tasks"
        case "comment.create": "Add comments"
        case "doc.read": "Read documents"
        case "doc.write": "Write documents"
        case "file.read": "Read files"
        case "file.write": "Write files"
        case "audio_note.read": "Read audio notes"
        case "audio_note.write": "Write audio notes"
        default: "Other permission"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(grant.name).font(.headline)
            Text(grant.identity).monospaced()
            Text([grant.row.fields["principal_type"], grant.row.detail].compactMap { $0 }.joined(separator: " · "))
            if grant.row.fields["access_level"] == "custom" {
                Text("Custom permissions are preserved.")
            }
            let permissions = grant.row.channelPermissions
            if permissions.isEmpty && grant.row.fields["access_level"] == "custom" {
                Text("No permission details returned.")
            }
            ForEach(Array(permissions.enumerated()), id: \.offset) { _, permission in
                HStack {
                    Text(description(permission))
                    Spacer()
                    Text(permission).monospaced().foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .font(.callout).foregroundStyle(.primary).textSelection(.enabled)
    }
}

struct MacRecipient: Identifiable, Equatable {
    let id: String
    let name: String
    let kind: String
    var aliases: [String] = []
    var context: String { kind + " · " + (aliases.first.map { $0 + " · " } ?? "") + String(id.suffix(10)) }

    static func directory(_ actors: [AdministrationRow], _ groups: [AdministrationRow]) -> [Self] {
        actors.map { row in
            Self(id: "actor:" + row.id, name: row.title,
                 kind: row.fields["kind"] == "agent" ? "Agent" : (row.fields["kind"] == "human" ? "Person" : "Member"),
                 aliases: ["handle", "username", "nip05", "npub"].compactMap { row.fields[$0] })
        } + groups.map { Self(id: "group:" + $0.id, name: $0.title, kind: "Group", aliases: [$0.fields["handle"]].compactMap { $0 }) }
    }

    static func matches(_ choices: [Self], _ text: String) -> [Self] {
        GroupDirectory.ranked(choices, query: text) { [$0.name, $0.id] + $0.aliases }
    }
}

/// Search only the caller's eligible rows. A key press selects a draft identity, never a write.
struct MacIdentitySearch: View {
    let label: String
    let choices: [MacRecipient]
    var selected: String? = nil
    var loading = false
    var direct = false
    let choose: (String) -> Void
    @State private var text = ""
    @State private var index = 0
    @State private var focused = false

    var body: some View {
        let results = MacRecipient.matches(choices, text)
        VStack(alignment: .leading, spacing: 6) {
            if let selected, let value = choices.first(where: { $0.id == selected }) {
                Text(value.name + " · " + value.context).font(.callout)
            }
            AssigneeSearchField(query: $text, move: { delta in
                if focused { index = min(max(0, index + delta), max(0, results.count - 1)) }
                focused = true
            }, select: {
                if focused && results.indices.contains(index) { select(results[index]) }
                else { focused = true }
            }, cancel: {
                text = ""
                focused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }, prompt: label, identifier: "directory.search", autoFocus: false, begin: { focused = true })
                .frame(height: 28)
                .accessibilityIdentifier("directory.search")
                .onChange(of: text) { index = 0; if !text.isEmpty { focused = true } }
                .onChange(of: choices) { index = 0 }
                .accessibilityValue("\(text), \(results.count) results")
            if loading { ProgressView("Refreshing directory…").controlSize(.small) }
            if direct || focused || !text.isEmpty {
                if !results.isEmpty || !loading {
                    Text(results.isEmpty ? "No matches in available entries" : "\(results.count) results")
                        .font(.caption).foregroundStyle(.secondary)
                        .onChange(of: results.count) { AccessibilityNotification.Announcement("\(results.count) results").post() }
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(results) { item in
                                let active = results.indices.contains(index) && results[index].id == item.id
                                Button { select(item) } label: {
                                    VStack(alignment: .leading) {
                                        Text(item.name).fontWeight(.medium)
                                        Text(item.context).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                    }.padding(5).frame(maxWidth: .infinity, alignment: .leading)
                                        .background(active ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(item.id).help(item.id)
                                    .accessibilityIdentifier((direct ? "newChannel.recipient." : "directory.result.") + item.id)
                                    .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                    }.frame(height: CGFloat(min(results.count, 4)) * 48)
                        .onChange(of: index) { if results.indices.contains(index) { proxy.scrollTo(results[index].id) } }
                        .onChange(of: text) { if let first = results.first { proxy.scrollTo(first.id, anchor: .top) } }
                }
            }
        }
    }

    private func select(_ item: MacRecipient) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        choose(item.id)
        text = ""
        focused = false
    }
}

struct MacSharingDraft: View {
    let choices: [MacRecipient]
    @Binding var rows: [InitialChannelGrant]
    var loading = false
    var single = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !single || rows.isEmpty {
                MacIdentitySearch(label: "Find a person, agent or group",
                                  choices: choices.filter { item in !rows.contains { $0.id == item.id } },
                                  loading: loading) { id in
                    let parts = id.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, !rows.contains(where: { $0.id == id }) else { return }
                    rows.append(InitialChannelGrant(principalType: String(parts[0]), principalId: String(parts[1])))
                }
            }
            ForEach($rows) { $grant in
                let item = choices.first { $0.id == grant.id }
                VStack(alignment: .leading, spacing: 5) {
                    Text(item?.name ?? grant.principalId).fontWeight(.medium)
                    if let item { Text(item.context).font(.caption).foregroundStyle(.secondary) }
                    HStack {
                        Picker("Access", selection: $grant.access) {
                            Text("View").tag("view")
                            Text("Contribute").tag("contribute")
                            Text("Manage").tag("manage")
                        }
                        Button(single ? "Cancel edit" : "Remove") {
                            let id = grant.id
                            rows.removeAll { $0.id == id }
                        }.accessibilityIdentifier("sharing.remove." + grant.id)
                    }
                    Text(grant.access == "manage" ? "Can change settings and share access with others." :
                            grant.access == "contribute" ? "Can read and add content." : "Can read channel content.")
                    if grant.principalType == "group" {
                        Text("Current and future members may gain access. The full audience is unverified.")
                    }
                }.font(.callout).padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

/// Only user-initiated inspections read channel grants. Keep unreadable channel names out of the result.
struct MacAccessReview: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceRecord
    let connection: ConnectionRecord
    let subject: AdministrationRow
    let isGroup: Bool
    var candidate: AdministrationRow? = nil
    var nested = false
    var removing = false
    var apply: (() -> Void)? = nil

    struct Snapshot: Equatable {
        var groups: [AdministrationRow]
        var channels: [String: [AdministrationRow]] = [:]
        var incomplete = false
        var allowed: [String: Set<String>] = [:]
    }
    @State private var snapshot: Snapshot?
    @State private var loading = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(subject.title).font(.title2.bold())
            if let candidate {
                Text((removing ? "Remove " : "Add ") + candidate.title + (nested ? " · Nested group" : " · Direct member"))
                    .font(.headline)
            }
            Text("Only visible channel grants are shown. Future membership can change access. Effective rights and the full impact cannot be verified.")
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            if loading { ProgressView("Checking visible channels…") }
            ScrollView {
                if let snapshot {
                    let paths = lines(snapshot)
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if snapshot.incomplete { Text("Some grants could not be inspected.") }
                        if paths.isEmpty { Text("No matching paths found in inspected channels.") }
                        ForEach(paths, id: \.self) { Text($0).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                Button("Refresh") { Task { await inspect() } }.disabled(loading)
                Spacer()
                if apply != nil {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("groups.cancelChange")
                    Button(removing ? "Remove membership" : "Add membership") { Task { await inspect(save: true) } }
                        .buttonStyle(.borderedProminent).disabled(snapshot == nil || loading)
                        .accessibilityIdentifier("groups.confirmChange")
                }
            }
        }.padding(18).task { await inspect() }
        .onChange(of: model.selectedWorkspaceBoundary) { snapshot = nil; dismiss() }
    }

    private func lines(_ value: Snapshot) -> [String] {
        var sources = MacGrantPaths.sources(for: subject.id, group: isGroup, groups: value.groups)
        if isGroup { sources.insert(subject.id) }
        var remaining = Set<String>()
        if let candidate {
            // Remove just the reviewed edge before looking for independent paths.
            let other = value.groups.filter { $0.id != subject.id }
            remaining = MacGrantPaths.sources(for: candidate.id, group: nested, groups: other)
            if nested { remaining.insert(candidate.id) }
        }
        var output: [String] = []
        for (id, rows) in value.channels {
            guard let channel = model.navigation.value.channel(id), channel.workspaceId == workspace.id else { continue }
            let affected = rows.filter { row in
                guard let key = row.fields["principal_id"] else { return false }
                return row.fields["principal_type"] == "group" ? sources.contains(key) : !isGroup && row.grantKey == "actor:" + subject.id
            }
            let permissions = value.allowed[id] ?? []
            guard !affected.isEmpty || (!isGroup && !permissions.isEmpty) else { continue }
            var paths: [String] = []
            for row in rows {
                guard let key = row.fields["principal_id"], let role = row.fields["access_level"] else { continue }
                let group = row.fields["principal_type"] == "group"
                let independent = group ? remaining.contains(key) : (!nested && row.grantKey == "actor:" + (candidate?.id ?? ""))
                guard affected.contains(row) || independent else { continue }
                let source = group ? "via " + (value.groups.first { $0.id == key }?.title ?? "group") : "direct"
                let change = candidate == nil ? "" : independent ? "Separate path · " : removing ? "Path at risk · " : "Possible new path · "
                paths.append(change + role.capitalized + " " + source)
            }
            if !permissions.isEmpty {
                paths.append("NStack currently allows " + permissions.sorted().joined(separator: ", "))
            } else if !isGroup {
                paths.append("No allowed permissions verified.")
            }
            output.append("#" + model.navigation.value.label(channel) + " · " + String(id.suffix(6)) + "\n" + paths.sorted().joined(separator: "\n"))
        }
        return output.sorted()
    }

    private var current: Bool {
        model.selectedWorkspace?.id == workspace.id && model.selectedWorkspace?.appNpub == workspace.appNpub &&
        model.connection?.id == connection.id && model.connection?.signerNpub == connection.signerNpub
    }

    private func inspect(save: Bool = false) async {
        guard current, !loading, let manager = model.manager, let store = model.store else { return }
        loading = true
        defer { loading = false }
        do {
            try await manager.refreshAdministration(connection, workspace, list: .groups)
            let groups = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)
            var next = Snapshot(groups: groups)
            if isGroup {
                guard let fresh = groups.first(where: { $0.id == subject.id }), fresh.fields["kind"] != "system" || apply == nil else {
                    snapshot = nil; message = "Group unavailable or protected."; return
                }
                if let candidate {
                    let present = nested ? fresh.childGroupIds.contains(candidate.id) : fresh.children.contains { $0.id == candidate.id }
                    guard present == removing, !nested || removing || GroupDirectory.attachmentState(parent: subject.id, child: candidate.id, groups: groups) == nil else {
                        snapshot = nil; message = "Membership changed or this would create a cycle. Reopen the group."; return
                    }
                }
            }
            for channel in model.navigation.value.groups.flatMap(\.channels) where channel.workspaceId == workspace.id {
                guard current, !Task.isCancelled else { return }
                do {
                    next.channels[channel.id] = try await manager.inspectChannelGrants(connection, workspace, channel: channel.id)
                } catch { next.incomplete = true }
            }
            guard current, !Task.isCancelled else { return }
            if let actor = isGroup ? (nested ? nil : candidate) : subject,
               let npub = actor.fields["npub"], !next.channels.isEmpty {
                do {
                    next.allowed = try await manager.inspectedMemberPermissions(connection, workspace, actor: actor.id,
                                                                               npub: npub, channels: Set(next.channels.keys))
                } catch { next.incomplete = true }
            }
            guard current, !Task.isCancelled else { return }
            if save, next == snapshot, model.membership?.isAdmin == true {
                dismiss()
                apply?()
            } else {
                snapshot = next
                message = save ? "The review changed. Check the updated paths before confirming." : ""
            }
        } catch {
            snapshot = nil
            message = "Could not refresh group membership. Retry with Refresh."
        }
    }
}
