import Foundation
import XCTest
@testable import AmbulandoCore

/// Exercise the signed client against isolated rows, including a head race after archive.
final class RoutineLifecycleTests: XCTestCase, @unchecked Sendable {
    func testManualFields() throws {
        let empty = try RoutineTestInputs(payload: .object(["inputs_json": .string("[]")]))
        XCTAssertTrue(empty.names.isEmpty)
        XCTAssertEqual(try empty.encode([:]), Data("{}".utf8))
        XCTAssertThrowsError(try empty.encode(["extra": "x"]))
        let schema = try RoutineTestInputs(payload: .object([
            "inputs_json": .string(#"["note","allow"]"#),
            "steps": .array([.object(["config_json": .string(#"{"action":{"whenTrue":"gate"},"inputs":{"gate":"input.allow"}}"#)])])
        ]))
        XCTAssertThrowsError(try schema.encode(["allow": "true"]))
        XCTAssertThrowsError(try schema.encode(["note": "x"]))
        XCTAssertThrowsError(try schema.encode(["note": String(repeating: "x", count: 16384), "allow": "true"]))
        let encoded = try CoreJSON.parse(schema.encode(["note": "a\nb", "allow": "true"]))
        XCTAssertEqual(encoded["allow"], .bool(true))
        XCTAssertEqual(encoded["note"], .string("a\nb"))
    }

    private final class Server: @unchecked Sendable {
        let channel = UUID().uuidString.lowercased()
        let routine = UUID().uuidString.lowercased()
        let workspace = Fixtures.workspaceId
        let lock = NSLock()
        var state = "active"
        var rejectArchive = false
        var revision = 1
        var head = UUID().uuidString.lowercased()
        var action = "assign"
        var cancellations = 0
        var requests: [CoreJSON] = []
        let occurrence = UUID().uuidString.lowercased()
        var oldEdition: CoreJSON?
        var edition: CoreJSON?
        var assigned: CoreJSON?
        var expiry: String?
        var legacyServer = false
        var rejection: (action: String, status: Int)?
        var actions: [String] = []
        var declaration: String?
        var historicalPages = 0
        var manual: [String: Any]?
        var loseReceipt = false
        var denyWrites = false
        var denyCancel = false

        func respond(_ request: URLRequest) throws -> (Int, Any) {
            let signature = try decodeAuthorization(request)
            let url = try XCTUnwrap(request.url)
            if url.lastPathComponent == "sync-encryption" { return (200, ["enabled": false]) }
            if url.path.hasSuffix("/encryption/state") {
                return (200, ["workspace_id": workspace, "mode": "standard"])
            }
            if let edition, url.lastPathComponent == "members" {
                let agents = try XCTUnwrap(RoutineLibrary.stepAgents(from: edition))
                let members = agents.all.map { Fixtures.member($0, name: "Agent", kind: "agent") }
                return (200, ["members": members + [["actor": ["actor_id": routine, "id": routine,
                    "npub": TestKeys.npub, "kind": "human", "display_name": "Human"]]]])
            }
            if request.value(forHTTPHeaderField: AppDataTransport.profileHeader) == "10" {
                let digest = "71223ccae120e5396ac7a42fcb0f9c9d863a4805621a41bad23ea9c0d0dc775a"
                if url.lastPathComponent == "capabilities" {
                    let tables: [[String: Any]] = ["routine_declarations", "routine_history"].map {
                        ["name": $0, "binding": ["state": "active", "verified": true] as [String: Any]]
                    }
                    return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
                        "manifest_version": "10", "manifest_sha256": digest, "storage_manifest_version": "10",
                        "storage_manifest_sha256": digest, "tables": tables, "features": ["atomic_batch"],
                        "read_profile": ["version": 10, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()] as [String: Any]] as [String: Any])
                }
                if url.path.hasSuffix("/tables/routine_declarations/rows/" + routine) {
                    guard let declaration else { return (404, ["code": "missing"]) }
                    return (200, ["row": ["workspace_id": workspace, "container_id": channel, "id": routine,
                        "deleted_at": NSNull(), "payload": declaration] as [String: Any]])
                }
                if url.lastPathComponent == "query", historicalPages > 0 {
                    historicalPages -= 1
                    return (200, ["rows": Array(repeating: ["payload": "{}"], count: 200),
                                  "has_more": true, "after": String(historicalPages)] as [String: Any])
                }
                if url.lastPathComponent == "query" { return (200, ["rows": [manual].compactMap { $0 }]) }
                if url.path.contains("/rows/") {
                    guard let manual else { return (404, ["code": "missing"]) }
                    return (200, ["row": manual])
                }
                XCTAssertEqual(url.lastPathComponent, "batch")
                if declaration != nil {
                    let op = try XCTUnwrap(CoreJSON.parse(XCTUnwrap(request.httpBody))["ops"]?.values?.first)
                    XCTAssertEqual(op["table"]?.text, "routine_declarations")
                    if op["kind"]?.text == "insert" {
                        XCTAssertNil(manual)
                        manual = ["workspace_id": workspace, "container_id": channel, "id": try XCTUnwrap(op["key"]?.text),
                            "row_version": "1", "deleted_at": NSNull(), "payload": try XCTUnwrap(op["data"]?["payload"]?.text)]
                        if loseReceipt { return (503, ["code": "unconfirmed"]) }
                    } else {
                        XCTAssertEqual(op["expected_row_version"]?.text, manual?["row_version"] as? String)
                        manual?["payload"] = try XCTUnwrap(op["data"]?["payload"]?.text)
                        manual?["row_version"] = op["expected_row_version"]?.text == "1" ? "2" : "3"
                    }
                    return (200, ["status": "committed"])
                }
                XCTAssertNil(declaration)
                let op = try XCTUnwrap(CoreJSON.parse(XCTUnwrap(request.httpBody))["ops"]?.values?.first)
                XCTAssertEqual(op["table"]?.text, "routine_declarations")
                XCTAssertEqual(op["key"]?.text, routine)
                XCTAssertEqual(op["kind"]?.text, "insert")
                XCTAssertEqual(op["container_id"]?.text, channel)
                declaration = try XCTUnwrap(op["data"]?["payload"]?.text)
                return (200, ["status": "committed"])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: AppDataTransport.profileHeader), "6")
            if url.lastPathComponent == "capabilities" {
                let digest = try XCTUnwrap(RoutinesSchema.profile).sha256
                let tables: [[String: Any]] = RoutineLibrary.names.map {
                    ["name": $0, "binding": ["state": "active", "verified": true] as [String: Any]]
                }
                return (200, ["contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
                    "manifest_version": 6, "manifest_sha256": digest, "storage_manifest_version": 6,
                    "storage_manifest_sha256": digest, "tables": tables, "features": ["channel_approval_v1", "atomic_batch"],
                    "read_profile": ["version": 6, "verified": true, "selection": AppDataTransport.profileHeader.lowercased()] as [String: Any]] as [String: Any])
            }
            if let edition, url.path.contains("/tables/routine_versions/rows/") {
                let row: [String: Any] = ["id": try XCTUnwrap(edition["version_id"]?.text), "workspace_id": workspace,
                    "container_id": channel, "routine_id": routine, "version_no": 1, "state": "proposed", "deleted_at": NSNull()]
                return (200, ["row": row])
            }
            if url.path.hasSuffix("/execution/devices") { return (200, ["devices": []]) }
            return try lock.withLock {
                if let bytes = request.httpBody {
                    XCTAssertTrue(signature.tags.contains(["payload", SHA256Hex.of(bytes)]))
                    let body = try CoreJSON.parse(bytes)
                    if url.path.hasSuffix("/batch") {
                        XCTAssertEqual(request.httpMethod, "POST")
                        let ops = try XCTUnwrap(body["ops"]?.values)
                        XCTAssertEqual(ops.count, 1)
                        let op = try XCTUnwrap(ops.first)
                        XCTAssertEqual(op["table"]?.text, "routines")
                        XCTAssertEqual(op["key"]?.text, routine)
                        XCTAssertEqual(op["kind"]?.text, "update")
                        XCTAssertEqual(op["data"], .object(["state": .string("archived")]))
                        XCTAssertEqual(op["expected_row_version"]?.text, String(revision))
                        if denyWrites { return (403, ["code": "denied"]) }
                        if rejectArchive { return (409, ["code": "conflict"]) }
                        state = "archived"
                        revision += 1
                        return (200, ["status": "committed"])
                    }
                    if url.path.hasSuffix("/execution/admission") {
                        requests.append(body)
                        switch body["action"]?.text {
                        case "admit":
                            if requests.count == 1 { return (200, [:] as [String: String]) }
                            return (200, ["occurrence_id": occurrence])
                        case "pending": return (200, ["pending": [], "next_cursor": String(repeating: "c", count: 64)] as [String: Any])
                        default: throw URLError(.unsupportedURL)
                        }
                    }
                    if let edition, url.lastPathComponent == "query" {
                        let table = url.deletingLastPathComponent().lastPathComponent
                        let version = try XCTUnwrap(edition["version_id"]?.text)
                        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: edition.canonicalData()) as? [String: Any])
                        var row: [String: Any] = ["id": version, "workspace_id": workspace, "container_id": channel,
                            "deleted_at": NSNull(), "created_by_actor_id": routine]
                        switch table {
                        case "routines":
                            row["id"] = routine
                            row["state"] = state
                        case "routine_versions":
                            row.merge(payload) { old, _ in old }
                            row["state"] = "proposed"
                            row["definition_sha256"] = SHA256Hex.of(try edition.canonicalData())
                        case "routine_editions": row["payload"] = payload
                        default: return (200, ["rows": []])
                        }
                        var rows = [row]
                        if let oldEdition, ["routine_versions", "routine_editions"].contains(table) {
                            var prior = row
                            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: oldEdition.canonicalData()) as? [String: Any])
                            prior["id"] = oldEdition["version_id"]?.text
                            if table == "routine_versions" {
                                prior.merge(payload) { _, new in new }
                                prior["definition_sha256"] = SHA256Hex.of(try oldEdition.canonicalData())
                            } else { prior["payload"] = payload }
                            rows.append(prior)
                        }
                        return (200, ["rows": rows])
                    }
                    if let edition, url.lastPathComponent == "execution" {
                        let intent = try XCTUnwrap(body["intent"])
                        let device = try XCTUnwrap(edition["assigned_device_id"]?.text)
                        let version = try XCTUnwrap(edition["version_id"]?.text)
                        XCTAssertEqual(intent["channel_id"]?.text, channel)
                        let action = try XCTUnwrap(intent["action"]?.text)
                        actions.append(action)
                        if let rejection, rejection.action == action {
                            return (rejection.status, ["message": "private server detail"])
                        }
                        switch action {
                        case "binding":
                            return (200, ["action": "enroll", "binding_id": device, "executor_id": device,
                                "channel_id": channel, "device_suite": "nostr-v1"])
                        case "inspect":
                            guard let assigned else { return (200, ["head": NSNull()]) }
                            var event: [String: Any] = ["id": head, "intent": try JSONSerialization.jsonObject(with: assigned.canonicalData())]
                            event["expires_at"] = expiry
                            return (200, ["head": event])
                        case "cancel":
                            XCTAssertEqual(intent["previous_id"]?.text, head)
                            cancellations += 1
                            assigned = nil
                            return (200, ["id": UUID().uuidString.lowercased()])
                        case "assign":
                            if legacyServer { return (404, ["code": "unavailable"]) }
                            if denyWrites { return (403, ["code": "denied"]) }
                            XCTAssertEqual(intent["subject_id"]?.text, routine)
                            XCTAssertEqual(intent["subject_field"]?.text, "routine_id")
                            XCTAssertEqual(intent["family"]?.text, "routine_decisions")
                            XCTAssertEqual(intent["binding_id"]?.text, device)
                            XCTAssertEqual(intent["previous_id"], assigned == nil ? .null : .string(head))
                            XCTAssertEqual(intent["grant_id"]?.text, version)
                            XCTAssertEqual(intent["version_id"]?.text, version)
                            XCTAssertNotEqual(intent["decision_id"]?.text, version)
                            XCTAssertNotEqual(intent["decision_id"], assigned?["decision_id"])
                            XCTAssertEqual(intent["payload_sha256"]?.text, SHA256Hex.of(try edition.canonicalData()))
                            assigned = intent
                            head = UUID().uuidString.lowercased()
                            return (200, ["id": head])
                        default: throw URLError(.unsupportedURL)
                        }
                    }
                    if url.lastPathComponent == "execution" {
                        XCTAssertEqual(state, "archived")
                        let intent = try XCTUnwrap(body["intent"])
                        XCTAssertEqual(intent["channel_id"]?.text, channel)
                        XCTAssertEqual(intent["subject_id"]?.text, routine)
                        if intent["action"]?.text == "inspect" {
                            return (200, ["head": ["id": head, "intent": ["action": action]] as [String: Any]])
                        }
                        XCTAssertEqual(intent["action"]?.text, "cancel")
                        XCTAssertEqual(intent["previous_id"]?.text, head)
                        XCTAssertEqual(intent.fields?.count, 4)
                        cancellations += 1
                        if denyCancel { return (403, ["code": "denied"]) }
                        head = UUID().uuidString.lowercased()
                        if cancellations == 1 { return (409, ["code": "conflict"]) }
                        action = "cancel"
                        return (200, ["id": head])
                    }
                    XCTAssertEqual(request.httpMethod, "PATCH")
                    XCTAssertEqual(body["expected_row_version"]?.text, String(revision))
                    if denyWrites { return (403, ["code": "denied"]) }
                    state = try XCTUnwrap(body["data"]?["state"]?.text)
                    revision += 1
                }
                XCTAssertTrue(url.path.hasSuffix("/tables/routines/rows/" + routine))
                let row: [String: Any] = ["id": routine, "workspace_id": workspace, "container_id": channel,
                    "deleted_at": NSNull(), "row_version": String(revision), "state": state]
                return (200, ["row": row])
            }
        }
    }

    private func runtime(_ server: Server, directory: URL = temporaryDirectory()) async throws -> TypedInboxRuntime {
        let transport = StubTransport { try server.respond($0) }
        let connection = ConnectionRecord(origin: try TowerOrigin("https://fixture.example"), signerNpub: TestKeys.npub, towerNpub: nil)
        let workspace = try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(server.workspace, label: "Fixture")))
        return try await TypedInboxRuntime.make(boundary: WorkspaceBoundary(connection: connection, workspace: workspace),
            store: LocalStore(directory: directory), signer: makeIdentity(), transport: transport,
            engine: SyncEngine(), writeActivity: WorkspaceActivity(), assignment: { nil })
    }

    func testRemotePreviewRetrySignsSameSourceAndNeverStartsOrPosts() async throws {
        let server = Server()
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try await runtime(server, directory: directory)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        var fields = try XCTUnwrap(CoreJSON.parse(Data(contentsOf: url))["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        server.edition = .object(fields)
        let library = try await runtime.routineLibrary { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let proposal = try XCTUnwrap(library.proposals.values.first)
        let original = UUID().uuidString.lowercased()
        let reassigned = UUID().uuidString.lowercased()
        do {
            try await runtime.requestManualRun(proposal, decision: original, inputs: Data("{}".utf8), post: false)
            XCTFail("Missing acknowledgement")
        } catch { XCTAssertEqual((error as? FreshCoreError)?.code, "manual_request_unconfirmed") }
        let reopened = try await self.runtime(server, directory: directory)
        // A new assignment must neither reuse nor clear the unconfirmed original source.
        try await reopened.requestManualRun(proposal, decision: reassigned, inputs: Data("{}".utf8), post: false)
        for _ in 0..<2 {
            try await reopened.requestManualRun(proposal, decision: original, inputs: Data("{}".utf8), post: false)
        }
        XCTAssertEqual(server.requests.map { $0["action"]?.text }, ["admit", "admit", "admit", "admit"])
        XCTAssertNotEqual(server.requests[0]["source_id"], server.requests[1]["source_id"])
        XCTAssertEqual(server.requests[0], server.requests[2])
        XCTAssertNotEqual(server.requests[0]["source_id"], server.requests[3]["source_id"])
        XCTAssertEqual(server.requests[0]["post_to_chat"], .bool(false))
        XCTAssertEqual(server.requests[0]["subject_id"]?.text, server.routine)
        XCTAssertTrue(server.actions.isEmpty)
    }

    func testDebriefEditAdvancesExpiredStartWithoutReplayingSavedAnswer() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        var fields = try XCTUnwrap(CoreJSON.parse(Data(contentsOf: url))["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        fields["name"] = .string("Debrief")
        server.edition = .object(fields)
        let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let old = try await runtime.routineLibrary(validate: validate)
        let first = try XCTUnwrap(old.proposals.values.first)
        _ = try await runtime.routineExecution(first, assigning: true, validate: validate)
        var event = try XCTUnwrap(server.assigned?.fields)
        event["action"] = .string("renew")
        event["occurrence_id"] = .string(UUID().uuidString.lowercased())
        server.assigned = .object(event)
        server.expiry = "2020-01-01T00:00:00Z"
        server.oldEdition = server.edition
        let version = UUID().uuidString.lowercased()
        fields["version_id"] = .string(version)
        fields["version_no"] = .integer(2)
        server.edition = .object(fields)
        let updated = try await runtime.routineLibrary(validate: validate)
        let second = try XCTUnwrap(updated.proposals[version])
        server.actions = []
        _ = try await runtime.routineExecution(second, assigning: false, prepareLocal: { _ in }, validate: validate)
        XCTAssertEqual(server.actions, ["binding", "inspect", "assign", "inspect"])
        XCTAssertEqual(server.assigned?["binding_id"], event["binding_id"])
        XCTAssertEqual(server.assigned?["version_id"], .string(version))
        XCTAssertNotEqual(server.assigned?["decision_id"], event["decision_id"])
    }

    func testOwnerManualDeclarationSurvivesReceiptLossAndVerifiesV2EnvelopeHistory() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        let fixture = try CoreJSON.parse(Data(contentsOf: url))
        var fields = try XCTUnwrap(fixture["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        fields["name"] = .string("Security Review")
        server.edition = .object(fields)
        let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let library = try await runtime.routineLibrary(validate: validate)
        let edition = try XCTUnwrap(library.proposals.values.first)
        let pins = try await runtime.routineExecution(edition, assigning: false, ownerManual: true,
            prepareLocal: { _ in }, validate: validate)
        XCTAssertEqual(pins["owner_manual"], .bool(true))
        XCTAssertEqual(server.actions, ["binding", "inspect"])
        let machine = IdentityService(vaultURL: temporaryDirectory().appendingPathComponent("host.json"), secrets: MemorySecretStore())
        try await machine.importIdentity(nsec: Bech32.encode(hrp: "nsec", data: Data(repeating: 7, count: 32)), pin: TestKeys.pin)
        let machinePubkey = try await machine.publicKeyHex()
        let fingerprint = SHA256Hex.of(Data(hex: machinePubkey)!)

        // Invalid reply_to.channel_id fails closed before writing.
        do {
            try await runtime.declareManualRun(
                edition, fingerprint: fingerprint, machinePublicKey: machinePubkey,
                scopeID: server.workspace, inputs: Data(#"{"value":"x"}"#.utf8), post: false,
                replyTo: (channelId: UUID().uuidString.lowercased(), threadId: UUID().uuidString.lowercased())
            )
            XCTFail("Accepted reply_to targeting another channel")
        } catch let error as FreshCoreError {
            XCTAssertEqual(error.code, "invalid_reply_to")
        }

        // Receipt loss retry reuses the same occurrence_id and seals inputs to RoutineMachine.
        server.loseReceipt = true
        do {
            try await runtime.declareManualRun(edition, fingerprint: fingerprint, machinePublicKey: machinePubkey,
                scopeID: server.workspace, inputs: Data(#"{"value":"private-canary"}"#.utf8), post: false)
            XCTFail("Missing receipt")
        } catch {}
        try await runtime.declareManualRun(edition, fingerprint: fingerprint, machinePublicKey: machinePubkey,
            scopeID: server.workspace, inputs: Data(#"{"value":"private-canary"}"#.utf8), post: false)
        XCTAssertFalse(String(describing: server.manual).contains("private-canary"))

        // Verify the inserted start event is kind 27187, v2, and decryptable by RoutineMachine (not self-only).
        let rawPayload = try XCTUnwrap(server.manual?["payload"] as? String)
        let startEvent = try JSONDecoder().decode(NostrEvent.self, from: Data(rawPayload.utf8))
        XCTAssertEqual(startEvent.kind, 27187)
        XCTAssertTrue(SignatureVerifier.verify(startEvent))
        let startContent = try CoreJSON.parse(Data(startEvent.content.utf8))
        XCTAssertEqual(startContent["type"]?.text, "ambulando.routine.start.v2")
        XCTAssertEqual(startContent["digest"]?.text, edition.digest)
        let sealedBox = try XCTUnwrap(startContent["sealed_inputs"]?.text)
        let machineOpened = try await machine.nip44(.decrypt(peer: startEvent.pubkey, payload: sealedBox), expectedPublicKey: machinePubkey)
        XCTAssertEqual(try CoreJSON.parse(Data(machineOpened.utf8))["value"]?.text, "private-canary")

        // Queued row appears as queued in manualRunHistory.
        let queued = try await runtime.manualRunHistory()
        XCTAssertEqual(queued.first?["state"]?.text, "queued")
        XCTAssertEqual(queued.first?["initiator_npub"]?.text, TestKeys.npub)
        XCTAssertEqual(queued.first?["awaiting_result"], .bool(true))

        // Simulate AmbulandoAgentHost committing a v2 completed envelope keeping start_event verbatim.
        let ownerAnswerBox = try await machine.nip44(.encrypt(peer: startEvent.pubkey, plaintext: "private-answer"), expectedPublicKey: machinePubkey)
        let sealedAnswers: CoreJSON = .object([TestKeys.npub: .string(ownerAnswerBox)])
        let receiptDigest = SHA256Hex.of(try CoreJSON.array([
            .string(startEvent.id), .string("completed"), sealedAnswers, .null
        ]).canonicalData())
        let receiptEvent = try await machine.sign(.init(kind: 27236, tags: [], content: "ambulando.start.v2/completed/\(receiptDigest)"))
        let envelope = CoreJSON.object([
            "type": .string("ambulando.routine.start.envelope.v1"),
            "start_event": try CoreJSON.parse(JSONEncoder().encode(startEvent)),
            "outcome": .string("completed"),
            "sealed_answers": sealedAnswers,
            "host_receipt": try CoreJSON.parse(JSONEncoder().encode(receiptEvent)),
        ])
        server.manual?["row_version"] = "2"
        server.manual?["payload"] = String(decoding: try envelope.canonicalData(), as: UTF8.self)

        let history = try await runtime.manualRunHistory()
        XCTAssertEqual(history.first?["state"]?.text, "completed")
        XCTAssertEqual(history.first?["awaiting_result"], .bool(false))
        XCTAssertEqual(history.first?["can_rerun"], .bool(true))
        XCTAssertEqual(history.first?["answer"]?.text, "private-answer")
        XCTAssertFalse(String(describing: server.manual).contains("private-answer"))

        // Tampered host_receipt (signed by impostor) degrades to unconfirmed.
        let impostor = try await makeIdentity()
        let badReceipt = try await impostor.sign(.init(kind: 27236, tags: [], content: "ambulando.start.v2/completed/\(receiptDigest)"))
        let tampered = CoreJSON.object([
            "type": .string("ambulando.routine.start.envelope.v1"),
            "start_event": try CoreJSON.parse(JSONEncoder().encode(startEvent)),
            "outcome": .string("completed"),
            "sealed_answers": sealedAnswers,
            "host_receipt": try CoreJSON.parse(JSONEncoder().encode(badReceipt)),
        ])
        server.manual?["payload"] = String(decoding: try tampered.canonicalData(), as: UTF8.self)
        let tamperedHistory = try await runtime.manualRunHistory()
        XCTAssertEqual(tamperedHistory.first?["state"]?.text, "unconfirmed")
        XCTAssertNil(tamperedHistory.first?["answer"])
    }

    func testFreshLocalScheduleSignsOnceWithoutServerAssignment() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        let fixture = try CoreJSON.parse(Data(contentsOf: url))
        var fields = try XCTUnwrap(fixture["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        fields["name"] = .string("Security Review")
        server.edition = .object(fields)
        let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let library = try await runtime.routineLibrary(validate: validate)
        let edition = try XCTUnwrap(library.proposals.values.first)
        for _ in 0..<2 {
            let record = try await runtime.routineExecution(edition, assigning: false, freshSchedule: true,
                prepareLocal: { _ in }, validate: validate)
            XCTAssertEqual(record["grant"]?.text, edition.version)
        }
        XCTAssertEqual(server.actions, ["binding", "binding"])
        let signed = try CoreJSON.parse(Data(XCTUnwrap(server.declaration).utf8))
        let proof = try JSONDecoder().decode(NostrEvent.self, from: XCTUnwrap(signed["owner_proof"]).canonicalData())
        XCTAssertEqual(proof.kind, 27187)
        XCTAssertEqual(try CoreJSON.parse(Data(proof.content.utf8))["definition_sha256"]?.text, edition.digest)
        XCTAssertTrue(SignatureVerifier.verify(proof))
    }

    func testSignedDirectAssignmentOfPendingSecurityReview() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        let fixture = try CoreJSON.parse(Data(contentsOf: url))
        var fields = try XCTUnwrap(fixture["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        fields["name"] = .string("Security Review")
        server.edition = .object(fields)
        let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let library = try await runtime.routineLibrary(validate: validate)
        let edition = try XCTUnwrap(library.proposals.values.first)
        let preview = try await runtime.routineExecution(edition, assigning: true, previewAssignment: true, validate: validate)
        XCTAssertEqual(preview, .null)
        let emptyStatus = try await runtime.assignmentSummary(edition)
        XCTAssertTrue(emptyStatus.hasPrefix("Unassigned"))
        XCTAssertNil(server.assigned)
        server.actions = []
        do {
            _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in
                throw FreshCoreError("other_mac")
            }, validate: validate)
            XCTFail("ignored device mismatch")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "other_mac") }
        XCTAssertEqual(server.actions, ["binding", "inspect"])
        server.denyWrites = true
        do {
            _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in }, validate: validate)
            XCTFail("writer assigned without permission")
        } catch let error as FreshCoreError {
            XCTAssertEqual(error.code, "routine_ledger_unavailable")
            XCTAssertEqual(error.status, 403)
        }
        XCTAssertNil(server.assigned)
        for status in [404, 409, 503] {
            server.rejection = ("assign", status)
            server.actions = []
            do {
                _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in }, validate: validate)
                XCTFail("granted authority on rejected assignment")
            } catch let error as FreshCoreError { XCTAssertEqual(error.status, status) }
            XCTAssertEqual(server.actions, ["binding", "inspect", "assign"])
            XCTAssertNil(server.assigned)
        }
        server.rejection = nil
        server.denyWrites = false
        server.actions = []
        _ = try await runtime.routineExecution(edition, assigning: false, recoverUnassigned: true,
            prepareLocal: { _ in }, validate: validate)
        _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in }, validate: validate)
        XCTAssertEqual(server.actions, ["binding", "inspect", "assign", "inspect", "binding", "inspect"])
        do {
            _ = try await runtime.routineExecution(edition, assigning: false, recoverUnassigned: true,
                prepareLocal: { _ in XCTFail("Existing decisions need explicit repair") }, validate: validate)
            XCTFail("Recovered an existing assignment")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "assignment_review_required") }
        let assignedStatus = try await runtime.assignmentSummary(edition)
        XCTAssertTrue(assignedStatus.hasPrefix("Assigned"))
        let saved = server.assigned
        for action in ["claim", "renew", "cancel", "assign", "complete"] {
            var pins = try XCTUnwrap(saved?.fields)
            pins["action"] = .string(action)
            pins[action == "complete" ? "version_id" : "binding_id"] = .string(UUID().uuidString.lowercased())
            server.assigned = .object(pins)
            server.actions = []
            do {
                _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in }, validate: validate)
                XCTFail("overwrote existing head")
            } catch let error as FreshCoreError {
                let expected = action == "cancel" ? "assignment_cancelled"
                    : "assignment_unavailable"
                XCTAssertEqual(error.code, expected)
            }
            XCTAssertEqual(server.actions, ["binding", "inspect"])
        }
        var lease = try XCTUnwrap(saved?.fields)
        lease["action"] = .string("claim")
        server.assigned = .object(lease)
        for time in ["2020-01-01T00:00:00.000Z", "2099-01-01T00:00:00Z"] {
            server.expiry = time
            server.actions = []
            _ = try await runtime.routineExecution(edition, assigning: false, prepareLocal: { _ in }, validate: validate)
            XCTAssertEqual(server.actions, ["binding", "inspect"])
        }
        server.expiry = nil
        server.assigned = saved
        for _ in 0..<2 {
            let previous = server.assigned == nil ? nil : server.head
            let assignment = try await runtime.routineExecution(edition, assigning: true, replacing: previous, validate: validate)
            let launch = try await runtime.routineExecution(edition, assigning: false, validate: validate)
            XCTAssertEqual(launch["decision"], assignment["decision"])
            XCTAssertEqual(launch["decision"], server.assigned?["decision_id"])
            XCTAssertEqual(launch["grant"]?.text, edition.version)
        }
        for (action, status) in [("binding", 404), ("binding", 403), ("inspect", 503)] {
            server.actions = []
            server.rejection = (action, status)
            do {
                _ = try await runtime.routineExecution(edition, assigning: false, validate: validate)
                XCTFail("returned launch authority after a failed check")
            } catch let error as RoutinePreflightError {
                XCTAssertEqual(error.check, action == "binding" ? .binding : .assignment)
                XCTAssertEqual(error.status, status)
                XCTAssertTrue(error.localizedDescription.contains("Run did not start"))
                XCTAssertTrue(error.localizedDescription.contains("HTTP \(status)"))
                if status == 404 {
                    XCTAssertTrue(error.localizedDescription.contains("absent from the workspace device list"))
                }
                XCTAssertFalse(error.localizedDescription.contains("private server detail"))
            }
            XCTAssertEqual(server.actions, action == "binding" ? ["binding"] : ["binding", "inspect"])
        }
        server.rejection = nil
        _ = try await runtime.routineExecution(edition, assigning: false, validate: validate)
        var moving = try XCTUnwrap(library.definitions[edition.version])
        moving.channelId = UUID().uuidString.lowercased()
        let original = try await runtime.assignmentForMove(moving)
        XCTAssertEqual(server.cancellations, 0)
        _ = try await runtime.routineExecution(edition, assigning: true, replacing: server.head, validate: validate)
        do {
            try await runtime.cancelForMove(moving, expected: original)
            XCTFail("cancelled a replacement assignment")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "move_cancel_unconfirmed") }
        XCTAssertEqual(server.cancellations, 0)
        let confirmed = try await runtime.assignmentForMove(moving)
        try await runtime.cancelForMove(moving, expected: confirmed)
        XCTAssertEqual(server.cancellations, 1)
        _ = try await runtime.routineExecution(edition, assigning: true, validate: validate)
        let previous = server.head
        let pinned = server.assigned
        server.legacyServer = true
        do {
            _ = try await runtime.routineExecution(edition, assigning: true, replacing: previous, validate: validate)
            XCTFail("accepted direct assignment on pre-activation server")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "routine_ledger_unavailable") }
        XCTAssertEqual(server.head, previous)
        XCTAssertEqual(server.assigned, pinned)
        server.state = "paused"
        do {
            _ = try await runtime.routineExecution(edition, assigning: false, validate: validate)
            XCTFail("paused routine launched")
        } catch let error as FreshCoreError { XCTAssertEqual(error.code, "routine_paused") }

        server.legacyServer = false
        _ = try await runtime.routineExecution(edition, assigning: false, queuedManual: true, validate: validate)
        XCTAssertEqual(server.state, "paused")
        XCTAssertEqual(server.head, previous)
        // The editor was open when a different device archived the parent.
        let draft = try XCTUnwrap(library.definitions[edition.version])
        server.state = "archived"
        for publish in [false, true] {
            do {
                _ = try await runtime.saveRoutine(draft, propose: publish, validate: validate)
                XCTFail("stale edit saved after archive")
            } catch let error as FreshCoreError { XCTAssertEqual(error.code, "stale_routine_version") }
        }
        XCTAssertEqual(server.state, "archived")
    }

    func testPauseResumeArchiveAndPermissionDenial() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        func set(_ active: Bool) async throws {
            _ = try await runtime.setRoutineState(routineId: server.routine, channel: server.channel, active: active)
        }
        server.denyWrites = true
        do { try await set(false); XCTFail("unauthorised write") } catch {}
        XCTAssertEqual(server.state, "active")
        server.denyWrites = false
        try await set(false)
        XCTAssertEqual(server.state, "paused")
        try await set(true)
        XCTAssertEqual(server.state, "active")
        XCTAssertEqual(server.cancellations, 0)
        func snapshot() -> CoreJSON {
            .object(["id": .string(server.routine), "workspace_id": .string(server.workspace),
                     "container_id": .string(server.channel), "row_version": .string(String(server.revision)),
                     "state": .string(server.state)])
        }
        let stale = snapshot()
        try await set(false)
        do { try await runtime.deleteRoutine(stale); XCTFail("deleted newer revision") } catch {}
        server.denyWrites = true
        do { try await runtime.deleteRoutine(snapshot()); XCTFail("unauthorised archive") } catch {}
        server.denyWrites = false
        server.rejectArchive = true
        do { try await runtime.deleteRoutine(snapshot()); XCTFail("ignored conflict") } catch {}
        server.rejectArchive = false
        XCTAssertEqual(server.state, "paused")
        server.action = "claim"
        try await runtime.deleteRoutine(snapshot())
        XCTAssertEqual(server.state, "archived")
        XCTAssertEqual(server.cancellations, 0)
        XCTAssertEqual(server.action, "claim")
        do { try await set(true); XCTFail("resurrected archive") } catch {}
    }

    func testPublishRoutineEditionDeclarationSignsV1AndIsIdempotent() async throws {
        let server = Server()
        let runtime = try await runtime(server)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/routine-v6-canonical.json")
        var fields = try XCTUnwrap(CoreJSON.parse(Data(contentsOf: url))["simple_daily_v1"]?["payload"]?.fields)
        fields["routine_id"] = .string(server.routine)
        server.edition = .object(fields)
        let validate: RoutineLibrary.Validator = { bytes, _, _, channel, _, _ in
            _ = try RoutineDefinition.fromEditionPayload(CoreJSON.parse(bytes), channelId: channel)
        }
        let library = try await runtime.routineLibrary(validate: validate)
        let proposal = try XCTUnwrap(library.proposals.values.first)

        try await runtime.publishRoutineEditionDeclaration(proposal)
        let published = try XCTUnwrap(server.declaration)
        let parsed = try CoreJSON.parse(Data(published.utf8))
        XCTAssertEqual(parsed["routine_id"]?.text, server.routine)
        XCTAssertEqual(parsed["version_id"]?.text, proposal.version)
        XCTAssertEqual(parsed["owner_proof"]?["kind"]?.number, 27187)

        // Calling again for the same edition is idempotent and does not re-insert.
        try await runtime.publishRoutineEditionDeclaration(proposal)
        XCTAssertEqual(server.declaration, published)
    }
}
