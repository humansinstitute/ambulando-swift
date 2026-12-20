import XCTest
@testable import AmbulandoCore

final class AgentDefinitionsTests: XCTestCase {
    let workspace = "2e5caefd-dd65-45d2-b747-ee874e8e5fc9"
    let other = "0617d526-88dc-4dc2-9876-08349ab60eca"
    let owner = "11111111-1111-4111-8111-111111111111"
    let rick = "22222222-2222-4222-8222-222222222222"
    let stranger = "33333333-3333-4333-8333-333333333333"
    let machine = "44444444-4444-4444-8444-444444444444"
    let otherMachine = "55555555-5555-4555-8555-555555555555"
    let agent = "66666666-6666-4666-8666-666666666666"
    let pete = "npub1jss47s4fvv6usl7tn6yp5zamv2u60923ncgfea0e6thkza5p7c3q0afmzy"
    let rickNpub = "npub1llwrq3rtah3rg3r2dyfyht55ek7aa0ey7z47ujju407pzfp38shqa7zcvr"

    func settings(model: String = "claude_code:default", harness: AgentHarness = .claudeCode, internet: AgentInternetMode = .off,
                  folders: [AgentFolder] = [], instructors: [String] = []) throws -> AgentPortableSettings {
        try AgentPortableSettings(name: "Analyst", harness: harness, modelId: model, instructors: instructors, internet: internet, folders: folders)
    }

    func edition(_ revision: Int64, kind: AgentEdition.Kind = .edit, by creator: String? = nil, home: String? = nil,
                 binding: String? = nil, settings s: AgentPortableSettings? = nil, base: String? = nil,
                 template: String = AgentDefinitions.templateVersion) throws -> AgentEdition {
        try AgentEdition(id: String(format: "%08x-0000-4000-8000-%012x", revision, revision + (kind == .create ? 0 : 1000)),
                         agentId: agent, revisionNo: revision, kind: kind,
                         baseEditionId: kind == .create ? nil : (base ?? (kind == .edit ? "00000001-0000-4000-8000-000000000001" : nil)),
                         homeWorkspaceId: home ?? workspace, machineBindingId: binding ?? machine,
                         settings: s ?? settings(), templateVersion: template, creatorActorId: creator ?? owner)
    }

    func delegation(_ grantee: String, by creator: String) throws -> AgentDelegation {
        try AgentDelegation(row: .object(["id": .string(UUID().uuidString.lowercased()), "grantee_id": .string(grantee),
                                          "created_by_actor_id": .string(creator)]))
    }

    func view(_ editions: [AgentEdition], delegations: [AgentDelegation] = [], statuses: [AgentStatus] = [], in ws: String? = nil) -> AgentDefinitionView {
        AgentDefinitions.resolve(editions: editions, delegations: delegations, statuses: statuses, ownerActorId: owner, workspaceId: ws ?? workspace)[0]
    }

    // MARK: Wire

    func testEditionRowRoundTripsAndRejectsUnknownOrMissingKeys() throws {
        let original = try edition(1, kind: .create, settings: settings(
            internet: .hours24, folders: [AgentFolder(path: "/Users/pete/Research", mode: .readOnly)], instructors: [rickNpub]))
        var row = original.rowFields.fields!
        row["created_by_actor_id"] = .string(owner)
        row["container_id"] = .string(other)
        XCTAssertEqual(Set(original.rowFields.fields!.keys), ["id", "payload"])
        XCTAssertEqual(original.payload["base_edition_id"], .string(""))
        let parsed = try AgentEdition(row: .object(row))
        XCTAssertEqual(parsed.payload, original.payload)
        XCTAssertEqual(parsed.settings, original.settings)
        XCTAssertEqual(parsed.channelId, other)

        for mutate in [
            { (p: inout [String: CoreJSON]) in p["purpose"] = .string("never on the wire") },
            { (p: inout [String: CoreJSON]) in p.removeValue(forKey: "template") },
            { (p: inout [String: CoreJSON]) in p["revision_no"] = .integer(2) },
            { (p: inout [String: CoreJSON]) in p["base_edition_id"] = .null },
            { (p: inout [String: CoreJSON]) in p["harness"] = .string("claude_code@2.1") },
            { (p: inout [String: CoreJSON]) in p["model_id"] = .string(" spaced") },
            { (p: inout [String: CoreJSON]) in p["folders"] = .array([.object(["path": .string("/a/../b"), "mode": .string("read_only")])]) },
            { (p: inout [String: CoreJSON]) in p["instructors"] = .array([.string(self.pete), .string(self.pete)]) },
        ] {
            var payload = original.payload.fields!
            mutate(&payload)
            var bad = row
            bad["payload"] = .object(payload)
            XCTAssertThrowsError(try AgentEdition(row: .object(bad)))
        }
        var tomb = row
        tomb["deleted_at"] = .string("2026-12-20T00:00:00Z")
        XCTAssertThrowsError(try AgentEdition(row: .object(tomb)))
        XCTAssertThrowsError(try edition(2, kind: .create), "create is revision 1 only")
    }

