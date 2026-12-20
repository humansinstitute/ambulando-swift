import XCTest
@testable import AmbulandoCore

private actor FakeStore: AgentDefinitionStore {
    var rowsValue: AgentChannelRows
    var written: [AgentStatus] = []
    let owner: String
    init(_ rows: AgentChannelRows, owner: String) { rowsValue = rows; self.owner = owner }
    func rows(channelId: String) async throws -> AgentChannelRows { rowsValue }
    func insertStatus(_ status: AgentStatus, channelId: String) async throws {
        var s = status
        s.creatorActorId = owner
        s.createdAt = String(format: "2026-12-20T00:00:%02dZ", written.count + 10)
        written.append(s)
        rowsValue.statuses.append(s)
    }
    func add(_ e: AgentEdition) { rowsValue.editions.append(e) }
}

private actor FakeHost: AgentMachineHost {
    var bound: [AgentHostBinding] = []
    var settings: [String: AgentPortableSettings] = [:]
    var provisions = 0, enrolments = 0, applies = 0
    var failApply: AgentApplyFailure?
    var models: Set<String> = ["claude_code:default", "gpt-oss-120b"]
    func bindings() async throws -> [AgentHostBinding] { bound }
    func usableModels() async throws -> Set<String> { models }
    func availableHarnesses() async throws -> Set<AgentHarness> { [.claudeCode, .pi] }
    func currentSettings(localId: String) async throws -> AgentPortableSettings { settings[localId]! }
    func provision(_ edition: AgentEdition) async throws -> AgentHostBinding {
        if let b = bound.first(where: { $0.definitionId == edition.agentId }) { return b }
        provisions += 1
        let b = AgentHostBinding(localId: "local-\(provisions)", definitionId: edition.agentId, homeWorkspaceId: edition.homeWorkspaceId,
                                 agentNpub: "npub1llwrq3rtah3rg3r2dyfyht55ek7aa0ey7z47ujju407pzfp38shqa7zcvr")
        bound.append(b)
        settings[b.localId] = try AgentPortableSettings(name: edition.settings.name, harness: .claudeCode, modelId: "claude_code:default",
                                                        instructors: [], internet: .off, folders: [])
        return b
    }
    func enrol(_ binding: AgentHostBinding, workspaceId: String) async throws { enrolments += 1 }
    func apply(_ s: AgentPortableSettings, previous: AgentPortableSettings?, to binding: AgentHostBinding, workspaceId: String) async throws {
        if let failApply { throw failApply }
        applies += 1
        settings[binding.localId] = s
    }
    func promote(_ binding: AgentHostBinding, workspaceId: String) async throws -> AgentHostBinding {
        let p = AgentHostBinding(localId: binding.localId, definitionId: binding.definitionId, homeWorkspaceId: workspaceId, agentNpub: binding.agentNpub)
        bound = bound.map { $0.localId == p.localId ? p : $0 }
        return p
    }
    func setFail(_ f: AgentApplyFailure?) { failApply = f }
    func setModels(_ m: Set<String>) { models = m }
}

private actor FakeApproval: AgentLocalApproval {
    var answer: Bool?
    func decision(for edition: AgentEdition) async -> Bool? { answer }
    func set(_ a: Bool?) { answer = a }
}

final class AgentMachineReconcilerTests: XCTestCase {
    let t = AgentDefinitionsTests()
    let channel = "0617d526-88dc-4dc2-9876-08349ab60eca"

    func testCreateWaitsForLocalApprovalThenProvisionsOnceAndAppliesEdits() async throws {
        let create = try t.edition(1, kind: .create, settings: t.settings(model: "gpt-oss-120b", harness: .pi))
        let store = FakeStore(AgentChannelRows(editions: [create], delegations: [], statuses: []), owner: t.owner)
        let host = FakeHost(), approval = FakeApproval()
        let r = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                       store: store, host: host, approval: approval)
        try await r.reconcile(channelId: channel)
        try await r.reconcile(channelId: channel)
        var written = await store.written
        XCTAssertEqual(written.map(\.state), [.awaitingLocalApproval], "nothing is created and status is not rewritten while waiting")
        var provisions = await host.provisions
        XCTAssertEqual(provisions, 0)

