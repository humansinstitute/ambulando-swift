import AmbulandoLocalAgent

enum MacWorkspaceEnrolment {
    case enrol, retry, enrolled, incompatible

    static func resolve(_ bindings: [WorkspaceEnrollmentBinding], origin: String, app: String,
                        owner: String, agent: String, workspace: String) -> Self {
        let matching = bindings.filter {
            $0.origin == origin && $0.appNpub == app && $0.agentNpub == agent && $0.trustedAuthors.first == owner
        }
        guard let current = matching.first(where: { $0.workspaceId == workspace }) else {
            return matching.isEmpty && !bindings.isEmpty ? .incompatible : .enrol
        }
        return current.enabled && current.subscriptionId != nil && current.cursor != nil ? .enrolled : .retry
    }
}
