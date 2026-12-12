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

struct MacChannelAccess<Editor: View>: View {
    let workspace: String
    let grants: [AdministrationRow]
    let members: [AdministrationRow]
    let groups: [AdministrationRow]
    let cachedMembers: [MemberRecord]
    let scope: ScopeAdministrationAccess?
    let canManage: Bool
    let refresh: () -> Void
    let revoke: (AdministrationRow) -> Void
    let editor: (AdministrationRow?) -> Editor

    var body: some View {
        let actors = members + (scope?.actors ?? [])
        let directory = MacChannelGrant.Directory(actors: actors, groups: groups + (scope?.groups ?? []), cached: cachedMembers)
        let sections = Dictionary(grouping: grants.map {
            MacChannelGrant($0, directory: directory)
        }, by: \.section)
        GeometryReader { size in
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading) {
                        Text("Channel access").font(.title2.bold())
                        Text(workspace).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("Refresh channel access", systemImage: "arrow.clockwise", action: refresh)
                        .labelStyle(.iconOnly).help("Refresh channel access")
                    NavigationLink(destination: editor(nil)) {
                        Label("Grant access", systemImage: "plus")
                    }.buttonStyle(.borderedProminent).disabled(!canManage)
                }.padding(20)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(MacChannelGrant.Section.allCases, id: \.self) { section in
                            let items = sections[section] ?? []
                            if section != .other || !items.isEmpty {
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack {
                                        Text(section.rawValue).font(.headline)
                                        Text("\(items.count)").monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    if !items.isEmpty {
                                        VStack(spacing: 0) {
                                            // Offsets preserve duplicate grants, including identical principal IDs.
                                            ForEach(items.indices, id: \.self) { index in
                                                if index > 0 { Divider().padding(.leading, 66) }
                                                grantRow(items[index], compact: size.size.width < 670)
                                            }
                                        }
                                        .background(.background, in: RoundedRectangle(cornerRadius: 10))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 0.5))
                                    }
                                }
                            }
                        }
                        DisclosureGroup("Scope access") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Scope roles manage the scope and context tree. They do not grant access to this channel.")
                                ForEach(scope?.grants ?? []) { row in
                                    Text(row.title + " · " + row.detail).textSelection(.enabled)
                                }
                            }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(20)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func grantRow(_ grant: MacChannelGrant, compact: Bool) -> some View {
        DisclosureGroup {
            MacGrantDetails(grant: grant, canManage: canManage)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: grant.section.icon)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.10), in: Circle())
                Text(grant.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading).help(grant.identity)
                VStack(alignment: .leading, spacing: 2) {
                    Text(grant.role.title).fontWeight(.medium)
                    Text(grant.role.summary).font(.caption).foregroundStyle(.secondary)
                }.frame(width: compact ? 150 : 190, alignment: .leading)
                if canManage {
                    HStack(spacing: 12) {
                        if grant.row.fields["access_level"] != "custom" {
                            NavigationLink(destination: editor(grant.row)) {
                                if compact {
                                    Label("Change access", systemImage: "pencil").labelStyle(.iconOnly)
                                } else {
                                    Text("Change access")
                                }
                            }.buttonStyle(.link).help("Change access for \(grant.name)")
                        }
                        Button("Revoke access", systemImage: "minus.circle", role: .destructive) { revoke(grant.row) }
                            .buttonStyle(.borderless).labelStyle(.iconOnly).help("Revoke access for \(grant.name)")
                    }.frame(width: compact ? 60 : 130, alignment: .trailing)
                }
            }
        }.id(grant.row.raw).padding(.horizontal, 12).padding(.vertical, 9)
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
            if canManage && grant.row.fields["access_level"] == "custom" {
                Text("Custom permissions are preserved. Add access separately or explicitly revoke this grant.")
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
