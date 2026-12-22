import XCTest
@testable import AmbulandoCore

/// The engine stamps author and time; this fake does the same for rows the owner session writes.
private actor FakeStore: AgentDefinitionStore {
    var data: AgentWorkspaceRows
    var editionWrites = 0, statusWrites: [AgentStatus] = [], machineWrites: [(AgentMachineOffer, String?)] = []
    let owner: String
    var clock = 10
    init(_ rows: AgentWorkspaceRows, owner: String) { data = rows; self.owner = owner }
    func stamp(_ id: String) -> AgentRowMeta {
        clock += 1
        return AgentRowMeta(id: id, ownerId: owner, creatorActorId: owner, createdAt: "2026-12-20T00:00:\(clock)Z")
    }
    func rows() async throws -> AgentWorkspaceRows { data }
    func insertEdition(_ e: AgentEdition) async throws {
        editionWrites += 1
        data.editions.append(try AgentEdition(meta: stamp(e.id), agentId: e.agentId, revisionNo: e.revisionNo, kind: e.kind, baseEditionId: e.baseEditionId,
                                              homeWorkspaceId: e.homeWorkspaceId, machineBindingId: e.machineBindingId, settings: e.settings,
                                              templateVersion: e.templateVersion))
    }
    func insertStatus(_ s: AgentStatus) async throws {
        var s = s
        s.meta = stamp(UUID().uuidString.lowercased())
        statusWrites.append(s)
        data.statuses.append(s)
    }
    func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws {
        machineWrites.append((offer, existingId))
        var o = offer
        o.meta = stamp(existingId ?? UUID().uuidString.lowercased())
        data.machines.removeAll { $0.meta?.id == existingId }
        data.machines.append(o)
    }
    func add(_ e: AgentEdition) { data.editions.append(e) }
    func add(_ s: AgentStatus) { data.statuses.append(s) }
    func add(_ g: AgentGrant) { data.grants.append(g) }
    func assign(_ actor: String?) { data.chiefActorId = actor }
    func set(members: Set<String>) { data.members = members }
    /// An edition written by `writer` (the engine stamps the NIP-98 author).
    func insert(_ e: AgentEdition, by writer: String) throws {
        clock += 1
        data.editions.append(try AgentEdition(meta: AgentRowMeta(id: e.id, ownerId: e.meta.ownerId, creatorActorId: writer, createdAt: "2026-12-20T00:00:\(clock)Z"),
                                              agentId: e.agentId, revisionNo: e.revisionNo, kind: e.kind, baseEditionId: e.baseEditionId,
                                              homeWorkspaceId: e.homeWorkspaceId, machineBindingId: e.machineBindingId, settings: e.settings,
                                              templateVersion: e.templateVersion))
    }

}

/// The editor's view of the same rows as one signer: a delegate can't read grants; writes are stamped with the signer.
private struct EditorView: RemoteAgentEditorStore {
    let store: FakeStore
    let signer: String
    func rows() async throws -> AgentWorkspaceRows { try await store.rows() }
    func insertEdition(_ edition: AgentEdition) async throws { try await store.insert(edition, by: signer) }
    func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws { try await store.saveMachine(offer, existingId: existingId) }
}