    func testStatusRowRoundTripsAndValidates() throws {
        let status = try AgentStatus(agentId: agent, machineBindingId: machine, requestedEditionId: agent, requestedRevisionNo: 3,
                                     appliedEditionId: nil, appliedRevisionNo: nil, state: .blocked, reason: "model_unavailable", agentNpub: rickNpub)
        var row = status.rowFields(id: UUID().uuidString.lowercased()).fields!
        row["created_by_actor_id"] = .string(owner)
        XCTAssertEqual(row["payload"]?["applied_edition_id"], .string(""), "the wire has no nulls")
        XCTAssertEqual(row["payload"]?["applied_revision_no"], .integer(0))
        let parsed = try AgentStatus(row: .object(row))
        XCTAssertTrue(parsed.sameOutcome(status))
        XCTAssertNil(parsed.appliedEditionId)
        XCTAssertEqual(parsed.creatorActorId, owner)
        XCTAssertThrowsError(try AgentStatus(agentId: agent, machineBindingId: machine, requestedEditionId: agent, requestedRevisionNo: 1,
                                             appliedEditionId: agent, appliedRevisionNo: nil, state: .applied, reason: "", agentNpub: nil))
    }

    // MARK: Authority

    func testOnlyOwnerOrOwnerGrantedDelegateEditionsBecomeRequested() throws {
        let create = try edition(1, kind: .create)
        let byRick = try edition(2, by: rick)
        let byStranger = try edition(3, by: stranger)
        // Without a delegation Rick's and the stranger's editions are ignored, so they can occupy numbers but not take effect.
        var v = view([create, byRick, byStranger])
        XCTAssertEqual(v.requested?.id, create.id)
        XCTAssertEqual(v.ignored.count, 2)
        XCTAssertEqual(v.nextRevisionNo, 4, "the next save skips squatted numbers")

        // A delegation counts only when the owner created it; a self-granted or third-party grant is ignored.
        v = view([create, byRick, byStranger], delegations: [try delegation(rick, by: stranger), try delegation(stranger, by: stranger)])
        XCTAssertEqual(v.requested?.id, create.id)
        v = view([create, byRick, byStranger], delegations: [try delegation(rick, by: owner)])
        XCTAssertEqual(v.requested?.id, byRick.id)
        XCTAssertEqual(v.requestedAuthority, .delegate)

        // An unauthorised create means the definition does not exist, whatever authorised edits follow.
        v = view([try edition(1, kind: .create, by: stranger), try edition(2)])
        XCTAssertNil(v.anchor)
        XCTAssertNil(v.requested)
    }

    func testStatusFromAnyoneButOwnerIsDiscardedAndNewestWins() throws {
        func status(_ state: AgentStatus.State, by creator: String, at time: String) throws -> AgentStatus {
            var s = try AgentStatus(agentId: agent, machineBindingId: machine, requestedEditionId: agent, requestedRevisionNo: 1,
                                    appliedEditionId: state == .applied ? agent : nil, appliedRevisionNo: state == .applied ? 1 : nil,
                                    state: state, reason: "", agentNpub: nil)
            s.creatorActorId = creator
            s.createdAt = time
            return s
        }
        let v = view([try edition(1, kind: .create)], statuses: [
            try status(.blocked, by: owner, at: "2026-12-20T01:00:00Z"),
            try status(.applied, by: owner, at: "2026-12-20T02:00:00Z"),
            try status(.rejected, by: stranger, at: "2026-12-20T03:00:00Z"),
        ])
        XCTAssertEqual(v.status?.state, .applied)
    }

    // MARK: Machine steps

    func local(_ current: AgentPortableSettings? = nil, home: String? = nil, applied: AgentEdition? = nil) throws -> AgentLocalState {
        AgentLocalState(homeWorkspaceId: home ?? workspace, current: try current ?? settings(), appliedEditionId: applied?.id,
                        appliedRevisionNo: applied?.revisionNo, agentNpub: rickNpub)
    }

