import Testing
@testable import AmbulandoLocalAgent

@Test func reviewRequiresCurrentDirectionalTrust() {
    let c = HostBridgeContext(origin: "https://example.test", workspace_id: "w", app_npub: "app",
                              job_id: "job", job_kind: "chat")
    var binding = WorkspaceEnrollmentBinding(origin: "https://example.test", workspaceId: "w",
                                             appNpub: "app", agentNpub: "target", trustedAuthors: ["peer"])
    func allowed() -> Bool { binding.allowsReview(in: c, target: "target", caller: "peer") }
    #expect(allowed())
    #expect(!binding.allowsReview(in: c, target: "peer", caller: "target"))
    binding.enabled = false
    #expect(!allowed())
    binding.enabled = true
    binding.workspaceId = "other"
    #expect(!allowed())
    binding.workspaceId = "w"
    binding.trustedAuthors = []
    #expect(!allowed())
}

@Test func sessionReviewFiltersAndOrdersPublicEntries() {
    let history: [[String: Any]] = [
        ["sequence": 5, "body": "Run command · completed", "arguments": "private"],
        ["sequence": 1, "visibility": "hidden", "body": "secret"],
        ["sequence": 2, "turn_id": "other", "body": "wrong"],
        ["sequence": 3, "agent_activity_id": "other", "body": "wrong"],
        ["sequence": "4", "body": "Run command · started"]
    ]
    let events = LocalAgentRegistry.publicReviewEvents(["id": "row", "commentary_history": history], turn: "job")
    #expect(events.compactMap { $0["sequence"] as? Int } == [4, 5])
    #expect(events.allSatisfy { $0["arguments"] == nil })
}
