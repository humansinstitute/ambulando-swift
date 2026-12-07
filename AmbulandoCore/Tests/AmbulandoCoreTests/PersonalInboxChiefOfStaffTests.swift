import Foundation
import Testing
@testable import AmbulandoCore

/// One Chief of Staff per user per workspace: Settings assigns it, the Inbox derives it and never asks again.
@Suite struct PersonalInboxChiefOfStaffTests {
    let wsA = "11111111-1111-4111-8111-111111111111"
    let wsB = "22222222-2222-4222-8222-222222222222"
    let ownerNpub = TestKeys.npub
    let appNpub = NostrKeys.npub(publicKeyHex: String(repeating: "aa", count: 32))!
    let rick = NostrKeys.npub(publicKeyHex: String(repeating: "11", count: 32))!
    let brick = NostrKeys.npub(publicKeyHex: String(repeating: "22", count: 32))!
    let actorId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2"
    let ownerActorId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1"

    private func assignment(ws: String? = nil, agent: String? = nil, name: String? = "Rick", unassigned: Bool = false, rev: Int = 2,
                            autopilot: Bool = false, app: String? = nil) -> ChiefOfStaffAssignment {
        let agentNpub = unassigned ? nil : (agent ?? rick)
        let ws = ws ?? wsA
        return ChiefOfStaffAssignment(
            workspaceId: ws, workspaceOwnerNpub: ownerNpub, appNpub: app ?? appNpub, assignmentRevision: rev,
            assignedActorId: unassigned ? nil : actorId, assignedNpub: agentNpub, assignedDisplayName: unassigned ? nil : name,
            previousAssignedNpub: nil,
            runtimeBinding: autopilot ? ChiefOfStaffRuntimeBinding(autopilotOrigin: "https://autopilot.invalid", subscriptionId: "77777777-7777-4777-8777-777777777777",
                                                                   workspaceId: ws, ownerNpub: ownerNpub, agentNpub: agentNpub ?? rick) : nil,
            updatedByActorId: ownerActorId, updatedByNpub: ownerNpub, updatedAt: "2026-11-28T00:34:59.188Z")
    }

    private func binding(_ cos: String?, name: String? = nil, runtime: String? = nil) -> PersonalInboxBinding {
        PersonalInboxBinding(id: "b1", workspaceId: wsA, channelId: "c1", ownerActorId: "a-owner", ownerNpub: ownerNpub, inboxScopeId: "s1",
                             assignedCosActorId: cos.map { _ in "a-cos" }, assignedCosNpub: cos, assignedCosDisplayName: name,
                             assignmentRevision: cos == nil ? 0 : 1, runtimeKind: runtime, skillVersion: personalInboxSkillVersion,
                             contractVersion: 1, provisioningState: cos == nil ? "unassigned" : "active", rowVersion: 1)
    }

