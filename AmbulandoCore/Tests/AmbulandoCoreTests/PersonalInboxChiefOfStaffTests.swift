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
        #expect((await read())?.assignedNpub == rick)

        // Another workspace boundary never reads it.
        let other = try WorkspaceRecord(raw: rawJSON(Fixtures.workspace(wsB, label: "Other")))
        let otherBoundary = try WorkspaceBoundary(connection: connection, workspace: other)
        let otherRead = ChiefOfStaffService.cachedAssignmentReader(store: store, identity: identity, boundary: otherBoundary, ownerNpub: ownerNpub)
        #expect(await otherRead() == nil)

        // Locked identity: unknown, so existing Inbox state is kept rather than unassigned.
        await identity.lock()
        #expect(await read() == nil)
        _ = try await identity.unlock(pin: TestKeys.pin)

        // Reassignment rewrites the cache; the next derivation follows it.
        await service.saveCachedAssignment(CachedChiefOfStaffAssignment(assignment: assignment(agent: brick, name: "Brick", rev: 3, app: boundary.appNpub)))
        #expect((await read())?.assignedNpub == brick)
    }
}
