import XCTest
@testable import AmbulandoCore

final class RemoteReviewTests: XCTestCase {
    let owner = UUID().uuidString.lowercased(), chief = UUID().uuidString.lowercased()
    let agent = UUID().uuidString.lowercased()
    func event(_ action: String, after: CoreJSON? = nil, revision: Int64 = 1, by: String? = nil) -> CoreJSON {
        .object(["id": .string(UUID().uuidString.lowercased()), "created_at": .string("now"),
                 "owner_id": .string(owner), "agent_id": .string(agent),
                 "created_by_actor_id": .string(by ?? (action == "propose" ? chief : owner)),
                 "previous_id": after?["id"] ?? .string(""), "revision_no": .integer(revision),
                 "action": .string(action), "reason": .string(""),
                 "spec": action == "propose" ? .object([
                    "name": .string("Scout"), "machine_binding_id": .string(UUID().uuidString.lowercased()),
                    "model_id": .string("example"), "harness": .string("codex"), "internet": .string("off"),
                    "instructors": .array([]), "instructions": .string("Private test instructions"),
                    "working_folder": .string("/example"),
                    "folders": .array([.object(["path": .string("/example"), "mode": .string("read_only")])])
                 ]) : .null])
    }

    func testRemoteCLIDefaultsRequireBareHarness() throws {
        for harness in ["codex", "claude_code"] {
            var row = try XCTUnwrap(event("propose").fields)
            var spec = try XCTUnwrap(row["spec"]?.fields)
            spec["harness"] = .string(harness)
            spec["model_id"] = .string("default")
            row["spec"] = .object(spec)
            let review = try XCTUnwrap(RemoteReview.read([.object(row)], owner: owner).first)
            XCTAssertEqual(review.settings.modelId, "default")
            let settings = review.hostSettings
            XCTAssertTrue(AgentDefinitions.modelUsable([harness], harness: settings.harness, modelId: settings.modelId))
            XCTAssertFalse(AgentDefinitions.modelUsable([harness + "/specific"], harness: settings.harness, modelId: settings.modelId))
        }
    }

    func testAirPeteApprovalPreservesMiniMeProjectAndBriefing() throws {
        let project = "/Users/mini/code/wm/autopilot"
        let briefing = String(repeating: "Review Autopilot. Preserve local edits.\n", count: 180)
        let target = UUID().uuidString.lowercased()
        var fields = try XCTUnwrap(event("propose").fields)
        var spec = try XCTUnwrap(fields["spec"]?.fields)
        spec["machine_binding_id"] = .string(target)
        spec["name"] = .string("Autopilot")
        spec["instructions"] = .string(briefing)
        spec["model_id"] = .string("default")
        spec["working_folder"] = .string(project)
        spec["folders"] = .array([.object(["path": .string(project), "mode": .string("read_write")])])
        fields["spec"] = .object(spec)
        let proposal = CoreJSON.object(fields)
        let approval = event("approve", after: proposal)
        let claim = event("claim", after: approval)
        let result = try XCTUnwrap(RemoteReview.read([claim, approval, proposal], owner: owner).first)
        XCTAssertEqual(result.target, target)
        XCTAssertEqual(result.instructions, briefing)
        XCTAssertEqual(result.workingFolder, project)
        XCTAssertEqual(result.hostSettings.folders, [try AgentFolder(path: project, mode: .readWrite)])
        XCTAssertEqual(result.hostSettings.modelId, "")
        spec["working_folder"] = .string(project + "/other")
        fields["spec"] = .object(spec)
        XCTAssertThrowsError(try RemoteReview.read([.object(fields)], owner: owner))
    }

    func testChangesRequireNewRevisionAndDecisionHasNoInstructions() throws {
        let p = event("propose"), c = event("request_changes", after: p)
        XCTAssertThrowsError(try RemoteReview.read([p,c,event("propose", after: c)], owner: owner))
        let next = event("propose", after: c, revision: 2)
        let review = try XCTUnwrap(RemoteReview.read([next,p,c], owner: owner).first)
        XCTAssertEqual(review.revision, 2)
        let op = try review.operation(.approve, reason: "", key: agent)
        XCTAssertEqual(op.data["previous_id"], next["id"])
        XCTAssertEqual(op.data["spec"], .null)
        XCTAssertThrowsError(try review.operation(.claim, reason: "", key: agent))
    }

    func testRevocationForksAndForgedApproval() throws {
        let p = event("propose"), a = event("approve", after: p), r = event("revoke", after: a)
        let claim = event("claim", after: a)
        XCTAssertThrowsError(try RemoteReview.read([p,a,r,claim], owner: owner))
        XCTAssertThrowsError(try RemoteReview.read([p,event("approve", after: p, by: chief)], owner: owner))
        XCTAssertThrowsError(try RemoteReview.read([a,claim], owner: owner))
        let revoked = try XCTUnwrap(RemoteReview.read([r,a,p], owner: owner).first)
        XCTAssertThrowsError(try revoked.operation(.claim, reason: "", key: agent))
        let waiting = try XCTUnwrap(RemoteReview.read([a,p], owner: owner).first)
        XCTAssertEqual(try waiting.operation(.claim, reason: "", key: agent), try waiting.operation(.claim, reason: "", key: agent))
    }
}

private actor FakeTarget {
    var claim: RemoteReview?
    var count = 0
    var sent: [String] = []

    func send(_ review: RemoteReview, _ action: RemoteReview.Action, _ reason: String, _ key: String) throws {
        sent.append(key)
        if action == .claim {
            claim = RemoteReview(id: key, agent: review.agent, proposer: review.proposer, target: review.target,
                instructions: review.instructions, workingFolder: review.workingFolder, reason: "", revision: review.revision,
                action: .claim, settings: review.settings, owner: review.owner)
        }
        if sent.count <= 2 { throw URLError(.notConnectedToInternet) }
    }

    func provision() -> String {
        count += 1
        return "local-public-identity"
    }
}

extension RemoteReviewTests {
    func testRestartAfterLostClaimAndCompletionResponses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let p = event("propose"), a = event("approve", after: p)
        let review = try XCTUnwrap(RemoteReview.read([p,a], owner: owner).first)
        let host = FakeTarget()
        func run(_ item: RemoteReview, _ scope: String = "home") async throws {
            try await RemoteClaimJournal(directory: root).resume(item, scope: scope, binding: item.target,
                send: { try await host.send($0, $1, $2, $3) },
                current: { await host.claim }, provision: { _ in await host.provision() })
        }
        do { try await run(review); XCTFail() } catch is URLError {}
        let before = await host.count
        XCTAssertEqual(before, 0)
        let saved = await host.claim
        let claim = try XCTUnwrap(saved)
        try await run(claim, "other")
        do { try await run(claim); XCTFail() } catch is URLError {}
        try await run(claim)
        let count = await host.count, sent = await host.sent
        XCTAssertEqual(count, 1)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.last, sent.dropFirst().first)
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(review.instructions))
        }
    }
}