    // Pete's report: Settings shows Rick assigned; the Inbox had no binding at all and asked to assign.
    @Test func preexistingSettingsAssignmentAppearsInInboxWithoutBindingOrSelection() {
        let cos = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(), binding: nil)
        #expect(cos.isAssigned && cos.npub == rick && cos.displayName == "Rick")
        #expect(cos.reconcile && cos.fromWorkspaceAssignment)
        #expect(cos.runtimeKind == nil) // a connection problem, never another assignment
    }

    @Test func autopilotBindingDerivesAutopilotAndNoRuntimeIsEverInvented() {
        #expect(PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(autopilot: true), binding: nil).runtimeKind == "autopilot")
        #expect(PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(), binding: nil).runtimeKind == nil)
        #expect(PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(), binding: binding(rick, name: "Rick", runtime: "cloud")).runtimeKind == "cloud")
    }

    @Test func legacyConflictingBindingIsReconciledToTheWorkspaceAssignment() {
        let cos = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(), binding: binding(brick, name: "Brick", runtime: "cloud"))
        #expect(cos.npub == rick && cos.displayName == "Rick" && cos.reconcile)
        #expect(cos.runtimeKind == nil) // another agent's runtime never carries over
    }

    @Test func unknownAssignmentLeavesExistingInboxStateAloneAndNeverUnassigns() {
        let cos = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: nil, binding: binding(rick, name: "Rick", runtime: "autopilot"))
        #expect(cos.npub == rick && cos.runtimeKind == "autopilot")
        #expect(!cos.reconcile && !cos.fromWorkspaceAssignment)
        #expect(!PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: nil, binding: nil).isAssigned)
    }

    @Test func anotherWorkspacesAssignmentIsIgnored() {
        let cos = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(ws: wsB, agent: brick, name: "Brick"),
                                                   binding: binding(rick, name: "Rick", runtime: "autopilot"))
        #expect(cos.npub == rick && !cos.fromWorkspaceAssignment && !cos.reconcile)
    }

    @Test func explicitUnassignmentInSettingsUnassignsTheInbox() {
        let cos = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(unassigned: true), binding: binding(rick, name: "Rick", runtime: "autopilot"))
        #expect(!cos.isAssigned && cos.reconcile)
    }

    @Test func reassignmentSwitchesToTheNewAgentAndDropsTheOldRuntime() {
        let after = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: assignment(agent: brick, name: "Brick", rev: 3),
                                                     binding: binding(rick, name: "Rick", runtime: "autopilot"))
        #expect(after.npub == brick && after.displayName == "Brick" && after.runtimeKind == nil && after.reconcile)
    }

    @Test func enrolledAgentsAreReadFromTheInboxChannelRosterOnly() throws {
        func agent(channel: String, npub: String, verified: Bool = true, archived: Bool = false) throws -> WorkspaceAgentRecord {
            var raw: [String: Any] = ["id": UUID().uuidString.lowercased(), "workspace_id": wsA, "container_id": channel, "agent_npub": npub,
                                      "runtime_actor_npub": npub, "producer_resource_id": "p1", "fresh_runtime_verified": verified, "row_version": 1]
            if archived { raw["archived_at"] = "2026-12-07T00:00:00Z" }
            return try WorkspaceAgentRecord(raw: JSONSerialization.data(withJSONObject: raw))
        }
        let agents = try [agent(channel: "c1", npub: rick), agent(channel: "other", npub: brick), agent(channel: "c1", npub: brick, verified: false)]
        #expect(PersonalInboxProtocol.enrolledAgentNpubs(workspaceId: wsA, channelId: "c1", agents: agents) == [rick])
    }

    // Offline + cold start: the cached assignment alone (no network, no binding) is enough, scoped to the workspace boundary.
    @Test func cachedAssignmentSurvivesRelaunchAndIsIsolatedPerBoundary() async throws {
        let dir = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let identity = try await makeIdentity(directory: dir.appendingPathComponent("identity"))
        let store = try LocalStore(directory: dir.appendingPathComponent("store"))
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: ownerNpub, towerNpub: ownerNpub)
        let workspace = try WorkspaceRecord(raw: rawJSON(Fixtures.workspace(wsA, label: "Synth")))
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { _ in (404, [:]) }, signer: identity))
        var service = ChiefOfStaffService(api: api, workspace: wsA, ownerNpub: ownerNpub, appNpub: boundary.appNpub, viewerNpub: ownerNpub)
        service.cache = LocalContentSnapshot(store: store, identity: identity, boundary: boundary)
        await service.saveCachedAssignment(CachedChiefOfStaffAssignment(assignment: assignment(app: boundary.appNpub)))

        let read = ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: boundary, ownerNpub: ownerNpub)
        #expect(PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: await read(), binding: nil).npub == rick)

        // Another workspace boundary never reads it.
        let other = try WorkspaceRecord(raw: rawJSON(Fixtures.workspace(wsB, label: "Other")))
        let otherBoundary = try WorkspaceBoundary(connection: connection, workspace: other)
        let otherRead = ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: otherBoundary, ownerNpub: ownerNpub)
        #expect(await otherRead() == nil)

        // Locked identity: unknown, so existing Inbox state is kept rather than unassigned.
        await identity.lock()
        let locked = PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: await read(), binding: binding(rick, name: "Rick", runtime: "autopilot"))
        #expect(locked.npub == rick && !locked.reconcile)
        _ = try await identity.unlock(pin: TestKeys.pin)

        // Reassignment rewrites the cache; the next derivation follows it.
        await service.saveCachedAssignment(CachedChiefOfStaffAssignment(assignment: assignment(agent: brick, name: "Brick", rev: 3, app: boundary.appNpub)))
        #expect(PersonalInboxChiefOfStaff.derive(workspaceId: wsA, assignment: await read(), binding: nil).npub == brick)
    }
}