    func step(_ v: AgentDefinitionView, local l: AgentLocalState?, models: Set<String> = ["claude_code:default", "gpt-oss-120b"],
              harnesses: Set<AgentHarness> = [.claudeCode, .pi], machine m: String? = nil, ws: String? = nil) -> AgentMachineStep {
        AgentDefinitions.nextStep(v, machineBindingId: m ?? machine, workspaceId: ws ?? workspace, local: l,
                                  usableModels: models, availableHarnesses: harnesses)
    }

    func testCreateNeedsLocalApprovalOnlyOnTheTargetMachine() throws {
        let create = try edition(1, kind: .create)
        XCTAssertEqual(step(view([create]), local: nil), .awaitLocalApproval(create))
        XCTAssertEqual(step(view([create]), local: nil, machine: otherMachine), .none)
        XCTAssertEqual(step(view([create]), local: try local(applied: create)), .none, "provisioned and applied")
        let future = try edition(1, kind: .create, template: "2")
        XCTAssertEqual(step(view([future]), local: nil), .block(future, reason: "template_unsupported"))
    }

    func testExplicitModelOrHarnessIsNeverSubstituted() throws {
        let create = try edition(1, kind: .create)
        let explicitCLI = try edition(2, settings: settings(model: "claude-opus-5-5"))
        XCTAssertEqual(step(view([create, explicitCLI]), local: try local(applied: create)), .block(explicitCLI, reason: "model_unavailable"))
        let pi = try edition(2, settings: settings(model: "gpt-oss-120b", harness: .pi))
        XCTAssertEqual(step(view([create, pi]), local: try local(applied: create)), .apply(pi))
        XCTAssertEqual(step(view([create, pi]), local: try local(applied: create), models: ["claude_code:default"]),
                       .block(pi, reason: "model_unavailable"))
        let codex = try edition(2, settings: settings(model: "codex:default", harness: .codex))
        XCTAssertEqual(step(view([create, codex]), local: try local(applied: create), models: ["codex:default"]),
                       .block(codex, reason: "harness_unavailable"), "no runner is installed to satisfy it")
        // Unchanged harness and model stay valid even if the machine's list later shrinks.
        let rename = try edition(2, settings: AgentPortableSettings(name: "Renamed", harness: .claudeCode, modelId: "claude_code:default",
                                                                     instructors: [], internet: .off, folders: []))
        XCTAssertEqual(step(view([create, rename]), local: try local(applied: create), models: []), .apply(rename))
    }

    func testDelegateCannotWidenFilesystemInternetOrInstructors() throws {
        let create = try edition(1, kind: .create)
        let delegations = [try delegation(rick, by: owner)]
        let current = try settings(internet: .hours24, folders: [AgentFolder(path: "/Users/pete/Docs", mode: .readWrite)], instructors: [pete])
        for (wider, why) in [
            (try settings(internet: .always, folders: current.folders, instructors: [pete]), "internet"),
            (try settings(internet: .hours24, folders: [AgentFolder(path: "/Users/pete", mode: .readOnly)], instructors: [pete]), "parent folder"),
            (try settings(internet: .hours24, folders: [AgentFolder(path: "/Users/pete/Docs2", mode: .readOnly)], instructors: [pete]), "prefix sibling"),
            (try settings(internet: .hours24, folders: current.folders, instructors: [pete, rickNpub]), "instructor"),
        ] {
            let e = try edition(2, by: rick, settings: wider)
            XCTAssertEqual(step(view([create, e], delegations: delegations), local: try local(current, applied: create)),
                           .block(e, reason: "owner_approval_required"), why)
            let byOwner = try edition(2, settings: wider)
            XCTAssertEqual(step(view([create, byOwner]), local: try local(current, applied: create)), .apply(byOwner), why)
        }
        let narrower = try edition(2, by: rick, settings: settings(internet: .off,
            folders: [AgentFolder(path: "/Users/pete/Docs/Sub", mode: .readOnly)], instructors: []))
        XCTAssertEqual(step(view([create, narrower], delegations: delegations), local: try local(current, applied: create)), .apply(narrower))
        // A delegated create may draft only the template baseline: any extra access needs the owner.
        let delegatedCreate = try edition(1, kind: .create, by: rick, settings: settings(internet: .hours24))
        XCTAssertEqual(step(view([delegatedCreate], delegations: delegations), local: nil),
                       .block(delegatedCreate, reason: "owner_approval_required"))
        let plainDelegatedCreate = try edition(1, kind: .create, by: rick)
        XCTAssertEqual(step(view([plainDelegatedCreate], delegations: delegations), local: nil), .awaitLocalApproval(plainDelegatedCreate))
    }

