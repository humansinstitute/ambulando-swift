import Foundation

extension AdministrationRow {
    public var automaticGroup: Bool {
        fields["kind"] == "system" && fields["membership_mode"] == "automatic"
    }

    public var allowsManualMembership: Bool {
        fields["kind"] == "custom" || (fields["kind"] == "system" && ["People", "Agents"].contains(title) && !automaticGroup)
    }

    public var automaticMembership: String {
        guard automaticGroup else { return "Workspace administrators manage this group." }
        return switch title {
        case "Agents": "NStack automatically adds and removes agents as they join or leave this workspace."
        case "People": "NStack automatically includes people without agent or app roles."
        case "Admins": "Membership follows workspace administrator roles. Change roles in workspace settings."
        case "Workspace": "NStack automatically includes everyone in this workspace, including agents."
        default: "NStack manages membership automatically."
        }
    }
}

public enum AgentGroupStatus: Sendable, Equatable {
    case member, inherited, managed, available

    public static func status(_ row: AdministrationRow, npub: String) -> Self {
        if GroupDirectory.contains(row, npub: npub) { return .member }
        if row.effectiveMemberNpubs?.contains(npub) == true { return .inherited }
        return row.allowsManualMembership ? .available : .managed
    }
}

extension ScopeChannelManager {
    public func confirmAgentGroups(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, npub: String, encrypted: Bool) async throws {
        try await refreshAdministration(connection, workspace, list: .groups)
        let groups = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)
        guard encrypted || groups.contains(where: { $0.title == "Agents" && $0.automaticGroup }) else { return }
        for name in ["Workspace", "Agents"] {
            guard groups.contains(where: {
                $0.fields["kind"] == "system" && $0.title == name && GroupDirectory.contains($0, npub: npub)
            }) else {
                throw ManagementError.unexpected("Waiting for NStack to include the agent in \(name). Retry after automatic membership updates.")
            }
        }
    }

    private func enrolledAgent(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, npub: String) async throws -> AdministrationRow {
        try await refreshAdministration(connection, workspace, list: .members)
        let rows = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .members)
        guard let agent = rows.first(where: { $0.fields["npub"] == npub && ($0.fields["kind"] == "agent" || ($0.fields["kind"] == "human" && $0.fields["role"] == "agent")) }) else {
            throw ManagementError.notFound("The agent is missing from the workspace directory. Check enrolment first.")
        }
        return agent
    }

    public func fillAgentName(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, npub: String, name: String) async throws {
        let agent = try await enrolledAgent(connection, workspace, npub: npub)
        guard (agent.fields["display_name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try await administer(connection, workspace, command: .memberProfile(actor: agent.id, name: name))
        try await refreshAdministration(connection, workspace, list: .members)
    }

    /// Only write explicitly selected direct edges. Re-read before a retry to skip successful writes.
    public func addAgentToGroups(_ connection: ConnectionRecord, _ workspace: WorkspaceRecord, npub: String,
                                 selected: Set<String>, newName: String = "") async throws {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty || !name.isEmpty else { return }
        _ = try await enrolledAgent(connection, workspace, npub: npub)
        try await refreshAdministration(connection, workspace, list: .groups)
        let groups = try await store.reader.administrationRows(connection: connection.id, workspace: workspace.id, list: .groups)
        let chosen = groups.filter { selected.contains($0.id) }
        guard chosen.count == selected.count else { throw ManagementError.notFound("A selected group is no longer available.") }
        if !name.isEmpty, groups.contains(where: { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw ManagementError.duplicate("A group with that name already exists. Select it from the list.")
        }
        for group in chosen {
            try Task.checkCancellation()
            guard AgentGroupStatus.status(group, npub: npub) == .available else { continue }
            try await administer(connection, workspace, command: .groupMember(group: group.id, npub: npub))
        }
        if !name.isEmpty {
            try Task.checkCancellation()
            let result = try await administrationResult(connection, workspace, command: .createGroup(name: name))
            guard let group = result["group"] as? [String: Any], group["workspace_id"] as? String == workspace.id,
                  group["kind"] as? String == "custom", group["name"] as? String == name,
                  let id = group["group_id"] as? String, !groups.contains(where: { $0.id == id }) else {
                throw ManagementError.unexpected("Could not confirm the new group. Refresh and select it before retrying.")
            }
            do { try await administer(connection, workspace, command: .groupMember(group: id, npub: npub)) }
            catch { throw ManagementError.savedButNotRefreshed("Created \(name). Check its membership and select the group if needed. \(error.localizedDescription)") }
        }
        try await refreshAdministration(connection, workspace, list: .groups)
    }
}
