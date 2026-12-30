import AmbulandoLocalAgent

@main
struct CheckMacWorkspaceEnrolment {
    static func main() {
        var home = WorkspaceEnrollmentBinding(origin: "https://example.org", workspaceId: "home", appNpub: "app",
                                              agentNpub: "agent", subscriptionId: "sub", trustedAuthors: ["owner"], cursor: "1")
        func action(_ bindings: [WorkspaceEnrollmentBinding], _ workspace: String) -> MacWorkspaceEnrolment {
            .resolve(bindings, origin: "https://example.org", app: "app", owner: "owner", agent: "agent", workspace: workspace)
        }
        precondition(action([], "home") == .enrol)
        precondition(action([home], "second") == .enrol)
        precondition(action([home], "home") == .enrolled)
        var second = home
        second.workspaceId = "second"
        precondition(action([home, second], "second") == .enrolled)
        second.cursor = nil
        precondition(action([home, second], "second") == .retry)
        home.enabled = false
        precondition(action([home], "home") == .retry)
        home.trustedAuthors = ["someone else"]
        precondition(action([home], "second") == .incompatible)
        home.trustedAuthors = ["owner"]
        home.origin = "https://different.example.org"
        precondition(action([home], "second") == .incompatible)
        print("Mac workspace enrolment checks passed")
    }
}
