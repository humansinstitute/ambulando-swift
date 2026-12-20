@testable import AmbulandoCore
import XCTest

/// The Mac remote agent editor: chain selection with conflicts and next save (shared vectors, `selection`), projection
/// for owner, delegate and stranger, form checks and every save path against an in-memory store. No network or keychain.
final class MacRemoteAgentEditorTests: XCTestCase {
    static var vectors: CoreJSON {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AgentDefinitions/MacRemoteAgentEditor-vectors.json")
        return try! CoreJSON.parse(Data(contentsOf: url))
    }

    /// Server rows carry `agent_id` as a column; the shared vectors give it in the payload only.
    static func edition(_ row: CoreJSON) -> AgentEdition? {
        guard var fields = row.fields else { return nil }
        fields["agent_id"] = row["payload"]?["agent_id"]
        return try? AgentEdition(row: .object(fields))
    }

    func testChainSelectionConflictsAndNextSaveFollowTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["selection"]?.values)
        XCTAssertEqual(cases.count, 14)
        for v in cases {
            let name = v["name"]?.text ?? ""
            let owner = v["owner_id"]!.text!, agent = v["agent_id"]!.text!
            let delegates = Set(v["delegates"]?.values?.compactMap(\.text) ?? [])
            let editions = (v["editions"]?.values ?? []).compactMap(Self.edition)
            let chain = AgentDefinitions.editorChain(editions, ownerActorId: owner, agentId: agent, authority: {
                AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: owner, delegates: delegates)
            }, appliedEditionId: v["applied_edition_id"]?.text ?? "")
            let e = v["expected"]!
            XCTAssertEqual(chain.requested.edition?.id ?? "", e["edition"]?.text, name)
            XCTAssertEqual(chain.requested.path, e["path"]?.values?.compactMap(\.text), name)
            XCTAssertEqual(Set(chain.requested.rejected), Set(e["rejected"]?.values?.compactMap(\.text) ?? []), name)
            XCTAssertEqual(Set(chain.ignored), Set(e["ignored"]?.values?.compactMap(\.text) ?? []), name)
            XCTAssertEqual(Set(chain.conflicts), Set((e["conflicts"]?.values ?? []).map {
                AgentEditionConflict(id: $0["id"]!.text!, baseEditionId: $0["base_edition_id"]!.text!, winnerId: $0["winner_id"]!.text!)
            }), name)
            XCTAssertEqual(chain.requested.baseline?.id ?? "", e["baseline"]?.text, name)
            XCTAssertEqual(chain.next, AgentNextEdition(baseEditionId: e["next"]!["base_edition_id"]!.text!,
                                                        revisionNo: e["next"]!["revision_no"]!.number!), name)
        }
    }

    // MARK: - Fixtures

    static func id(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }
    static let owner = id(1), delegate = id(2), stranger = id(3), member = id(4)
    static let workspace = id(10), otherWorkspace = id(11)
    static let mini = id(20), laptop = id(21), miniThere = id(22)
    static let instructor = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"

    static func settings(_ name: String = "Researcher", harness: AgentHarness = .claudeCode, model: String = "",
                         instructors: [String] = [], internet: AgentInternetMode = .off, folders: [String] = []) throws -> AgentPortableSettings {
        try AgentPortableSettings(name: name, harness: harness, modelId: model, instructors: instructors, internet: internet,
                                  folders: folders.map { try AgentFolder(path: $0, mode: .readOnly) })
    }

    actor FakeStore: RemoteAgentEditorStore {
        var rowsValue: AgentWorkspaceRows
        let writer: String
        var clock = 0
        var inserted: [AgentEdition] = []
        var grantWrites: [String] = []
        var machineWrites: [(AgentMachineOffer, String?)] = []

        init(_ rows: AgentWorkspaceRows, writer: String) {
            rowsValue = rows
            self.writer = writer
        }

        func stamp() -> String {
            clock += 1
            return String(format: "2026-12-21T00:00:%02dZ", clock)
        }

        func rows() async throws -> AgentWorkspaceRows { rowsValue }

        func insertEdition(_ edition: AgentEdition) async throws {
            let stored = try AgentEdition(meta: AgentRowMeta(id: edition.id, ownerId: edition.meta.ownerId, creatorActorId: writer, createdAt: stamp()),
                                          agentId: edition.agentId, revisionNo: edition.revisionNo, kind: edition.kind,
                                          baseEditionId: edition.baseEditionId, homeWorkspaceId: edition.homeWorkspaceId,
                                          machineBindingId: edition.machineBindingId, settings: edition.settings,
                                          templateVersion: edition.templateVersion)
            inserted.append(stored)
            rowsValue.editions.append(stored)
        }

        func insertGrant(granteeId: String) async throws {
            grantWrites.append("+" + granteeId)
            rowsValue.grants.append(AgentGrant(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: writer, creatorActorId: writer,
                                                                  createdAt: stamp()), granteeId: granteeId, canRead: true, canWrite: true))
        }

        func deleteGrant(rowId: String) async throws {
            grantWrites.append("-" + rowId)
            rowsValue.grants.removeAll { $0.meta.id == rowId }
        }

        func saveMachine(_ offer: AgentMachineOffer, existingId: String?) async throws {
            machineWrites.append((offer, existingId))
            var stored = offer
            stored.meta = AgentRowMeta(id: existingId ?? UUID().uuidString.lowercased(), ownerId: writer, creatorActorId: writer, createdAt: stamp())
            rowsValue.machines.removeAll { $0.meta?.id == existingId }
            rowsValue.machines.append(stored)
        }

        func addStatus(_ status: AgentStatus) {
            var s = status
            s.meta = AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: MacRemoteAgentEditorTests.owner,
                                  creatorActorId: MacRemoteAgentEditorTests.owner, createdAt: stamp())
            rowsValue.statuses.append(s)
        }

        func shareEditions(_ editions: [AgentEdition]) { rowsValue.editions = editions }
        func shareMachines(_ machines: [AgentMachineOffer]) { rowsValue.machines = machines }
    }

    static func offer(_ binding: String, offered: Bool, models: [String] = ["claude_code", "claude_code/opus"]) throws -> AgentMachineOffer {
        var o = try AgentMachineOffer(bindingId: binding, label: "Mac mini", offered: offered, modelIds: models, modelsReportedAt: "2026-12-20T00:00:00Z")
        o.meta = AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: owner, creatorActorId: owner, createdAt: "2026-12-20T00:00:00Z")
        return o
    }

    static let devices: @Sendable () async throws -> [(id: String, name: String, revoked: Bool, modelIds: [String]?)] = {
        [(id: mini, name: "Mac mini", revoked: false, modelIds: ["claude_code", "claude_code/opus", "codex/gpt-5"]),
         (id: laptop, name: "MacBook", revoked: false, modelIds: nil)]
    }

    func service(_ store: FakeStore, as me: String, workspace: String = workspace, owner: String = owner) -> RemoteAgentEditorService {
        RemoteAgentEditorService(workspaceId: workspace, ownerActorId: owner, selfActorId: me, store: store, devices: Self.devices)
    }

    // MARK: - Projection

    func testOwnerSeesTheDirectoryDelegateOnlyOffersAndStrangerNothing() async throws {
        let rows = AgentWorkspaceRows(machines: [try Self.offer(Self.mini, offered: true), try Self.offer(Self.laptop, offered: false)],
                                      members: [Self.owner, Self.delegate, Self.stranger])
        let owner = try await service(FakeStore(rows, writer: Self.owner), as: Self.owner).load()
        XCTAssertTrue(owner.isOwner)
        XCTAssertEqual(owner.machines.map(\.bindingId), [Self.mini, Self.laptop], "sorted by name")
        XCTAssertNil(owner.machines.first { $0.bindingId == Self.laptop }?.modelIds ?? nil, "the directory is the source of models")
        XCTAssertEqual(owner.machines.first { $0.bindingId == Self.mini }?.offered, true)

        let delegate = try await service(FakeStore(rows, writer: Self.delegate), as: Self.delegate).load()
        XCTAssertTrue(delegate.selfIsDelegate)
        XCTAssertEqual(delegate.machines.map(\.bindingId), [Self.mini, Self.laptop], "the owner's offers, never the directory")
        XCTAssertEqual(delegate.machines.map(\.offered), [true, false])
        XCTAssertEqual(delegate.editor, .delegate)

        // A member without a grant reads no owner-scope rows at all.
        let stranger = try await service(FakeStore(AgentWorkspaceRows(members: [Self.owner, Self.stranger]), writer: Self.stranger), as: Self.stranger).load()
        XCTAssertFalse(stranger.canEdit)
        XCTAssertTrue(stranger.machines.isEmpty)
    }

    // MARK: - Form

    func testDraftOffersOnlyReportedModelsAndExplainsWhy() throws {
        let machines = [RemoteAgentMachine(bindingId: Self.mini, name: "Mac mini", modelIds: ["claude_code", "claude_code/opus", "codex/gpt-5"],
                                           revoked: false, offered: false, offerRowId: nil),
                        RemoteAgentMachine(bindingId: Self.laptop, name: "MacBook", modelIds: nil, revoked: false, offered: false, offerRowId: nil)]
        var draft = RemoteAgentDraft()
        draft.name = "Researcher"
        XCTAssertEqual(draft.problem(machines, editing: nil, delegate: false), "Choose a machine.")
        draft.machineId = Self.laptop
        XCTAssertEqual(draft.problem(machines, editing: nil, delegate: false), "MacBook hasn't reported its models yet. Open Ambulando Agents on it.")
        draft.machineId = Self.mini
        XCTAssertEqual(draft.modelChoices(machines).map(\.modelId), ["", "opus"])
        XCTAssertEqual(draft.modelChoices(machines).map(\.label), ["default", "opus"])
        draft.modelId = "sonnet"
        XCTAssertEqual(draft.problem(machines, editing: nil, delegate: false), "Choose a model this machine reports.")
        draft.harness = .codex
        XCTAssertEqual(draft.modelChoices(machines).map(\.modelId), ["gpt-5"], "no default where only an explicit model is reported")
        draft.modelId = "gpt-5"
        XCTAssertNil(draft.problem(machines, editing: nil, delegate: false))
        draft.name = "  "
        XCTAssertEqual(draft.problem(machines, editing: nil, delegate: false), "Name the agent.")
    }

    // MARK: - Saves

    func testOwnerCreatesEditsAndAStaleFormNeverOverwritesANewerRevision() async throws {
        let store = FakeStore(AgentWorkspaceRows(members: [Self.owner, Self.delegate]), writer: Self.owner)
        let owner = service(store, as: Self.owner)
        let created = try await owner.create(try Self.settings(), machineBindingId: Self.mini)
        XCTAssertEqual(created.kind, .create)
        XCTAssertEqual(created.revisionNo, 1)
        XCTAssertEqual(created.baseEditionId, "")
        XCTAssertEqual(created.homeWorkspaceId, Self.workspace)
        XCTAssertEqual(created.meta.ownerId, Self.owner)

        let edited = try await owner.edit(created.agentId, settings: try Self.settings(model: "opus"), expectedHeadId: created.id)
        XCTAssertEqual(edited.revisionNo, 2)
        XCTAssertEqual(edited.baseEditionId, created.id)
        XCTAssertEqual(edited.machineBindingId, Self.mini, "the machine binding is permanent")

        // A form opened on revision 1 cannot save over revision 2.
        do {
            _ = try await owner.edit(created.agentId, settings: try Self.settings(model: ""), expectedHeadId: created.id)
            XCTFail("stale form saved")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "conflict") }
        // Unusable model on the machine.
        do {
            _ = try await owner.edit(created.agentId, settings: try Self.settings(model: "sonnet"), expectedHeadId: edited.id)
            XCTFail("unreported model saved")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "model_unavailable") }
        let inserted = await store.inserted
        XCTAssertEqual(inserted.count, 2)

        let snapshot = try await owner.load()
        let view = try XCTUnwrap(snapshot.agent(created.agentId))
        XCTAssertEqual(view.requested?.id, edited.id)
        XCTAssertTrue(view.pending)
        XCTAssertEqual(view.statusLine, "Requested 2 · not applied yet · pending")
        await store.addStatus(AgentStatus(agentId: created.agentId, machineBindingId: Self.mini, requested: edited, applied: created,
                                          state: .blocked, reason: "model_unavailable"))
        let blocked = try await owner.load().agent(created.agentId)
        XCTAssertEqual(blocked?.statusLine, "Requested 2 · applied 1 · blocked: the machine doesn't report that model")
    }

    func testDelegateDraftsOnlyOnOfferedMachinesAndCannotWiden() async throws {
        let ownerStore = FakeStore(AgentWorkspaceRows(machines: [try Self.offer(Self.mini, offered: false)], members: [Self.owner, Self.delegate]),
                                   writer: Self.owner)
        let owner = service(ownerStore, as: Self.owner)
        let created = try await owner.create(try Self.settings(folders: ["/agents/r"]), machineBindingId: Self.mini)
        try await owner.setDelegate(Self.delegate, enabled: true)
        let rows = await ownerStore.rowsValue

        // The delegate reads the owner's rows (not the grants) through their own grant.
        let delegateStore = FakeStore(AgentWorkspaceRows(editions: rows.editions, machines: rows.machines, members: rows.members), writer: Self.delegate)
        let delegate = service(delegateStore, as: Self.delegate)
        do {
            _ = try await delegate.create(try Self.settings("Writer"), machineBindingId: Self.mini)
            XCTFail("created on an unoffered machine")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "binding_not_offered") }

        try await owner.setOffered(Self.mini, offered: true)
        let offers = await ownerStore.rowsValue.machines
        XCTAssertEqual(offers.count, 1)
        XCTAssertEqual(offers.first?.modelIds, ["claude_code", "claude_code/opus"], "offering keeps the machine's signed model list")
        await delegateStore.shareMachines(offers)
        let drafted = try await delegate.create(try Self.settings("Writer"), machineBindingId: Self.mini)
        XCTAssertEqual(drafted.meta.ownerId, Self.owner, "saved under the owner, signed by the delegate")

        do {
            _ = try await delegate.edit(created.agentId, settings: try Self.settings(internet: .always, folders: ["/agents/r"]), expectedHeadId: created.id)
            XCTFail("delegate widened internet")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "owner_approval_required") }
        do {
            _ = try await delegate.edit(created.agentId, settings: try Self.settings(instructors: [Self.instructor], folders: ["/agents/r"]),
                                        expectedHeadId: created.id)
            XCTFail("delegate added an instructor")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "owner_approval_required") }
        let narrowed = try await delegate.edit(created.agentId, settings: try Self.settings(model: "opus"), expectedHeadId: created.id)
        XCTAssertEqual(narrowed.revisionNo, 2)

        // Withdrawing the offer stops new drafts there, not edits of agents already on it.
        try await owner.setOffered(Self.mini, offered: false)
        await delegateStore.shareMachines(await ownerStore.rowsValue.machines)
        do {
            _ = try await delegate.create(try Self.settings("Third"), machineBindingId: Self.mini)
            XCTFail("created on a withdrawn machine")
        } catch let e as FreshCoreError { XCTAssertEqual(e.code, "binding_not_offered") }
        let again = try await delegate.edit(created.agentId, settings: try Self.settings(), expectedHeadId: narrowed.id)
        XCTAssertEqual(again.revisionNo, 3)

        // Promotion is the owner's alone; grants are the owner's alone.
        do { try await delegate.setDelegate(Self.member, enabled: true); XCTFail("delegate granted") }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "owner_only") }
        do { try await delegate.setOffered(Self.mini, offered: false); XCTFail("delegate changed an offer") }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "owner_only") }
    }

    func testOwnerGrantsOnlyCurrentMembersAndRevokes() async throws {
        let store = FakeStore(AgentWorkspaceRows(members: [Self.owner, Self.delegate]), writer: Self.owner)
        let owner = service(store, as: Self.owner)
        do { try await owner.setDelegate(Self.stranger, enabled: true); XCTFail("granted a non-member") }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "not_member") }
        try await owner.setDelegate(Self.delegate, enabled: true)
        try await owner.setDelegate(Self.delegate, enabled: true)
        let granted = try await owner.load().grants.map(\.granteeId)
        XCTAssertEqual(granted, [Self.delegate])
        try await owner.setDelegate(Self.delegate, enabled: false)
        let remaining = try await owner.load().grants
        XCTAssertTrue(remaining.isEmpty)
        let writes = await store.grantWrites
        XCTAssertEqual(writes.count, 2, "a repeated grant writes nothing")
    }

    func testBackupRefreshPromoteAndSemanticCopy() async throws {
        let homeStore = FakeStore(AgentWorkspaceRows(members: [Self.owner]), writer: Self.owner)
        let home = service(homeStore, as: Self.owner)
        let created = try await home.create(try Self.settings(model: "opus"), machineBindingId: Self.mini)
        await homeStore.addStatus(AgentStatus(agentId: created.agentId, machineBindingId: Self.mini, requested: created, applied: created,
                                              state: .applied, agentNpub: Self.instructor))
        let homeSnapshot = try await home.load()
        let source = try XCTUnwrap(homeSnapshot.agent(created.agentId))
        XCTAssertEqual(source.statusLine, "Requested 1 · applied 1 · up to date")

        // Passive backup in another workspace the same person owns.
        let otherStore = FakeStore(AgentWorkspaceRows(members: [Self.owner]), writer: Self.owner)
        let other = service(otherStore, as: Self.owner, workspace: Self.otherWorkspace)
        let first = try await other.backup(source)
        XCTAssertEqual([first.kind.rawValue, String(first.revisionNo), first.baseEditionId], ["backup", "1", ""])
        XCTAssertEqual(first.homeWorkspaceId, Self.workspace, "a backup names the current home")
        let refreshed = try await other.backup(source)
        XCTAssertEqual(refreshed.revisionNo, 2)
        XCTAssertEqual(refreshed.baseEditionId, first.id)
        let otherSnapshot = try await other.load()
        let passive = try XCTUnwrap(otherSnapshot.agent(created.agentId))
        XCTAssertTrue(passive.isBackupOnly)
        XCTAssertNil(passive.requested, "a backup is never requested of a machine")
        XCTAssertEqual(passive.statusLine, "Backup revision 2 · may be stale")

        // Editing is refused on a backup; promotion makes this workspace home on the machine's binding here.
        do { _ = try await other.edit(created.agentId, settings: try Self.settings(), expectedHeadId: refreshed.id); XCTFail("edited a backup") }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "agent_not_on_machine") }
        let promoted = try await other.promote(created.agentId, machineBindingId: Self.mini)
        XCTAssertEqual([promoted.kind.rawValue, String(promoted.revisionNo), promoted.baseEditionId, promoted.homeWorkspaceId],
                       ["promote", "3", refreshed.id, Self.otherWorkspace])
        let homed = try await other.load().agent(created.agentId)
        XCTAssertEqual(homed?.requested?.id, promoted.id)
        XCTAssertFalse(homed?.isBackupOnly ?? true)

        // A delegate cannot promote.
        let delegateStore = FakeStore(AgentWorkspaceRows(editions: await otherStore.rowsValue.editions, members: [Self.owner, Self.delegate]),
                                      writer: Self.delegate)
        do { _ = try await service(delegateStore, as: Self.delegate, workspace: Self.otherWorkspace).promote(created.agentId, machineBindingId: Self.mini) }
        catch let e as FreshCoreError { XCTAssertTrue(["owner_only", "invalid_backup"].contains(e.code), e.code) }

        // Semantic copy: same portable settings, fresh agent, original untouched.
        var copy = RemoteAgentDraft.copy(of: source)
        XCTAssertEqual(copy.name, "Copy of Researcher")
        XCTAssertNil(copy.machineId)
        XCTAssertNil(copy.modelId)
        copy.machineId = Self.mini
        copy.modelId = "opus"
        let before = await homeStore.inserted.count
        let copied = try await home.create(try copy.settings(), machineBindingId: Self.mini)
        XCTAssertNotEqual(copied.agentId, created.agentId)
        XCTAssertEqual(copied.kind, .create)
        let after = try await home.load()
        XCTAssertEqual(after.agent(created.agentId)?.requested?.id, created.id)
        let count = await homeStore.inserted.count
        XCTAssertEqual(count, before + 1)
    }

    func testOwnerSaveShowsWhatItApprovesBeyondTheBaseline() throws {
        var draft = RemoteAgentDraft()
        draft.name = "R"
        draft.modelId = ""
        draft.internet = .always
        draft.folders = [try AgentFolder(path: "/a", mode: .readWrite)]
        draft.instructors = [Self.instructor]
        XCTAssertEqual(draft.widening(from: try Self.settings("R", folders: ["/a"])), ["internet access", "folders", "instructors"])
        XCTAssertEqual(draft.widening(from: nil), [])
    }
}
