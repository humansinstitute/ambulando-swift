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

    func testProvisionedNameWithoutRelay() async throws {
        let store = try LocalStore(directory: temporaryDirectory())
        let c = try await store.writer.saveConnection(ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: nil))
        let w = Fixtures.workspaceId
        try await store.writer.replaceWorkspaces(connectionId: c.id, [try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(w, label: "Studio")))])
        let key = try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "a1", count: 32)))
        try await store.writer.replaceMembers(workspaceId: w, [MemberRecord(workspaceId: w, actorId: "b", npub: key, kind: "agent", displayName: nil)])
        let proposal = event("propose")
        let approval = event("approve", after: proposal)
        let claim = event("claim", after: approval)
        var result = try XCTUnwrap(event("provisioned", after: claim).fields)
        result["reason"] = .string(key)
        let reviews = try RemoteReview.read([proposal, approval, claim, .object(result)], owner: owner)
        try await store.writer.cacheProvisionedNames(reviews, connectionId: c.id, workspaceId: w)
        let people = try await store.reader.people(connectionId: c.id, workspaceId: w)
        XCTAssertEqual(people.name(key), "Scout")
        let other = try await store.reader.people(connectionId: "other", workspaceId: w)
        XCTAssertNotEqual(other.name(key), "Scout")
    }

    func testRemoteStoreLoadsProposalsAndOnlyAppendsUUIDEvents() async throws {
        let workspace = Fixtures.workspaceId
        let events = try ["codex", "claude_code"].map { harness -> [String: Any] in
            var row = try XCTUnwrap(event("propose").fields)
            row["workspace_id"] = .string(workspace)
            row["agent_id"] = .string(UUID().uuidString.lowercased())
            var spec = try XCTUnwrap(row["spec"]?.fields)
            spec["harness"] = .string(harness)
            spec["model_id"] = .string("default")
            row["spec"] = .object(spec)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: CoreJSON.object(row).canonicalData()) as? [String: Any])
        }
        let page = try JSONSerialization.data(withJSONObject: ["rows": events, "has_more": false])
        let client = TowerClient(origin: try TowerOrigin("https://fixture.example"), transport: StubTransport { request in
            _ = try decodeAuthorization(request)
            let url = try XCTUnwrap(request.url)
            if url.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            if url.lastPathComponent == "state" { return (200, ["workspace_id": workspace, "mode": "standard"]) }
            XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "9")
            if url.lastPathComponent == "capabilities" {
                return (200, ["app_slug": "ambulando", "contract": "app-data-v5", "ready": true,
                    "manifest_version": "9", "storage_manifest_version": "9",
                    "manifest_sha256": RemoteReview.digest, "storage_manifest_sha256": RemoteReview.digest,
                    "read_profile": ["version": "9", "verified": true] as [String: Any],
                    "tables": [["name": RemoteReview.table, "binding": ["state": "active", "verified": true]] as [String: Any]]])
            }
            XCTAssertEqual(request.httpMethod, "POST")
            if url.path.hasSuffix("/tables/agent_remote_events/query") {
                return (200, page)
            }
            XCTAssertTrue(url.path.contains("/tables/agent_remote_events/rows/"))
            XCTAssertNotNil(UUID(uuidString: url.lastPathComponent))
            return (200, [:])
        }, signer: try await makeIdentity())
        let tables = TypedInboxTables(client: client, workspaceId: workspace, appNpub: TestKeys.npub,
                                      profileVersion: 9, allowed: [RemoteReview.table])
        let store = RemoteReviewStore(client: client, workspace: workspace, owner: owner, tables: tables)
        let reviews = try await store.read()
        XCTAssertEqual(reviews.filter { $0.action == .propose }.count, 2)
        try await store.send(XCTUnwrap(reviews.first), .reject)
        let path = tables.base + "/tables/agent_remote_events"
        for suffix in ["/rows/invalid", "/query/extra", "_other/query", "/rows/\(agent)/extra"] {
            XCTAssertFalse(TowerOrigin.appDataPath(path + suffix))
        }
        do {
            _ = try await client.signed(method: "DELETE", path: path + "/rows/" + agent, query: [], appNpub: nil, jsonBody: nil)
            XCTFail("Immutable history")
        } catch TowerError.unsafePath {}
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

extension RemoteReviewTests {
    func testRepairRequiresExactLocalFailureAndRunsOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let p = event("propose"), a = event("approve", after: p), c = event("claim", after: a)
        var fields = try XCTUnwrap(event("failed", after: c).fields)
        fields["reason"] = .string("host_policy")
        let review = try XCTUnwrap(RemoteReview.read([p,a,c,.object(fields)], owner: owner).first)
        let host = FakeTarget()
        func run(_ repair: Bool, scope: String = "home") async throws {
            try await RemoteClaimJournal(directory: root).resume(review, scope: scope, binding: review.target, repair: repair,
                send: { _,_,_,_ in XCTFail() }, current: { review }, provision: { _ in await host.provision() })
        }
        try await run(true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(SHA256Hex.of(Data(["home",review.target,review.agent].joined(separator: "|").utf8)))
        let entry = RemoteClaimJournal.Entry(approval: try XCTUnwrap(review.approvalID), claim: try XCTUnwrap(review.claimID),
            completion: review.id, result: "host_policy", failed: true)
        try JSONEncoder().encode(entry).write(to: file)
        try await run(false)
        try await run(true, scope: "other")
        let before = await host.count
        XCTAssertEqual(before, 0)
        try await run(true)
        try await run(true)
        let after = await host.count
        XCTAssertEqual(after, 1)
        let journal = RemoteClaimJournal(directory: root)
        let here = await journal.recoveredEvents([review], scope: "home")
        let elsewhere = await journal.recoveredEvents([review], scope: "other")
        XCTAssertEqual(here, [review.id])
        XCTAssertTrue(elsewhere.isEmpty)
    }
}
