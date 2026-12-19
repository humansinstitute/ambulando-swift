import XCTest
@testable import AmbulandoCore

final class LocalAgentGroupTests: XCTestCase {
    func testSystemGroupChoiceAndInheritedAccess() {
        func status(_ name: String, inherited: Bool = false) -> AgentGroupStatus {
            AgentGroupStatus.status(AdministrationRow(["kind": "system", "name": name,
                "effective_member_npubs": inherited ? [TestKeys.npub] : []]), npub: TestKeys.npub)
        }
        XCTAssertEqual(status("Agents"), .available)
        XCTAssertEqual(status("Agents", inherited: true), .inherited)
        XCTAssertEqual(status("Workspace"), .managed)
        XCTAssertEqual(status("Admins"), .managed)
        XCTAssertEqual(status("People"), .available)
        XCTAssertEqual(AgentGroupStatus.status(AdministrationRow(["kind": "custom", "name": "Agents"]), npub: TestKeys.npub), .available)
    }

    func testConfirmAutomaticMembershipRequiresBothDirectSystemEdges() async throws {
        let h = try await ChatHarness.make()
        let tower = SampleAdministrationTower(workspace: h.workspace.id)
        let member = ["actor_id": Fixtures.workspaceId, "npub": TestKeys.npub]
        let workspace: [String: Any] = ["group_id": Fixtures.scopeA, "name": "Workspace", "kind": "system", "members": [member]]
        var agents: [String: Any] = ["group_id": Fixtures.scopeB, "name": "Agents", "kind": "system"]
        tower.seedGroups([workspace, agents])
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            return try tower.handle(request) ?? (404, [:])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.confirmAgentGroups(h.connection, h.workspace, npub: TestKeys.npub, encrypted: false)
        do {
            try await manager.confirmAgentGroups(h.connection, h.workspace, npub: TestKeys.npub, encrypted: true)
            XCTFail("Missing automatic membership")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Agents")) }
        agents["membership_managed"] = true
        let managed = SampleAdministrationTower(workspace: h.workspace.id)
        managed.seedGroups([workspace, agents])
        transport.setHandler { request in try managed.handle(request) ?? (404, [:]) }
        do {
            try await manager.confirmAgentGroups(h.connection, h.workspace, npub: TestKeys.npub, encrypted: false)
            XCTFail("NStack explicitly manages this group")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Agents")) }
        agents["members"] = [member]
        let complete = SampleAdministrationTower(workspace: h.workspace.id)
        complete.seedGroups([workspace, agents])
        transport.setHandler { request in try complete.handle(request) ?? (404, [:]) }
        try await manager.confirmAgentGroups(h.connection, h.workspace, npub: TestKeys.npub, encrypted: true)
        XCTAssertTrue(transport.recorded.allSatisfy { $0.httpMethod == "GET" })
    }

    func testSkipSelectionPartialRetryAndCustomNamePreservation() async throws {
        let h = try await ChatHarness.make()
        let tower = SampleAdministrationTower(workspace: h.workspace.id)
        tower.seedMembers([["actor_id": Fixtures.workspaceId, "npub": TestKeys.npub, "display_name": "Keep", "kind": "agent"]])
        tower.seedGroups([["group_id": Fixtures.scopeA, "name": "Ambulando", "kind": "custom"],
                          ["group_id": Fixtures.scopeB, "name": "Reviewers", "kind": "custom"]])
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            if request.httpMethod == "POST", request.url!.path.hasSuffix("/groups/\(Fixtures.scopeB)/members") {
                return (403, ["code": "permission_denied"])
            }
            return try tower.handle(request) ?? (404, [:])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        func add(_ selected: Set<String>) async throws {
            try await manager.addAgentToGroups(h.connection, h.workspace, npub: TestKeys.npub, selected: selected)
        }
        try await add([])
        XCTAssertTrue(transport.recorded.isEmpty)
        try await manager.fillAgentName(h.connection, h.workspace, npub: TestKeys.npub, name: "Other")
        XCTAssertTrue(transport.recorded.allSatisfy { $0.httpMethod == "GET" })
        let selected: Set<String> = [Fixtures.scopeA, Fixtures.scopeB]
        do { try await add(selected); XCTFail("Expected permission error") } catch {}
        transport.setHandler { request in try tower.handle(request) ?? (404, [:]) }
        try await add(selected)
        try await add(selected)
        let writes = transport.recorded.filter { $0.httpMethod != "GET" }
        XCTAssertEqual(writes.count, 3)
        XCTAssertEqual(writes.filter { $0.url!.path.hasSuffix("/groups/\(Fixtures.scopeA)/members") }.count, 1)
        XCTAssertEqual(writes.filter { $0.url!.path.hasSuffix("/groups/\(Fixtures.scopeB)/members") }.count, 2)
    }

    func testCreateGroupUsesServerIdentityAndRepairsUnnamedMember() async throws {
        let h = try await ChatHarness.make()
        let workspace = h.workspace.id
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            let path = request.url!.path
            if request.httpMethod == "GET" {
                if path.hasSuffix("/me") { return (200, ["membership": ["role": "admin"]]) }
                if path.hasSuffix("/members") { return (200, ["members": [["actor": ["actor_id": Fixtures.scopeA, "kind": "agent", "npub": TestKeys.npub]]]]) }
                return (200, ["groups": [["group_id": Fixtures.scopeA, "name": "Agents"]]])
            }
            let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            if request.httpMethod == "PATCH" {
                XCTAssertTrue(path.hasSuffix("/members/\(Fixtures.scopeA)/profile"))
                XCTAssertEqual(body, ["display_name": "Example"])
                return (200, [:])
            }
            if path.hasSuffix("/groups") {
                XCTAssertEqual(body, ["kind": "custom", "name": "Research"])
                return (201, ["group": ["workspace_id": workspace, "group_id": Fixtures.scopeB, "name": "Research", "kind": "custom"]])
            }
            XCTAssertTrue(path.hasSuffix("/groups/\(Fixtures.scopeB)/members"))
            XCTAssertEqual(body, ["member_npub": TestKeys.npub])
            return (201, [:])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.fillAgentName(h.connection, h.workspace, npub: TestKeys.npub, name: "Example")
        try await manager.addAgentToGroups(h.connection, h.workspace, npub: TestKeys.npub, selected: [], newName: " Research ")
        XCTAssertEqual(transport.recorded.filter { $0.httpMethod != "GET" }.map(\.httpMethod), ["PATCH", "POST", "POST"])
    }
}

extension LocalAgentGroupTests {
    func testUnconfirmedCreationNeverAddsAgentAndExplicitDuplicateDoesNotCreateAgain() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            if request.url?.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            let path = request.url!.path
            if request.httpMethod == "GET" {
                if path.hasSuffix("/me") { return (200, ["membership": ["role": "admin"]]) }
                if path.hasSuffix("/members") { return (200, ["members": [["kind": "agent", "npub": TestKeys.npub]]]) }
                return (200, ["groups": [["group_id": Fixtures.scopeA, "name": "Agents"]]])
            }
            XCTAssertTrue(path.hasSuffix("/groups"))
            return (201, ["group": ["workspace_id": Fixtures.workspaceId2, "group_id": Fixtures.scopeB, "name": "Research", "kind": "custom"]])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        for name in ["Research", "agents"] {
            do {
                try await manager.addAgentToGroups(h.connection, h.workspace, npub: TestKeys.npub, selected: [], newName: name)
                XCTFail("Unconfirmed or duplicate group")
            } catch ManagementError.unexpected { XCTAssertEqual(name, "Research") }
            catch ManagementError.duplicate { XCTAssertEqual(name, "agents") }
        }
        XCTAssertEqual(transport.recorded.filter { $0.httpMethod != "GET" }.count, 1)
    }
}