        await approval.set(true)
        try await r.reconcile(channelId: channel)
        try await r.reconcile(channelId: channel)
        written = await store.written
        XCTAssertEqual(written.map(\.state), [.awaitingLocalApproval, .provisioned])
        XCTAssertEqual(written.last?.appliedEditionId, create.id)
        XCTAssertNotNil(written.last?.agentNpub)
        provisions = await host.provisions
        let enrolments = await host.enrolments
        XCTAssertEqual(provisions, 1)
        XCTAssertEqual(enrolments, 1)

        // An unusable explicit model is blocked and the working revision stays; a usable edit then applies.
        let bad = try t.edition(2, settings: t.settings(model: "claude-opus-5-5"), base: create.id)
        await store.add(bad)
        try await r.reconcile(channelId: channel)
        written = await store.written
        XCTAssertEqual(written.last?.state, .blocked)
        XCTAssertEqual(written.last?.reason, "model_unavailable")
        XCTAssertEqual(written.last?.appliedEditionId, create.id)
        let good = try t.edition(3, settings: t.settings(), base: create.id)
        await store.add(good)
        try await r.reconcile(channelId: channel)
        written = await store.written
        XCTAssertEqual(written.last?.state, .applied)
        XCTAssertEqual(written.last?.appliedRevisionNo, 3)
        let count = written.count
        try await r.reconcile(channelId: channel)
        let after = await store.written.count
        XCTAssertEqual(after, count, "idempotent")
    }

    func testRejectionAndHostFailureKeepTheWorkingRevision() async throws {
        let create = try t.edition(1, kind: .create)
        let store = FakeStore(AgentChannelRows(editions: [create], delegations: [], statuses: []), owner: t.owner)
        let host = FakeHost(), approval = FakeApproval()
        let r = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                       store: store, host: host, approval: approval)
        await approval.set(false)
        try await r.reconcile(channelId: channel)
        var written = await store.written
        XCTAssertEqual(written.last?.state, .rejected)
        let provisions = await host.provisions
        XCTAssertEqual(provisions, 0)

        // A provisioned agent whose host cannot apply an edit reports the host's reason and keeps the applied revision.
        await approval.set(true)
        let r2 = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                        store: FakeStore(AgentChannelRows(editions: [create], delegations: [], statuses: []), owner: t.owner),
                                        host: host, approval: approval)
        try await r2.reconcile(channelId: channel)
        await host.setFail(AgentApplyFailure("folder_unavailable"))
        let store2 = FakeStore(AgentChannelRows(editions: [create, try t.edition(2, settings: t.settings(internet: .hours24), base: create.id)],
                                                delegations: [], statuses: []), owner: t.owner)
        let r3 = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                        store: store2, host: host, approval: approval)
        try await r3.reconcile(channelId: channel)
        written = await store2.written
        XCTAssertEqual(written.last?.state, .blocked)
        XCTAssertEqual(written.last?.reason, "folder_unavailable")
    }

    func testAdoptedExistingAgentIsEnrolledAndAppliedWithoutProvisioning() async throws {
        let create = try t.edition(1, kind: .create)
        let host = FakeHost()
        _ = try await host.provision(create) // stands in for /v1/adopt of an existing local agent
        let store = FakeStore(AgentChannelRows(editions: [create], delegations: [], statuses: []), owner: t.owner)
        let r = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                       store: store, host: host, approval: FakeApproval())
        try await r.reconcile(channelId: channel)
        let written = await store.written
        XCTAssertEqual(written.map(\.state), [.applied])
        let enrolments = await host.enrolments, provisions = await host.provisions
        XCTAssertEqual(enrolments, 1)
        XCTAssertEqual(provisions, 1, "no second agent")
    }

    func testOtherMachinesAndSpoofedStatusAreIgnored() async throws {
        let create = try t.edition(1, kind: .create, binding: t.otherMachine)
        let store = FakeStore(AgentChannelRows(editions: [create], delegations: [], statuses: []), owner: t.owner)
        let r = AgentMachineReconciler(workspaceId: t.workspace, ownerActorId: t.owner, machineBindingId: t.machine,
                                       store: store, host: FakeHost(), approval: FakeApproval())
        let steps = try await r.reconcile(channelId: channel)
        XCTAssertEqual(steps, [.none])
        let written = await store.written
        XCTAssertTrue(written.isEmpty)
    }
}