    func testBindingIsPermanentAndOtherHomesCannotPush() throws {
        let create = try edition(1, kind: .create)
        let moved = try edition(2, binding: otherMachine)
        XCTAssertEqual(step(view([create, moved]), local: try local(applied: create)), .block(moved, reason: "binding_changed"))
        let edit = try edition(2)
        XCTAssertEqual(step(view([create, edit]), local: try local(home: other, applied: create)), .none,
                       "after promotion elsewhere this workspace no longer changes the agent")
    }

    // MARK: Phase 4

    func testBackupIsPassiveAndPromotionIsOwnerOnly() throws {
        // In the second workspace: a backup of the home definition, then the owner's promotion.
        let backup = try edition(1, kind: .backup, home: workspace, binding: otherMachine)
        var v = view([backup], in: other)
        XCTAssertEqual(v.backup?.id, backup.id)
        XCTAssertNil(v.requested)
        XCTAssertEqual(step(v, local: try local(), machine: otherMachine, ws: other), .none, "a backup never pushes")

        let rickPromote = try edition(2, kind: .promote, by: rick, home: other, binding: otherMachine)
        v = view([backup, rickPromote], delegations: [try delegation(rick, by: owner)], in: other)
        XCTAssertNil(v.requested, "delegates cannot promote")

        let promote = try edition(2, kind: .promote, home: other, binding: otherMachine)
        v = view([backup, promote], in: other)
        XCTAssertEqual(v.anchor?.id, promote.id)
        XCTAssertEqual(step(v, local: try local(), machine: otherMachine, ws: other), .promote(promote))
        XCTAssertEqual(step(v, local: nil, machine: otherMachine, ws: other), .block(promote, reason: "agent_not_on_machine"))
        // After promotion the new home can edit.
        let edit = try edition(3, home: other, binding: otherMachine, settings: settings(model: "gpt-oss-120b", harness: .pi))
        v = view([backup, promote, edit], in: other)
        XCTAssertEqual(step(v, local: try local(home: other, applied: promote), machine: otherMachine, ws: other), .apply(edit))
    }

    func testModelReportIsBoundedDeduplicatedAndHasNoInventedIds() {
        let catalogue = (0..<100).map { "model-\($0)" } + ["bad id", "gpt-oss-120b", "gpt-oss-120b", "x:default"]
        let report = AgentDefinitions.modelReport(installed: [.codex, .pi, .claudeCode], catalogue: catalogue)
        XCTAssertEqual(report.count, AgentDefinitions.maxModelIds)
        XCTAssertEqual(Array(report.prefix(2)), ["claude_code:default", "codex:default"])
        XCTAssertFalse(report.contains("bad id"))
        XCTAssertFalse(report.contains("x:default"), "only installed harness defaults are reported")
        XCTAssertEqual(AgentDefinitions.modelReport(installed: [], catalogue: []), [])
    }

    func testDuplicateRevisionNumbersKeepTheFirstAuthorisedEdition() throws {
        let create = try edition(1, kind: .create)
        func at(_ time: String, by creator: String, model: String) throws -> AgentEdition {
            try AgentEdition(id: UUID().uuidString.lowercased(), agentId: agent, revisionNo: 2, kind: .edit, baseEditionId: create.id,
                             homeWorkspaceId: workspace, machineBindingId: machine, settings: settings(model: model, harness: .pi),
                             creatorActorId: creator, createdAt: time)
        }
        let squat = try at("2026-12-20T00:00:00Z", by: stranger, model: "squatted")
        let first = try at("2026-12-20T00:00:01Z", by: owner, model: "gpt-oss-120b")
        let second = try at("2026-12-20T00:00:02Z", by: owner, model: "other")
        let v = view([second, create, squat, first])
        XCTAssertEqual(v.requested?.id, first.id, "a squatting row cannot take the number")
        XCTAssertEqual(Set(v.ignored.map(\.id)), [squat.id, second.id])
        XCTAssertEqual(v.nextRevisionNo, 3)
    }

    func testSharedExpansionVectors() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AgentDefinitions/agents-r3-vectors.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(root["expands_access"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        func parse(_ any: Any?) throws -> AgentPortableSettings {
            let o = try XCTUnwrap(any as? [String: Any])
            let folders = try (o["folders"] as? [[String: String]] ?? []).map {
                try AgentFolder(path: $0["path"]!, mode: AgentFolder.Mode(rawValue: $0["mode"]!)!)
            }
            return try settings(internet: AgentInternetMode(rawValue: o["internet"] as! String)!, folders: folders)
        }
        for c in cases {
            let applied = try parse(c["applied"]), next = try parse(c["next"])
            XCTAssertEqual(!next.widens(from: applied).isEmpty, c["expands"] as? Bool, c["name"] as? String ?? "")
        }
    }
}
