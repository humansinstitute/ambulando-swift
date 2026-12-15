import Foundation
import XCTest
@testable import AmbulandoCore

/// The wire Android's typed Inbox engine sent (recorded from its own tests, replayed there against Tower's real routes, App Data engine
/// and authorization over a disposable PostgreSQL) compared with the requests this engine builds for the same story. Request bodies must
/// match as JSON; only values that depend on the clock (timestamps, signed event ids and signatures) are normalised.
final class TypedInboxWireReplayTests: XCTestCase {
    private func fixture(_ name: String) throws -> CoreJSON {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/TypedInbox/\(name)")
        return try CoreJSON.parse(Data(contentsOf: url))
    }

    /// Drops what legitimately differs between two runs of the same story: the clock and everything derived from signing it.
    private func normalise(_ value: CoreJSON, key: String? = nil) -> CoreJSON {
        switch value {
        case .object(let fields):
            var drop: Set<String> = ["selected_at", "completed_at", "processed_at", "signed_event_id", "created_at", "sig"]
            if key == "nostr_event" { drop.insert("id") }
            var out: [String: CoreJSON] = [:]
            for (k, v) in fields where !drop.contains(k) {
                if k == "signed_instruction_event_json", let text = v.text, let parsed = try? CoreJSON.parse(Data(text.utf8)) { out[k] = normalise(parsed, key: "signature"); continue }
                out[k] = normalise(v, key: k)
            }
            return .object(out)
        case .array(let items): return .array(items.map { normalise($0, key: key) })
        default: return value
        }
    }

    private func describe(_ step: [String: CoreJSON]) -> String {
        if step["t"]?.text == "message" { return "message → \(step["channel"]?.text ?? "") [\(step["client_request_id"]?.text ?? "")]" }
        if step["t"]?.text == "producer" { return "producer \(step["table"]?.text ?? "")" }
        return "\(step["method"]?.text ?? "") \(step["path"]?.text ?? "") \(step["body"]?["client_mutation_id"]?.text ?? "")"
    }

    /// Leaf paths where two JSON values differ, so a failure names the field instead of dumping both trees.
    private func differences(_ a: CoreJSON?, _ b: CoreJSON?, _ path: String = "") -> [String] {
        switch (a, b) {
        case (.object(let x)?, .object(let y)?):
            return Set(x.keys).union(y.keys).sorted().flatMap { differences(x[$0], y[$0], path + "/" + $0) }
        case (.array(let x)?, .array(let y)?):
            guard x.count == y.count else { return ["\(path): \(x.count) items vs \(y.count)"] }
            return zip(x, y).enumerated().flatMap { differences($1.0, $1.1, path + "[\($0)]") }
        default:
            return a == b ? [] : ["\(path): mac=\(a.map { String(describing: $0) } ?? "absent") android=\(b.map { String(describing: $0) } ?? "absent")"]
        }
    }

    /// The steps the client itself sends. A `producer` step is the recorded Chief of Staff's input to the story, not this client's request.
    private func sentByClient(_ steps: [[String: CoreJSON]]) -> [[String: CoreJSON]] { steps.filter { $0["t"]?.text != "producer" } }

    private func assertSameStory(_ ours: [[String: CoreJSON]], _ android: CoreJSON, file: StaticString = #filePath, line: UInt = #line) throws {
        let theirs = sentByClient(try XCTUnwrap(android["steps"]?.values, file: file, line: line).compactMap(\.fields))
        let mine = sentByClient(ours)
        XCTAssertEqual(mine.map(describe), theirs.map(describe), "same requests in the same order", file: file, line: line)
        for (index, pair) in zip(mine, theirs).enumerated() {
            let found = differences(normalise(.object(pair.0)), normalise(.object(pair.1)))
            XCTAssertTrue(found.isEmpty, "step \(index) \(describe(pair.0)): \(found.joined(separator: "; "))", file: file, line: line)
        }
    }