private actor FakeHost: AgentMachineHost {
    var bound: [AgentHostBinding] = []
    var settings: [String: AgentPortableSettings] = [:]
    var provisions = 0, enrolments = 0, applies = 0, promotions = 0
    var failApply: AgentApplyFailure?
    /// A host that reports success but drops the folders (to prove the read-back check).
    var dropFolders = false
    var models = ["claude_code/claude-opus-5-5", "pi"]
    let npub = NostrKeys.npub(publicKeyHex: String(repeating: "3", count: 64))!

    func bindings() async throws -> [AgentHostBinding] { bound }
    func usableModels() async throws -> [String] { models }
    func currentSettings(localId: String) async throws -> AgentPortableSettings { settings[localId]! }
    func provision(_ edition: AgentEdition) async throws -> AgentHostBinding {
        if let b = bound.first(where: { $0.definitionId == edition.agentId }) { return b }
        provisions += 1
        let b = AgentHostBinding(localId: "local-\(provisions)", definitionId: edition.agentId, homeWorkspaceId: edition.homeWorkspaceId, agentNpub: npub)
        bound.append(b)
        settings[b.localId] = try AgentPortableSettings(name: edition.settings.name, harness: .pi, modelId: "", instructors: [], internet: .off, folders: [])
        return b
    }
    func enrol(_ binding: AgentHostBinding, workspaceId: String) async throws { enrolments += 1 }
    func apply(_ s: AgentPortableSettings, previous: AgentPortableSettings?, to binding: AgentHostBinding, workspaceId: String) async throws {
        if let failApply { throw failApply }
        applies += 1
        settings[binding.localId] = dropFolders ? try AgentPortableSettings(name: s.name, harness: s.harness, modelId: s.modelId,
                                                                            instructors: s.instructors, internet: s.internet, folders: []) : s
    }
    func promote(_ binding: AgentHostBinding, workspaceId: String) async throws -> AgentHostBinding {
        promotions += 1
        let moved = AgentHostBinding(localId: binding.localId, definitionId: binding.definitionId, homeWorkspaceId: workspaceId, agentNpub: binding.agentNpub)
        bound = bound.map { $0.localId == moved.localId ? moved : $0 }
        return moved
    }
    func adopt(localId: String, definitionId: String, workspaceId: String) async throws -> AgentHostBinding {
        let b = AgentHostBinding(localId: localId, definitionId: definitionId, homeWorkspaceId: workspaceId, agentNpub: npub,
                                 templateVersion: AgentDefinitions.legacyTemplateVersion)
        bound.append(b)
        return b
    }
    func existing(_ localId: String, settings s: AgentPortableSettings) { settings[localId] = s }
    func bindExisting(_ b: AgentHostBinding, _ s: AgentPortableSettings) { bound.append(b); settings[b.localId] = s }
    func set(fail: AgentApplyFailure?) { failApply = fail }
    func set(models m: [String]) { models = m }
    func set(dropFolders d: Bool) { dropFolders = d }
}

private actor FakeApproval: AgentLocalApproval {
    var answer: Bool?
    var asked = 0
    private var revoke: FakeStore?
    func revokeDuringApproval(_ store: FakeStore) { revoke = store }
    func decision(for edition: AgentEdition, current: AgentPortableSettings?) async -> Bool? {
        asked += 1
        await revoke?.assign(nil)
        return answer
    }
    func set(_ a: Bool?) { answer = a }
}

final class AgentMachineReconcilerTests: XCTestCase {
    let t = AgentDefinitionsTests()
    var owner: String { t.owner }
    var delegate: String { t.delegate }
    let workspace = AgentDefinitionsTests.id(2), binding = AgentDefinitionsTests.id(3), agent = AgentDefinitionsTests.id(1)

    private func make(_ rows: AgentWorkspaceRows = AgentWorkspaceRows(members: [AgentDefinitionsTests.id(7), AgentDefinitionsTests.id(6)]))
        -> (FakeStore, FakeHost, FakeApproval, AgentMachineReconciler) {
        let store = FakeStore(rows, owner: owner), host = FakeHost(), approval = FakeApproval()
        return (store, host, approval, AgentMachineReconciler(workspaceId: workspace, ownerActorId: owner, machineBindingId: binding,
                                                              store: store, host: host, approval: approval))
    }

