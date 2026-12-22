import Foundation
import XCTest
@testable import AmbulandoCore

/// Port of sol `tests/agents-channel.test.js` ("Agents contract rules") plus the shared vectors
/// (`tests/fixtures/agents-channel/vectors.json`, copied to Fixtures/AgentDefinitions/agents-r3-vectors.json).
final class AgentDefinitionsTests: XCTestCase {
    static func id(_ n: Int) -> String {
        let d = String(n)
        return "\(String(repeating: d, count: 8))-\(String(repeating: d, count: 4))-4\(String(repeating: d, count: 3))-8\(String(repeating: d, count: 3))-\(String(repeating: d, count: 12))"
    }
    let owner = id(7), delegate = id(6)
    static let npubA = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"
    static let npubB = NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64))!

    struct Over {
        var kind: AgentEdition.Kind = .create, revision: Int64 = 1, base = "", binding = id(3), home = id(2), model = "claude-opus-5-5"
        var name = "Researcher", internet: AgentInternetMode = .off, instructors = [npubA]
        var folders: [(String, AgentFolder.Mode)] = [("/agents/researcher", .readWrite)], harness: AgentHarness = .claudeCode
    }

    func settings(_ o: Over) throws -> AgentPortableSettings {
        try AgentPortableSettings(name: o.name, harness: o.harness, modelId: o.model, instructors: o.instructors, internet: o.internet,
                                  folders: o.folders.map { try AgentFolder(path: $0.0, mode: $0.1) })
    }

    func row(_ n: Int, _ o: Over = Over(), by: String? = nil, ownerId: String? = nil, agent: String = id(1)) throws -> AgentEdition {
        try AgentEdition(meta: AgentRowMeta(id: Self.id(n), ownerId: ownerId ?? owner, creatorActorId: by ?? owner,
                                            createdAt: "2026-12-20T00:00:0\(n)Z"),
                         agentId: agent, revisionNo: o.revision, kind: o.kind, baseEditionId: o.base, homeWorkspaceId: o.home,
                         machineBindingId: o.binding, settings: settings(o))
    }

    func edit(_ revision: Int64, base: Int, _ change: (inout Over) -> Void = { _ in }) -> Over {
        var o = Over(kind: .edit, revision: revision, base: Self.id(base))
        change(&o)
        return o
    }

    func authority(_ e: AgentEdition) -> AgentAuthority? { AgentDefinitions.authorAuthority(e.meta.creatorActorId, ownerActorId: owner, delegates: [delegate]) }
    func revoked(_ e: AgentEdition) -> AgentAuthority? { e.meta.creatorActorId == owner ? .owner : nil }
    func walk(_ editions: [AgentEdition], _ applied: String = "", _ who: ((AgentEdition) -> AgentAuthority?)? = nil) -> AgentRequested {
        AgentDefinitions.requestedEdition(editions, ownerActorId: owner, agentId: Self.id(1), authority: who ?? { self.authority($0) },
                                          appliedEditionId: applied)
    }

    static var vectors: CoreJSON {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AgentDefinitions/agents-r3-vectors.json")
        return try! CoreJSON.parse(Data(contentsOf: url))
    }

    func portable(_ v: CoreJSON) throws -> AgentPortableSettings {
        try AgentPortableSettings(name: "x", harness: .pi, modelId: "", instructors: v["instructors"]!.values!.map { $0.text! },
                                  internet: AgentInternetMode(rawValue: v["internet"]!.text!)!,
                                  folders: v["folders"]!.values!.map { try AgentFolder(path: $0["path"]!.text!, mode: .init(rawValue: $0["mode"]!.text!)!) })
    }

    func testLegacyOfferWithoutStatusIsVisibleButCannotBeReused() throws {
        let draft = try row(4, Over(name: "Autopilot"), by: delegate)
        var rows = AgentWorkspaceRows(editions: [draft])
        XCTAssertEqual(rows.legacyDrafts(owner: owner), [draft])
        XCTAssertTrue(rows.legacyDrafts(owner: delegate).isEmpty)
        XCTAssertTrue(rows.conflictsWithLegacyAgent(id: draft.agentId, target: Self.id(8), name: "Other"))
        XCTAssertTrue(rows.conflictsWithLegacyAgent(id: Self.id(9), target: draft.machineBindingId, name: "autopilot"))
        XCTAssertFalse(rows.conflictsWithLegacyAgent(id: Self.id(9), target: Self.id(8), name: "Autopilot"))
        rows.statuses = [AgentStatus(agentId: draft.agentId, machineBindingId: draft.machineBindingId,
                                     requested: draft, applied: nil, state: .awaitingLocalApproval)]
        let meta = AgentRowMeta(id: Self.id(8), ownerId: owner, creatorActorId: owner, createdAt: "now")
        rows.statuses[0].meta = meta
        XCTAssertEqual(rows.legacyDrafts(owner: owner), [draft])
        let waiting = rows.statuses[0]
        rows.statuses = [AgentStatus(agentId: draft.agentId, machineBindingId: draft.machineBindingId, requested: draft, applied: nil, state: .rejected)]
        XCTAssertTrue(rows.legacyDrafts(owner: owner).isEmpty)
        func conflicts() -> Bool {
            rows.conflictsWithLegacyAgent(id: Self.id(9), target: draft.machineBindingId, name: "AUTOPILOT")
        }
        XCTAssertTrue(conflicts())
        var retired = AgentStatus(agentId: draft.agentId, machineBindingId: draft.machineBindingId,
                                  requested: draft, applied: nil, state: .rejected, reason: AgentWorkspaceRows.retirementReason)
        retired.meta = draft.meta
        rows.statuses = [retired]
        XCTAssertTrue(conflicts(), "delegate cannot retire")
        retired.meta = meta
        rows.statuses = [retired, waiting]
        XCTAssertTrue(rows.legacyDrafts(owner: owner).isEmpty)
        XCTAssertFalse(conflicts())
        XCTAssertTrue(rows.conflictsWithLegacyAgent(id: draft.agentId, target: Self.id(8), name: "Other"))
        rows.editions.append(try row(5, edit(2, base: 4)))
        XCTAssertTrue(conflicts())
        rows.editions = [draft]
        rows.statuses.append(AgentStatus(agentId: draft.agentId, machineBindingId: draft.machineBindingId,
                                         requested: draft, applied: draft, state: .applied))
        XCTAssertTrue(conflicts())
        XCTAssertTrue(AgentWorkspaceRows(editions: [try row(4)]).legacyDrafts(owner: owner).isEmpty)
    }

    func testAccessExpansionPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["expands_access"]?.values)
        XCTAssertEqual(cases.count, 9)
        for v in cases {
            XCTAssertEqual(try portable(v["next"]!).expandsAccess(from: portable(v["applied"]!)), v["expands"]?.flag, v["name"]?.text ?? "")
        }
    }

    func testRecognisesOnlyTheOwnerAndGrantsTheOwnerIssued() {
        func grant(_ g: String, by: String, write: Bool = true) -> AgentGrant {
            AgentGrant(meta: AgentRowMeta(id: UUID().uuidString.lowercased(), ownerId: by, creatorActorId: by, createdAt: "t"),
                       granteeId: g, canRead: true, canWrite: write)
        }
        let (o, r, v, x, w) = (Self.id(1), Self.id(2), Self.id(3), Self.id(4), Self.id(5))
        let grants = [grant(r, by: o), grant(v, by: o, write: false), grant(x, by: w)]
        let delegates = AgentDefinitions.ownerDelegates(grants, ownerActorId: o, members: [o, r, v, x, w])
        XCTAssertEqual(delegates, [r])
        XCTAssertTrue(AgentDefinitions.ownerDelegates(grants, ownerActorId: o, members: nil).isEmpty, "no member set: nobody (fail closed)")
        XCTAssertTrue(AgentDefinitions.ownerDelegates(grants, ownerActorId: o, members: [o]).isEmpty, "a grantee who left is no delegate")
        XCTAssertEqual(AgentDefinitions.ownerDelegates(grants, ownerActorId: o, members: [o, r]), [r])
        XCTAssertEqual(AgentDefinitions.authorAuthority(o, ownerActorId: o, delegates: delegates), .owner)
        XCTAssertEqual(AgentDefinitions.authorAuthority(r.uppercased(), ownerActorId: o, delegates: delegates), .delegate)
        for other in [v, x, Self.id(9)] { XCTAssertNil(AgentDefinitions.authorAuthority(other, ownerActorId: o, delegates: delegates)) }
        let row = CoreJSON.object(["id": .string(Self.id(8)), "grantee_id": .string(r), "can_read": .bool(true), "can_write": .bool(true),
                                   "created_by_actor_id": .string(o), "created_at": .string("t"), "deleted_at": .string("2026-12-20T00:00:00Z")])
        XCTAssertThrowsError(try AgentGrant(row: row), "a tombstoned grant never counts")
    }

    func testFollowsAuthoritativeBasesInTheOwnerScopeOnly() throws {
        let root = try row(1)
        let a = try row(2, edit(2, base: 1) { $0.model = "a" })
        let moved = try row(3, edit(3, base: 2) { $0.binding = Self.id(9) })
        let foreign = try row(4, edit(3, base: 2), ownerId: Self.id(8))
        let result = walk([moved, a, root, foreign])
        XCTAssertEqual(result.edition, a)
        XCTAssertEqual(result.root, root)
        XCTAssertEqual(result.ignored, [Self.id(3)])
        XCTAssertNil(walk([a]).edition)
        XCTAssertEqual(walk([root, a, try row(3, edit(3, base: 1))]).edition, a, "a stale number is ignored")
        XCTAssertEqual(walk([root, try row(4, Over(kind: .edit))]).edition, root, "an orphan edit is no root")
    }

    func testLetsNothingReserveARevisionIncludingTheMaximumInteger() throws {
        let root = try row(1)
        let squat = try [Int64(2), 3, 2147483647].enumerated().map { i, n in
            try row(5 + i, edit(n, base: 1) { $0.internet = .always }, by: delegate)
        }
        let ownerEdit = try row(9, edit(2, base: 1) { $0.name = "Owner" })
        let result = walk([root] + squat + [ownerEdit])
        XCTAssertEqual(result.edition, ownerEdit, "the delegate's earlier revision 2 loses to the owner's later sibling")
        XCTAssertEqual(Set(result.ignored), [Self.id(6), Self.id(7)], "wrong numbers, including max-int, reserve nothing")
        XCTAssertEqual(result.conflicts, [.init(id: Self.id(5), baseEditionId: Self.id(1), winnerId: Self.id(9))],
                       "the authorised stale sibling is surfaced as superseded")
        XCTAssertEqual(result.next.baseEditionId, Self.id(9))
        XCTAssertEqual(result.next.revisionNo, 3)
        let next = try row(8, edit(3, base: 9))
        XCTAssertEqual(walk([root] + squat + [ownerEdit, next], "", revoked).edition, next)
    }

    func testKeepsTheAppliedRevisionAfterRevocationAndRejectsPendingEdits() throws {
        let root = try row(1)
        let appliedEdit = try row(2, edit(2, base: 1) { $0.model = "m" }, by: delegate)
        let pending = try row(3, edit(3, base: 2) { $0.model = "p" }, by: delegate)
        var result = walk([root, appliedEdit, pending], Self.id(2), revoked)
        XCTAssertEqual(result.edition, appliedEdit)
        XCTAssertEqual(result.baseline, appliedEdit)
        XCTAssertEqual(result.rejected, [Self.id(3)])
        result = walk([root, appliedEdit, pending], "", revoked)
        XCTAssertEqual(result.edition, root)
        XCTAssertEqual(result.rejected, [Self.id(2)])
        let ownerEdit = try row(4, edit(3, base: 2) { $0.model = "o" })
        XCTAssertEqual(walk([root, appliedEdit, pending, ownerEdit], Self.id(2), revoked).edition, ownerEdit)
        let sibling = try row(5, edit(2, base: 1))
        XCTAssertEqual(walk([root, appliedEdit, sibling], Self.id(2), revoked).path, [Self.id(1), Self.id(2)], "nothing rolls back")
    }

    func testMeasuresDelegatedWideningFromTheLastOwnerAuthorisedSettings() throws {
        let root = try row(1)
        let widen = try row(2, edit(2, base: 1) { $0.internet = .always }, by: delegate)
        var result = walk([root, widen], Self.id(1))
        XCTAssertEqual(result.baseline, root)
        XCTAssertEqual(AgentDefinitions.admission(result.edition!, authority: .delegate, offeredBindings: [], knownLocalAgent: false,
                                                  baseline: result.baseline), "owner_approval_required")
        let narrow = try row(3, edit(3, base: 2) { $0.model = "x" }, by: delegate)
        result = walk([root, widen, narrow], Self.id(1))
        XCTAssertNil(AgentDefinitions.admission(result.edition!, authority: .delegate, offeredBindings: [], knownLocalAgent: false,
                                                baseline: result.baseline))
        let ownerOk = try row(4, edit(3, base: 2) { $0.internet = .always })
        let keep = try row(5, edit(4, base: 4) { $0.internet = .always; $0.model = "y" }, by: delegate)
        result = walk([root, widen, ownerOk, keep], Self.id(1))
        XCTAssertEqual(result.edition, keep)
        XCTAssertEqual(result.baseline, ownerOk)
        XCTAssertNil(AgentDefinitions.admission(keep, authority: .delegate, offeredBindings: [], knownLocalAgent: false, baseline: ownerOk))
    }

    func testAdoptsExistingAgentsAndPromotesBackupsWithoutASecondCreate() throws {
        let adopt = try row(1, Over(kind: .adopt))
        let editAfter = try row(2, edit(2, base: 1))
        let late = try row(3, Over(kind: .create, revision: 3, base: Self.id(2)))
        var result = walk([adopt, editAfter, late])
        XCTAssertEqual(result.edition, editAfter)
        XCTAssertEqual(result.root, adopt)
        XCTAssertEqual(result.ignored, [Self.id(3)])
        XCTAssertEqual(walk([try row(4, Over(kind: .adopt), by: delegate)]).rejected, [Self.id(4)])
        let backup = try row(1, Over(kind: .backup))
        let refresh = try row(2, Over(kind: .backup, revision: 2, base: Self.id(1)))
        XCTAssertNil(walk([backup, refresh]).edition)
        let promote = try row(3, Over(kind: .promote, revision: 3, base: Self.id(2)))
        let after = try row(4, edit(4, base: 3))
        let backupAfter = try row(5, Over(kind: .backup, revision: 5, base: Self.id(4)))
        result = walk([backup, refresh, promote, after, backupAfter])
        XCTAssertEqual(result.edition, after)
        XCTAssertEqual(result.root, promote)
        XCTAssertEqual(result.ignored, [Self.id(5)])
        let fresh = try row(6, Over(kind: .promote))
        XCTAssertEqual(walk([backup, refresh, fresh]).edition, fresh)
    }

    func testAdmitsEachKindOnlyWithTheAuthorityItNeeds() throws {
        let offered: Set<String> = [Self.id(3)]
        let baseline = try row(1)
        func check(_ o: Over, _ who: AgentAuthority?, known: Bool = false, noBaseline: Bool = false) throws -> String? {
            AgentDefinitions.admission(try row(2, o), authority: who, offeredBindings: offered, knownLocalAgent: known,
                                       baseline: noBaseline ? nil : baseline)
        }
        XCTAssertEqual(try check(Over(), nil), "unauthorised")
        XCTAssertNil(try check(Over(), .delegate))
        XCTAssertEqual(try check(Over(binding: Self.id(9)), .delegate), "binding_not_offered")
        XCTAssertNil(try check(Over(binding: Self.id(9)), .owner))
        XCTAssertEqual(try check(Over(kind: .adopt), .delegate, known: true), "owner_required")
        XCTAssertEqual(try check(Over(kind: .adopt), .owner), "unknown_local_agent")
        XCTAssertNil(try check(Over(kind: .adopt), .owner, known: true))
        XCTAssertEqual(try check(Over(kind: .promote), .delegate), "owner_required")
        XCTAssertEqual(try check(Over(kind: .backup), .owner), "not_applicable")
        XCTAssertEqual(try check(Over(kind: .edit, internet: .always), .delegate), "owner_approval_required")
        XCTAssertEqual(try check(Over(kind: .edit, folders: [("/agents/researcher", .readWrite), ("/new", .readOnly)]), .delegate),
                       "owner_approval_required")
        XCTAssertNil(try check(Over(kind: .edit, folders: [("/agents/researcher", .readOnly)]), .delegate))
        XCTAssertEqual(try check(Over(kind: .edit, instructors: [Self.npubA, Self.npubB]), .delegate), "owner_approval_required")
        XCTAssertEqual(try check(Over(kind: .edit), .delegate, noBaseline: true), "owner_approval_required")
        XCTAssertNil(try check(Over(kind: .edit, internet: .always), .owner))
        XCTAssertNil(try check(Over(kind: .edit, model: "other", folders: []), .delegate))
    }

    func testUsesOnlyReportedModelsAndNeverFallsBack() throws {
        let v = try XCTUnwrap(Self.vectors["model_usable"])
        let ids = try XCTUnwrap(v["model_ids"]?.values?.compactMap(\.text))
        for c in try XCTUnwrap(v["cases"]?.values) {
            let harness = try XCTUnwrap(AgentHarness(rawValue: c["harness"]!.text!))
            XCTAssertEqual(AgentDefinitions.modelUsable(ids, harness: harness, modelId: c["model_id"]!.text!), c["usable"]?.flag, "\(c)")
        }
        let choices = try XCTUnwrap(v["choices"]?.fields)
        XCTAssertEqual(choices.count, 4)
        for (name, expected) in choices {
            let got = AgentDefinitions.modelChoices(ids, harness: AgentHarness(rawValue: name)!)
            XCTAssertEqual(got.map(\.modelId), expected.values!.map { $0["model_id"]!.text! }, name)
            XCTAssertEqual(got.map(\.label), expected.values!.map { $0["label"]!.text! }, name)
        }
    }

    func offerRow(_ n: Int, ownerId: String? = nil, offered: Bool = true, payloadBinding: String = id(3)) -> CoreJSON {
        let who = ownerId ?? owner
        return .object([
            "id": .string(Self.id(n)), "owner_id": .string(who), "binding_id": .string(Self.id(3)), "created_by_actor_id": .string(who),
            "created_at": .string("2026-12-20T00:00:0\(n)Z"), "deleted_at": .null,
            "payload": .object(["schema": .string(AgentDefinitions.machineSchema), "binding_id": .string(payloadBinding), "label": .string("Mini"),
                                "offered": .bool(offered), "model_ids": .array([.string("claude_code")]), "models_reported_at": .string("")])])
    }

    func status(_ n: Int, ownerId: String? = nil) throws -> AgentStatus {
        let who = ownerId ?? owner
        let payload = AgentStatus(agentId: Self.id(1), machineBindingId: Self.id(3), requested: try row(1), applied: nil,
                                  state: .awaitingLocalApproval).payload
        return try AgentStatus(row: .object([
            "id": .string(Self.id(n)), "owner_id": .string(who), "agent_id": .string(Self.id(1)), "created_by_actor_id": .string(who),
            "created_at": .string("2026-12-20T00:00:0\(n)Z"), "payload": payload]))
    }

    func testShowsOnlyOwnerOffersAndOwnerStatus() throws {
        let offer = { (r: CoreJSON) in try AgentMachineOffer(row: r) }
        XCTAssertEqual(AgentDefinitions.offeredBindings([try offer(offerRow(1))], ownerActorId: owner), [Self.id(3)])
        XCTAssertEqual(AgentDefinitions.offeredBindings([try offer(offerRow(1)), try offer(offerRow(2, offered: false))], ownerActorId: owner), [])
        XCTAssertEqual(AgentDefinitions.offeredBindings([try offer(offerRow(1, ownerId: Self.id(8)))], ownerActorId: owner), [])
        XCTAssertThrowsError(try offer(offerRow(1, payloadBinding: Self.id(4))), "payload binding must equal the column")
        let real = try status(1)
        XCTAssertEqual(AgentDefinitions.currentStatus([real, try status(2, ownerId: Self.id(8))], ownerActorId: owner, agentId: Self.id(1)), real)
        XCTAssertEqual(AgentDefinitions.currentStatus([real, try status(3)], ownerActorId: owner, agentId: Self.id(1))?.meta?.id, Self.id(3))
    }

    func testAllowsStorage7OnlyOnceEveryLiveMachineRunsAHostThatAcceptsIt() throws {
        let cases = try XCTUnwrap(Self.vectors["activation_ready"]?.values)
        XCTAssertEqual(cases.count, 3)
        for v in cases {
            let devices = v["devices"]!.values!.map { (revoked: $0["revoked"]!.flag!, modelsReportedAt: $0["models_reported_at"]?.text) }
            XCTAssertEqual(AgentDefinitions.activationReady(devices), v["ready"]?.flag, v["name"]?.text ?? "")
        }
    }

    func testEditionRowRoundTripIsClosedAndBindsTheAgentColumn() throws {
        let e = try row(1)
        var fields = e.rowFields.fields!
        fields["created_by_actor_id"] = .string(owner)
        fields["created_at"] = .string("2026-12-20T00:00:01Z")
        XCTAssertEqual(try AgentEdition(row: .object(fields)), e)
        var other = fields
        other["agent_id"] = .string(Self.id(9))
        XCTAssertThrowsError(try AgentEdition(row: .object(other)), "payload agent_id must equal the column")
        var extra = fields["payload"]!.fields!
        extra["purpose"] = .string("secret")
        other = fields
        other["payload"] = .object(extra)
        XCTAssertThrowsError(try AgentEdition(row: .object(other)), "closed payload")
        other = fields
        other["deleted_at"] = .string("2026-12-20T00:00:00Z")
        XCTAssertThrowsError(try AgentEdition(row: .object(other)), "tombstoned")
    }

    // MARK: - Shared vectors (sol 5abfb86 `vectors.json`, SHA-256 5a1c7a5d…): every key is mandatory

    func testFixtureIsTheFrozenSharedVectorFile() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AgentDefinitions/agents-r3-vectors.json")
        XCTAssertEqual(SHA256Hex.of(try Data(contentsOf: url)), "5a1c7a5d64e2b13187270d8fbe6a5d7934df3dc8dfe95df210bdb78db413b74a")
        for key in ["expands_access", "access_rules", "selection", "status_selection", "delegates", "consent_dedup", "model_usable",
                    "consent_event", "activation_ready"] {
            XCTAssertNotNil(Self.vectors[key], key)
        }
    }

    /// A vector edition row as NStack returns it: the `agent_id` column always equals the payload's.
    static func editionRow(_ v: CoreJSON) -> CoreJSON {
        var f = v.fields!
        if f["agent_id"] == nil { f["agent_id"] = v["payload"]?["agent_id"] }
        return .object(f)
    }

    func testSelectsTheValidChainPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["selection"]?.values)
        XCTAssertEqual(cases.count, 14)
        for v in cases {
            let name = v["name"]?.text ?? ""
            let owner = v["owner_id"]!.text!, delegates = Set(v["delegates"]!.values!.map { $0.text! })
            // Rows failing the closed schema or settings checks are dropped before selection (settingsProblem).
            let editions = v["editions"]!.values!.compactMap { try? AgentEdition(row: Self.editionRow($0)) }
            let r = AgentDefinitions.requestedEdition(editions, ownerActorId: owner, agentId: v["agent_id"]!.text!,
                                                      authority: { AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: owner, delegates: delegates) },
                                                      appliedEditionId: v["applied_edition_id"]!.text!)
            let e = v["expected"]!
            XCTAssertEqual(r.edition?.id ?? "", e["edition"]!.text!, name)
            XCTAssertEqual(r.path, e["path"]!.values!.map { $0.text! }, name)
            XCTAssertEqual(r.rejected, e["rejected"]!.values!.map { $0.text! }, name)
            XCTAssertEqual(r.ignored, e["ignored"]!.values!.map { $0.text! }, name)
            XCTAssertEqual(r.conflicts, e["conflicts"]!.values!.map {
                AgentRequested.Conflict(id: $0["id"]!.text!, baseEditionId: $0["base_edition_id"]!.text!, winnerId: $0["winner_id"]!.text!)
            }, name)
            XCTAssertEqual(r.baseline?.id ?? "", e["baseline"]!.text!, name)
            XCTAssertEqual(r.next.baseEditionId, e["next"]!["base_edition_id"]!.text!, name)
            XCTAssertEqual(r.next.revisionNo, e["next"]!["revision_no"]!.number.map { Int64($0) }, name)
        }
    }

    func testShowsOnlyTheNewestOwnerStatusPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["status_selection"]?.values)
        XCTAssertEqual(cases.count, 2)
        for v in cases {
            let rows = v["rows"]!.values!.compactMap { try? AgentStatus(row: $0) }
            let found = AgentDefinitions.currentStatus(rows, ownerActorId: v["owner_id"]!.text!, agentId: v["agent_id"]!.text!)
            XCTAssertEqual(found?.meta?.id ?? "", v["expected"]?.text ?? "", v["name"]?.text ?? "")
        }
    }

    func testAccessRulesPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["access_rules"]?.values)
        XCTAssertEqual(cases.count, 15)
        for v in cases {
            let name = v["name"]?.text ?? ""
            if v["expected"]?.text == "invalid" {
                // settingsProblem: such an edition is never built, so it can never be measured or applied.
                XCTAssertThrowsError(try portable(v["next"]!), name)
            } else {
                XCTAssertEqual(try portable(v["next"]!).expandsAccess(from: portable(v["applied"]!)), v["expected"]?.flag, name)
            }
        }
    }

    func testDelegatesAreLiveOwnerGrantsToCurrentMembersPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["delegates"]?.values)
        XCTAssertEqual(cases.count, 7)
        for v in cases {
            let grants = v["grants"]!.values!.compactMap { g -> AgentGrant? in
                var f = g.fields!
                if f["created_at"] == nil { f["created_at"] = .string("2026-12-20T00:00:00Z") }
                return try? AgentGrant(row: .object(f))
            }
            let members = v["members"].flatMap { $0 == .null ? nil : Set($0.values!.map { $0.text! }) }
            let found = AgentDefinitions.ownerDelegates(grants, ownerActorId: v["owner_id"]!.text!, members: members)
            if v["expected"]?.text == "error" {
                // sol throws; Swift fails closed the same way: without a member set nobody is a delegate.
                XCTAssertNil(members)
                XCTAssertEqual(found, [], v["name"]?.text ?? "")
            } else {
                XCTAssertEqual(found, Set(v["expected"]!.values!.map { $0.text! }), v["name"]?.text ?? "")
            }
        }
    }

    func testDeduplicatesConsentsByAuthorAndExactPinsPerTheSharedVectors() throws {
        let cases = try XCTUnwrap(Self.vectors["consent_dedup"]?.values)
        XCTAssertEqual(cases.count, 10)
        typealias Item = (meta: AgentRowMeta, pins: RoutineTriggerConsent.Pins)
        for v in cases {
            let items: [Item] = try v["consents"]!.values!.map { c in
                (AgentRowMeta(id: c["id"]!.text!, ownerId: c["owner_id"]!.text!, creatorActorId: c["created_by_actor_id"]!.text!,
                              createdAt: c["created_at"]!.text!),
                 try RoutineTriggerConsent.Pins(channelId: c["channel_id"]!.text!, routineId: c["routine_id"]!.text!,
                                                versionId: c["version_id"]!.text!, decisionId: c["decision_id"]!.text!,
                                                bindingId: c["binding_id"]!.text!, payloadSha256: c["payload_sha256"]!.text!))
            }
            let kept = RoutineTriggerConsent.dedupe(items, meta: \.meta, pins: \.pins).map(\.meta.id)
            XCTAssertEqual(Set(kept), Set(v["expected"]!.values!.map { $0.text! }), v["name"]?.text ?? "")
            XCTAssertEqual(kept.count, v["expected"]!.values!.count, v["name"]?.text ?? "")
        }
    }

    /// A delegate's device can't read peer grants: it follows the requested edition the owner session reported (Android
    /// parity), never rejects authors it can't place, and keeps the applied edition and baseline distinct.
    func testADeviceThatCantReadGrantsFollowsTheOwnerReportedRequestedEdition() throws {
        let peer = Self.id(4)
        let root = try row(1)
        let peerEdit = try row(2, edit(2, base: 1) { $0.name = "Peer" }, by: peer)
        let mine: (AgentEdition) -> AgentAuthority? = { AgentDefinitions.authorAuthority($0.meta.creatorActorId, ownerActorId: self.owner, delegates: [self.delegate]) }
        let exact = AgentDefinitions.requestedEdition([root, peerEdit], ownerActorId: owner, agentId: Self.id(1), authority: mine,
                                                      appliedEditionId: root.id)
        XCTAssertEqual(exact.rejected, [peerEdit.id], "with exact rules an unknown author is rejected")
        let reported = AgentDefinitions.requestedEdition([root, peerEdit], ownerActorId: owner, agentId: Self.id(1), authority: mine,
                                                         appliedEditionId: root.id, reportedEditionId: peerEdit.id)
        XCTAssertEqual(reported.edition?.id, peerEdit.id)
        XCTAssertEqual(reported.rejected, [])
        XCTAssertEqual(reported.baseline?.id, root.id, "an unapplied peer edit is never the reference for widening")
        XCTAssertEqual(reported.next.baseEditionId, peerEdit.id)
        XCTAssertEqual(reported.next.revisionNo, 3)
        // Unreported peer edits are left unjudged: ignored, not rejected.
        let later = try row(3, edit(3, base: 2) { $0.name = "Later" }, by: peer)
        let blind = AgentDefinitions.requestedEdition([root, peerEdit, later], ownerActorId: owner, agentId: Self.id(1), authority: mine,
                                                      appliedEditionId: root.id, reportedEditionId: peerEdit.id)
        XCTAssertEqual(blind.edition?.id, peerEdit.id)
        XCTAssertEqual(blind.rejected, [])
        XCTAssertEqual(blind.ignored, [later.id])
        // The owner-reported path never outranks the applied path.
        let sibling = try row(4, edit(2, base: 1) { $0.name = "Applied sibling" })
        let applied = AgentDefinitions.requestedEdition([root, peerEdit, sibling], ownerActorId: owner, agentId: Self.id(1), authority: mine,
                                                        appliedEditionId: sibling.id, reportedEditionId: peerEdit.id)
        XCTAssertEqual(applied.edition?.id, sibling.id)
    }
}