    func testTheHappyPathSendsExactlyTheRequestsAndroidSent() async throws {
        let android = try fixture("android-wire.json")
        XCTAssertEqual(android["workspace"]?.text, TypedWorld.ws); XCTAssertEqual(android["app"]?.text, TypedWorld.app)
        let h = try await TypedHarness()
        try await h.provision(); try await h.queueCapture("op-wire", "Draft Q3 partner comparison"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        let proposal = h.seedProposal(for: capture, record: true)
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-wire-sel")
        // Same ids as Android's engine derived (boundary, binding, capture, selection and handoff ids are cross-client canonical).
        XCTAssertEqual(h.channelId, android["channel"]?.text)
        XCTAssertEqual(h.uuid("capture-item", "op-wire"), "7001e73c-980d-34b4-b1bd-b0fd7c2b8cb0")
        XCTAssertEqual(h.keys.bindingId, "c9c3bba0-492d-3025-b5c0-b41da69043fe")
        XCTAssertEqual(h.uuid("handoff", "op-wire-sel"), "d7817010-efe3-3e5a-8b9f-520ddd11c242")
        XCTAssertEqual(h.uuid("selection", "op-wire-sel"), "daf03f42-4c76-3607-b5af-cbf15973bec7")
        try assertSameStory(h.log.steps, android)
        XCTAssertTrue(h.tower.profileHeaders.allSatisfy { $0 == "3" })
    }

    func testAPermanentlyRefusedDestinationSendsExactlyTheFailureBatchAndroidSent() async throws {
        let android = try fixture("android-wire-failure.json")
        let h = try await TypedHarness()
        try await h.provision(); try await h.queueCapture("op-wire-f", "Draft Q3 partner comparison"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        let proposal = h.seedProposal(for: capture, record: true)
        h.chat.refuseSend = TowerError.http(status: 400, code: "validation_error", stage: nil)
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-wire-f-sel"); XCTFail() } catch is TowerError {}
        try assertSameStory(h.log.steps, android)
    }

    func testTheSignatureOnEveryRecordedMessageIsTheOwnersAndVerifiesForTheBytesSent() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-sigcheck")
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-sigcheck")
        for sent in h.chat.sent {
            let event = try JSONDecoder().decode(NostrEvent.self, from: try XCTUnwrap(sent.signature["nostr_event"]).canonicalData())
            XCTAssertTrue(SignatureVerifier.verify(event)); XCTAssertEqual(event.pubkey, TestKeys.pubkeyHex); XCTAssertEqual(event.kind, 33358)
            XCTAssertEqual(event.content, sent.body); XCTAssertEqual(sent.signature["body_sha256"]?.text, SHA256Hex.of(sent.body))
            XCTAssertTrue(event.tags.contains(["channel_id", sent.channel])); XCTAssertTrue(event.tags.contains(["workspace_id", TypedWorld.ws]))
            XCTAssertTrue(event.tags.contains(["protocol", "flightdeck_pg_message_instruction"]))
        }
    }

    func testTheApprovalRequestsAreExactlyTheStageAndApproveBodiesAndroidSent() async throws {
        let android = try fixture("android-approval-wire.json")
        let package = try TypedInboxPackage.bundled()
        let profile = package.profiles[0]
        XCTAssertEqual(TypedInboxApproval.stageBody(profile), android["stage"], "stage body (manifest and expected base version) matches Android byte for byte as JSON")
        let canonical = try profile.manifestData
        XCTAssertEqual(try CoreJSON.parse(canonical), android["stage"]?["manifest"])
        // Drive the real approval and compare what actually left this client.
        let sha = profile.sha256
        let stub = StubTransport { request in
            let path = request.url!.path
            if request.httpMethod == "PUT" { return (200, ["checksum": sha, "manifest_version": 3, "approved": false] as [String: Any]) }
            if request.httpMethod == "POST" { return (200, ["checksum": sha, "approved": true] as [String: Any]) }
            XCTAssertTrue(path.hasSuffix("/capabilities"))
            let tables = package.tables.map { ["name": $0, "binding": ["state": "active", "verified": true]] as [String: Any] }
            return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "manifest_version": "3", "manifest_sha256": sha,
                          "read_profile": ["version": "3", "verified": true, "selection": "x-nstack-app-data-manifest-version"],
                          "storage_manifest_version": "3", "storage_manifest_sha256": sha, "ready": true, "tables": tables] as [String: Any])
        }
        let approval = TypedInboxApproval(origin: try TowerOrigin(TypedWorld.origin), transport: stub, signer: try await makeIdentity(), workspaceId: TypedWorld.ws, appNpub: TypedWorld.app, package: package)
        let state = try await approval.approve(try await approval.stage(profile))
        XCTAssertEqual(state, .ready(profileVersion: 3))
        let sent = stub.recorded
        let put = try XCTUnwrap(sent.first { $0.httpMethod == "PUT" }), post = try XCTUnwrap(sent.first { $0.httpMethod == "POST" })
        XCTAssertEqual(put.url?.path, "/api/v5/workspaces/\(TypedWorld.ws)/apps/\(TypedWorld.app)/manifest")
        XCTAssertEqual(post.url?.path, "/api/v5/workspaces/\(TypedWorld.ws)/apps/\(TypedWorld.app)/manifest/approve")
        XCTAssertEqual(try CoreJSON.parse(try XCTUnwrap(put.httpBody)), android["stage"])
        XCTAssertEqual(try CoreJSON.parse(try XCTUnwrap(post.httpBody)), android["approve"])
        for request in sent { XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true) }
    }

    func testTheTypedSendBodyMatchesTheShapeTowersMessageRouteReceived() throws {
        let android = try fixture("android-wire.json")
        let step = try XCTUnwrap(android["steps"]?.values?.first { $0["t"]?.text == "message" })
        let body = TowerTypedInboxMessages.sendBody(body: try XCTUnwrap(step["body"]?.text), threadId: nil, requestId: try XCTUnwrap(step["client_request_id"]?.text),
                                                    signature: try XCTUnwrap(step["message_signature"]), mentions: step["mentions"]?.values ?? [])
        XCTAssertEqual(body["create_thread"]?.flag, true); XCTAssertNil(body["thread_id"])
        XCTAssertEqual(body["client_request_id"]?.text, "op-wire"); XCTAssertEqual(body["mentions"]?.values?.count, 1)
        XCTAssertEqual(Set(body.fields!.keys), ["body", "client_request_id", "message_signature", "create_thread", "mentions"])
        let threaded = TowerTypedInboxMessages.sendBody(body: "x", threadId: "f0000000-0000-4000-8000-000000000001", requestId: "r", signature: .object([:]), mentions: [])
        XCTAssertEqual(threaded["thread_id"]?.text, "f0000000-0000-4000-8000-000000000001"); XCTAssertNil(threaded["create_thread"]); XCTAssertNil(threaded["mentions"])
    }
}