    private func grant() -> AgentGrant {
        AgentGrant(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: owner, creatorActorId: owner, createdAt: "t"),
                   granteeId: delegate, canRead: true, canWrite: true)
    }

    func testSignedManagementBlocksEditionBypass() async throws {
        let (store, host, approval, _) = make()
        let reconciler = AgentMachineReconciler(workspaceId: workspace, ownerActorId: owner, machineBindingId: binding,
            store: store, host: host, approval: approval, signedManagement: true)
        await approval.set(true)
        await store.add(try t.row(1))
        let first = try await reconciler.reconcile()
        XCTAssertEqual(first[agent], .provisioned)
        await store.add(try t.row(2, t.edit(2, base: 1) { $0.harness = .pi; $0.model = "" }))
        let next = try await reconciler.reconcile()
        XCTAssertEqual(next[agent], .blocked("signed_management_required"))
    }

    func testOwnerCreateWaitsForLocalApprovalThenProvisionsOnceAndAppliesEdits() async throws {
        let (store, host, approval, r) = make()
        let create = try t.row(1)
        await store.add(create)
        var steps = try await r.reconcile()
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .waiting)
        var states = await store.statusWrites.map(\.state)
        XCTAssertEqual(states, [.awaitingLocalApproval], "nothing is created and status is not rewritten while waiting")
        var count = await host.provisions
        XCTAssertEqual(count, 0)

        await approval.set(true)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .provisioned)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .current)
        let written = await store.statusWrites
        XCTAssertEqual(written.map(\.state), [.awaitingLocalApproval, .provisioned])
        XCTAssertEqual(written.last?.appliedEditionId, create.id)
        XCTAssertEqual(written.last?.appliedRevisionNo, 1)
        let npub = await host.npub
        XCTAssertEqual(written.last?.agentNpub, npub)
        count = await host.provisions
        let enrolments = await host.enrolments
        XCTAssertEqual(count, 1)
        XCTAssertEqual(enrolments, 1)

        // An explicit model the machine cannot use is blocked, never substituted; the working revision stays.
        await store.add(try t.row(2, t.edit(2, base: 1) { $0.model = "claude-haiku-5-5" }))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("model_unavailable"))
        var last = await store.statusWrites.last
        XCTAssertEqual(last?.appliedEditionId, create.id)
        XCTAssertEqual(last?.requestedRevisionNo, 2)
        // A harness with no installed runner.
        await store.add(try t.row(3, t.edit(3, base: 2) { $0.harness = .codex; $0.model = "" }))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("harness_unavailable"))
        // The CLI default only where the machine reports the bare harness.
        await store.add(try t.row(4, t.edit(4, base: 3) { $0.harness = .pi; $0.model = "" }))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .applied)
        last = await store.statusWrites.last
        XCTAssertEqual(last?.appliedRevisionNo, 4)
        let applied = await host.settings["local-1"]
        XCTAssertEqual(applied?.harness, .pi)
        states = await store.statusWrites.map(\.state)
        let before = states.count
        _ = try await r.reconcile()
        let after = await store.statusWrites.count
        XCTAssertEqual(after, before, "idempotent")
    }

    func testLocalRejectionAndHostFailureKeepTheWorkingRevision() async throws {
        var (store, host, approval, r) = make()
        await store.add(try t.row(1))
        await approval.set(false)
        var steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .rejected)
        var last = await store.statusWrites.last
        XCTAssertEqual(last?.reason, "rejected_locally")
        let provisions = await host.provisions
        XCTAssertEqual(provisions, 0)

        (store, host, approval, r) = make()
        await store.add(try t.row(1))
        await approval.set(true)
        _ = try await r.reconcile()
        await host.set(fail: AgentApplyFailure("folder_unavailable"))
        await store.add(try t.row(2, t.edit(2, base: 1) { $0.name = "Renamed" }))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("folder_unavailable"))
        last = await store.statusWrites.last
        XCTAssertEqual(last?.appliedRevisionNo, 1)
        XCTAssertEqual(last?.requestedRevisionNo, 2)
    }

    func testDelegatesDraftOnlyOnOfferedBindingsAndNeverWiden() async throws {
        let (store, host, approval, r) = make()
        await store.assign(delegate)
        await store.add(try t.row(1, by: delegate))
        var steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("binding_not_offered"))
        try await r.syncOffer(label: "Mini", offered: true, modelIds: ["pi"], modelsReportedAt: "2026-12-20T00:00:00Z")
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .waiting, "a delegate's create still needs the local owner")
        await approval.set(true)
        _ = try await r.reconcile()
        let appliesBefore = await host.applies
        await store.add(try t.row(2, t.edit(2, base: 1) { $0.internet = .always }, by: delegate))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("owner_approval_required"))
        let appliesAfter = await host.applies
        XCTAssertEqual(appliesAfter, appliesBefore, "nothing is applied")
        // The owner authorises the widening by saving on top of it.
        await store.add(try t.row(3, t.edit(3, base: 2) { $0.internet = .always }))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .applied)
    }

    func testOnlyOwnerScopedRowsAndOwnerStatusCount() async throws {
        let (store, host, _, r) = make()
        // A foreign-owner create and a status spoofed by a grantee are ignored.
        await store.add(try t.row(1, ownerId: AgentDefinitionsTests.id(8)))
        var steps = try await r.reconcile()
        XCTAssertTrue(steps.isEmpty)
        let create = try t.row(2)
        await store.add(create)
        var spoof = AgentStatus(agentId: agent, machineBindingId: binding, requested: create, applied: create, state: .applied)
        spoof.meta = AgentRowMeta(id: AgentDefinitionsTests.id(9), ownerId: owner, creatorActorId: delegate, createdAt: "2026-12-20T00:00:09Z")
        await store.add(spoof)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .waiting, "a non-owner status does not mark the create applied")
        // Another machine's edition is not ours.
        await store.add(try t.row(4, AgentDefinitionsTests.Over(binding: AgentDefinitionsTests.id(5)), agent: AgentDefinitionsTests.id(4)))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[AgentDefinitionsTests.id(4)], .skipped)
        let provisions = await host.provisions
        XCTAssertEqual(provisions, 0)
    }

    func testAdoptionKeepsTheExistingAgentAndIsRetrySafe() async throws {
        let (store, host, _, r) = make()
        let current = try AgentPortableSettings(name: "Existing", harness: .pi, modelId: "", instructors: [AgentDefinitionsTests.npubA],
                                                internet: .hours24, folders: [try AgentFolder(path: "/work", mode: .readOnly)])
        await host.existing("primary", settings: current)
        let edition = try await r.adopt(localId: "primary")
        XCTAssertEqual(edition.kind, .adopt)
        XCTAssertEqual(edition.revisionNo, 1)
        XCTAssertEqual(edition.baseEditionId, "")
        XCTAssertEqual(edition.settings, current)
        XCTAssertEqual(edition.templateVersion, AgentDefinitions.legacyTemplateVersion)
        let again = try await r.adopt(localId: "primary")
        XCTAssertEqual(again.agentId, edition.agentId, "a retry reuses the same agent_id")
        let (editions, statuses, provisions, enrolments) = (await store.editionWrites, await store.statusWrites, await host.provisions, await host.enrolments)
        XCTAssertEqual(editions, 1)
        XCTAssertEqual(statuses.map(\.state), [.applied])
        let npub = await host.npub
        XCTAssertEqual(statuses.first?.agentNpub, npub)
        XCTAssertEqual(provisions + enrolments, 0, "no new identity or enrolment")
        let steps = try await r.reconcile()
        XCTAssertEqual(steps[edition.agentId], .current)
    }

    func testPromotionNeedsTheLocalOwnerAndLeavesTheOldHomePassive() async throws {
        let oldHome = AgentDefinitionsTests.id(5)
        let (store, host, approval, r) = make()
        let current = try t.settings(AgentDefinitionsTests.Over())
        await host.bindExisting(AgentHostBinding(localId: "local-9", definitionId: agent, homeWorkspaceId: oldHome, agentNpub: await host.npub), current)
        await store.add(try t.row(1, AgentDefinitionsTests.Over(kind: .backup, home: oldHome)))
        await store.add(try t.row(2, AgentDefinitionsTests.Over(kind: .promote, revision: 2, base: AgentDefinitionsTests.id(1), home: workspace)))
        var steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .waiting)
        await approval.set(true)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .applied)
        let (promotions, bound) = (await host.promotions, await host.bound)
        XCTAssertEqual(promotions, 1)
        XCTAssertEqual(bound.first?.homeWorkspaceId, workspace)
        // In the old home workspace, its editions are now passive on this machine.
        let oldStore = FakeStore(AgentWorkspaceRows(members: [owner]), owner: owner)
        await oldStore.add(try t.row(1, AgentDefinitionsTests.Over(home: oldHome)))
        let old = AgentMachineReconciler(workspaceId: oldHome, ownerActorId: owner, machineBindingId: binding, store: oldStore, host: host, approval: approval)
        steps = try await old.reconcile()
        XCTAssertEqual(steps[agent], .skipped)
    }

    func testOfferIsWrittenOnlyWhenItChanges() async throws {
        let (store, _, _, r) = make()
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["pi"], modelsReportedAt: "2026-12-20T00:00:00Z")
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["pi"], modelsReportedAt: "2026-12-20T00:00:05Z")
        var writes = await store.machineWrites
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0.offered, false, "not offered until the owner chooses")
        try await r.syncOffer(label: "Mini", offered: true, modelIds: ["pi"], modelsReportedAt: "2026-12-20T00:00:05Z")
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["pi", "claude_code"], modelsReportedAt: "2026-12-20T00:00:06Z")
        writes = await store.machineWrites
        XCTAssertEqual(writes.count, 3)
        XCTAssertNotNil(writes[1].1, "updates the existing row")
        XCTAssertEqual(writes[2].0.offered, true, "keeps the owner's choice")
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["pi", "claude_code"], modelsReportedAt: "2026-12-20T00:11:00.123Z")
        writes = await store.machineWrites
        XCTAssertEqual(writes.count, 4)
        XCTAssertTrue(writes[3].0.offered)
        XCTAssertEqual(writes[3].0.modelsReportedAt, "2026-12-20T00:11:00.123Z")
    }

    func testALocalDeclineHoldsAfterARestartWithoutAskingAgain() async throws {
        let (store, host, approval, r) = make()
        await store.add(try t.row(1))
        await approval.set(false)
        _ = try await r.reconcile()
        // A restarted session (or another Mac session) that has no local answer: the owner-written status still holds.
        let fresh = FakeApproval()
        let restarted = AgentMachineReconciler(workspaceId: workspace, ownerActorId: owner, machineBindingId: binding,
                                               store: store, host: host, approval: fresh)
        for _ in 0..<2 {
            let steps = try await restarted.reconcile()
            XCTAssertEqual(steps[agent], .rejected)
        }
        let (asked, writes, provisions) = (await fresh.asked, await store.statusWrites, await host.provisions)
        XCTAssertEqual(asked, 0, "never asked again for the same request")
        XCTAssertEqual(writes.map(\.state), [.rejected], "no status churn")
        XCTAssertEqual(provisions, 0)
        // Models changing later never turns the decline into another state.
        await host.set(models: [])
        let steps = try await restarted.reconcile()
        XCTAssertEqual(steps[agent], .rejected)
        // A new request (an owner save on a new create for another agent) is asked normally.
        await store.add(try t.row(5, agent: AgentDefinitionsTests.id(9)))
        await host.set(models: ["claude_code/claude-opus-5-5"])
        let next = try await restarted.reconcile()
        XCTAssertEqual(next[AgentDefinitionsTests.id(9)], .waiting)
    }

    func testTheOwnerOffersThisMachineSoAnExplicitDelegateCanCreateOnIt() async throws {
        let (store, _, approval, r) = make()
        do { try await r.setOffered(true); XCTFail("no offer row before the machine reported its models") }
        catch let failure as AgentApplyFailure { XCTAssertEqual(failure.reason, "machine_not_reported") }
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["claude_code/claude-opus-5-5"], modelsReportedAt: "2026-12-20T00:00:00Z")
        await store.assign(delegate)
        await store.add(try t.row(1, by: delegate))
        var steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("binding_not_offered"))
        try await r.setOffered(true)
        try await r.setOffered(true)
        var writes = await store.machineWrites
        XCTAssertEqual(writes.count, 2, "written once on change")
        XCTAssertEqual(writes.last?.0.modelIds, ["claude_code/claude-opus-5-5"], "keeps the signed model list")
        // The model report keeps the owner's choice.
        try await r.syncOffer(label: "Mini", offered: nil, modelIds: ["claude_code/claude-opus-5-5", "pi"], modelsReportedAt: "2026-12-20T00:00:09Z")
        let offered = try await r.currentOffer()?.offered
        XCTAssertEqual(offered, true)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .waiting, "reachable, still with local approval")
        await approval.set(true)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .provisioned)
        // Withdrawing the offer stops further delegate creates on this machine.
        try await r.setOffered(false)
        writes = await store.machineWrites
        XCTAssertEqual(writes.last?.0.offered, false)
        await store.add(try t.row(2, by: delegate, agent: AgentDefinitionsTests.id(9)))
        steps = try await r.reconcile()
        XCTAssertEqual(steps[AgentDefinitionsTests.id(9)], .blocked("binding_not_offered"))
    }

    func testADelegateWhoLeftTheWorkspaceIsNoLongerTrusted() async throws {
        let (store, host, approval, r) = make()
        await store.assign(delegate)
        await store.add(try t.row(1))
        await approval.set(true)
        _ = try await r.reconcile()
        await store.set(members: [owner])
        await store.add(try t.row(2, t.edit(2, base: 1) { $0.name = "Renamed" }, by: delegate))
        let applies = await host.applies
        let steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .current, "the removed member's edit is rejected, the owner's revision stays")
        let after = await host.applies
        XCTAssertEqual(after, applies)
    }

    // MARK: - Row 18 recovery, read-back and delegate availability

    func testRecoveryPromoteUsesTheMachinesCurrentSettingsWithoutABackup() async throws {
        let oldHome = AgentDefinitionsTests.id(5)
        let (store, host, approval, r) = make()
        let current = try t.settings(AgentDefinitionsTests.Over(model: "", name: "Runs here"))
        let bound = AgentHostBinding(localId: "local-9", definitionId: agent, homeWorkspaceId: oldHome, agentNpub: await host.npub)
        await host.bindExisting(bound, current)
        await host.set(models: ["claude_code"])
        // The owner previewed exactly what this machine runs; nothing in this workspace yet (no backup).
        let preview = try await r.machineSettings(localId: "local-9")
        XCTAssertEqual(preview.settings, current)
        do { _ = try await r.promoteFromMachine(localId: "local-9", preview: try t.settings(AgentDefinitionsTests.Over(name: "Stale")))
             XCTFail("a changed preview writes nothing") }
        catch let f as AgentApplyFailure { XCTAssertEqual(f.reason, "settings_changed") }
        let promote = try await r.promoteFromMachine(localId: "local-9", preview: preview.settings)
        XCTAssertEqual(promote.kind, .promote)
        XCTAssertEqual(promote.revisionNo, 1)
        XCTAssertEqual(promote.baseEditionId, "")
        XCTAssertEqual(promote.homeWorkspaceId, workspace)
        XCTAssertEqual(promote.machineBindingId, binding)
        XCTAssertEqual(promote.settings, current, "the machine's settings, not a backup's")
        let again = try await r.promoteFromMachine(localId: "local-9", preview: preview.settings)
        XCTAssertEqual(again.id, promote.id, "a retry reuses the same promote")
        let writes = await store.editionWrites
        XCTAssertEqual(writes, 1)
        // The owner's confirmation is the local approval; the pass switches the home and reports what it applied.
        await approval.set(true)
        let steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .applied)
        let (moved, last) = (await host.bound.first, await store.statusWrites.last)
        XCTAssertEqual(moved?.homeWorkspaceId, workspace)
        XCTAssertEqual(last?.appliedEditionId, promote.id)
        let applied = await host.settings["local-9"]
        XCTAssertEqual(applied, current, "applied = preview")
        do { _ = try await r.promoteFromMachine(localId: "local-9", preview: current); XCTFail() }
        catch let f as AgentApplyFailure { XCTAssertEqual(f.reason, "already_home") }
    }

    func testRecoveryPromoteContinuesAConfirmedBackupChain() async throws {
        let oldHome = AgentDefinitionsTests.id(5)
        let (store, host, _, r) = make()
        let current = try t.settings(AgentDefinitionsTests.Over(name: "Runs here"))
        await host.bindExisting(AgentHostBinding(localId: "local-9", definitionId: agent, homeWorkspaceId: oldHome, agentNpub: await host.npub), current)
        await store.add(try t.row(1, AgentDefinitionsTests.Over(kind: .backup, home: oldHome, name: "Older backup")))
        let promote = try await r.promoteFromMachine(localId: "local-9", preview: current)
        XCTAssertEqual(promote.revisionNo, 2)
        XCTAssertEqual(promote.baseEditionId, AgentDefinitionsTests.id(1), "the backup stays the base (fallback), the machine's settings win")
        XCTAssertEqual(promote.settings, current)
        // Another root already requested here is a different request: nothing is written.
        let (other, _, _, r2) = make()
        await host.set(models: ["claude_code/claude-opus-5-5"])
        await other.add(try t.row(2, AgentDefinitionsTests.Over(kind: .promote, home: workspace, name: "Someone else's")))
        let r2Host = AgentMachineReconciler(workspaceId: workspace, ownerActorId: owner, machineBindingId: binding, store: other, host: host,
                                            approval: FakeApproval())
        _ = r2
        do { _ = try await r2Host.promoteFromMachine(localId: "local-9", preview: current); XCTFail() }
        catch let f as AgentApplyFailure { XCTAssertEqual(f.reason, "home_conflict") }
    }

    func testNothingIsReportedAppliedUnlessTheMachineRunsWhatWasApproved() async throws {
        let (store, host, approval, r) = make()
        await store.add(try t.row(1))
        await approval.set(true)
        await host.set(dropFolders: true)
        let steps = try await r.reconcile()
        XCTAssertEqual(steps[agent], .blocked("applied_mismatch"))
        let last = await store.statusWrites.last
        XCTAssertEqual(last?.appliedEditionId, "", "not marked applied")
        await host.set(dropFolders: false)
        let retry = try await r.reconcile()
        XCTAssertEqual(retry[agent], .provisioned, "the idempotent retry applies it fully")
    }

    func testLegacyGrantAndRevokedChiefCannotProvisionEvenWithApproval() async throws {
        let (store, _, approval, r) = make()
        await store.add(grant())
        try await r.syncOffer(label: "Mini", offered: true, modelIds: ["claude_code/claude-opus-5-5"],
                              modelsReportedAt: "2026-12-20T00:00:00Z")
        await store.add(try t.row(1, by: delegate))
        let legacy = try await r.reconcile()
        XCTAssertEqual(legacy[agent], .skipped)
        await store.assign(delegate)
        let pending = try await r.reconcile()
        XCTAssertEqual(pending[agent], .waiting)
        await store.assign(nil)
        await approval.set(true)
        let revoked = try await r.reconcile()
        XCTAssertEqual(revoked[agent], .skipped)
        await store.assign(delegate)
        await approval.revokeDuringApproval(store)
        let changedDuringApproval = try await r.reconcile()
        XCTAssertEqual(changedDuringApproval[agent], .skipped)
    }

    func testChiefCanCreateOnTheOfferedMacEndToEnd() async throws {
        let (store, host, approval, r) = make()
        await store.assign(delegate)
        await host.set(models: ["claude_code", "claude_code/claude-opus-5-5"])
        try await r.syncOffer(label: "Mac mini", offered: nil, modelIds: ["claude_code", "claude_code/claude-opus-5-5"],
                              modelsReportedAt: "2026-12-20T00:00:00Z")
        let mine = RemoteAgentEditorService(workspaceId: workspace, ownerActorId: owner, selfActorId: delegate,
                                            store: EditorView(store: store, signer: delegate), devices: { [] })
        var snapshot = try await mine.load()
        XCTAssertEqual(snapshot.machines.map(\.offered), [false])
        do { _ = try await mine.create(try t.settings(AgentDefinitionsTests.Over(model: "")), machineBindingId: binding); XCTFail() }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "binding_not_offered") }

        try await r.setOffered(true)
        snapshot = try await mine.load()
        XCTAssertEqual(snapshot.machines.filter(\.offered).map(\.bindingId), [binding], "the delegate sees the offered Mac")
        let created = try await mine.create(try t.settings(AgentDefinitionsTests.Over(model: "")), machineBindingId: binding)
        var steps = try await r.reconcile()
        XCTAssertEqual(steps[created.agentId], .waiting)
        await approval.set(true)
        steps = try await r.reconcile()
        XCTAssertEqual(steps[created.agentId], .provisioned)

        await store.assign(nil)
        let revoked = try await mine.load()
        XCTAssertFalse(revoked.canEdit)
        do {
            _ = try await mine.create(try t.settings(AgentDefinitionsTests.Over(model: "")), machineBindingId: binding)
            XCTFail("revoked Chief of Staff created a draft")
        } catch is FreshCoreError {}
    }
}
