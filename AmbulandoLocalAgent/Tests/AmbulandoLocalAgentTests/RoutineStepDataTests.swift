import RoutineStorage
import Foundation
import XCTest
@testable import AmbulandoLocalAgent

private func stepId() -> String { UUID().uuidString.lowercased() }

/// In-memory host fixture enforcing attempt invariants:
/// active-attempt agent binding, optimistic `expected_revision` CAS, upstream read checks,
/// closed-attempt fencing, and durability across completion/failure (up to 512 KiB).
actor StepDataServerFixture: RoutineStepDataClient {
    private let onRepair: (@Sendable () async throws -> Void)?

    init(onRepair: (@Sendable () async throws -> Void)? = nil) {
        self.onRepair = onRepair
    }

    func writeConfidence(occurrence: String, step: String, agent: String, turn: Int) throws {
        let attempt = try XCTUnwrap(attempts["\(occurrence):\(step)"]?.last)
        _ = try agentWrite(occurrence: occurrence, stepKey: step, attemptID: attempt.attemptID,
                           agentNpub: agent, expectedRevision: turn - 1, value: ["confidence": turn == 1 ? 150 : 75])
    }

    func exchangeStepData(_ request: Data, writer: String) async throws -> Data {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? RoutineObject)
        let run = try XCTUnwrap(body["occurrence_id"] as? String)
        let step = try XCTUnwrap(body["step_key"] as? String)
        let rev = try agentWrite(occurrence: run, stepKey: step, attemptID: XCTUnwrap(body["attempt_id"] as? String),
            agentNpub: writer, expectedRevision: XCTUnwrap(body["expected_revision"] as? Int), value: XCTUnwrap(body["data"]))
        let saved = try await readStepData(occurrence: run, stepKey: step)
        return try JSONSerialization.data(withJSONObject: ["ok": true, "revision": rev, "data_sha256": saved.dataSHA256 ?? ""] as RoutineObject)
    }

    struct Attempt {
        let attemptID: String
        let attemptNo: Int
        let stepKey: String
        let agentNpub: String
        let upstreamSteps: [String]
        var state: String
        let repairOnly: Bool
    }
    struct Revision {
        let revision: Int
        let attemptID: String
        let attemptNo: Int
        let writerNpub: String
        let data: Data
        let sha256: String
    }

    var attempts: [String: [Attempt]] = [:] // key: "\(occurrence):\(stepKey)"
    var revisions: [String: [Revision]] = [:]
    var allAttemptsByID: [String: Attempt] = [:]

    func openAttempt(occurrence: String, stepKey: String, agentNpub: String,
                     upstreamSteps: [String], repairOnly: Bool) async throws -> RoutineStepDataAttempt {
        let k = "\(occurrence):\(stepKey)"
        var list = attempts[k] ?? []
        for idx in list.indices where list[idx].state == "active" {
            list[idx].state = "superseded"
            allAttemptsByID[list[idx].attemptID] = list[idx]
        }
        let nextNo = (list.map(\.attemptNo).max() ?? 0) + 1
        let attempt = Attempt(
            attemptID: stepId(),
            attemptNo: nextNo,
            stepKey: stepKey,
            agentNpub: agentNpub,
            upstreamSteps: upstreamSteps,
            state: "active",
            repairOnly: repairOnly
        )
        list.append(attempt)
        attempts[k] = list
        allAttemptsByID[attempt.attemptID] = attempt
        if repairOnly { try await onRepair?() }
        let curRev = revisions[k]?.last?.revision ?? 0
        return RoutineStepDataAttempt(
            attemptID: attempt.attemptID,
            attemptNo: attempt.attemptNo,
            stepKey: stepKey,
            agentNpub: agentNpub,
            upstreamSteps: upstreamSteps,
            state: "active",
            repairOnly: repairOnly,
            currentRevision: curRev
        )
    }

    func closeAttempt(occurrence: String, stepKey: String, attemptID: String, state: String) async throws {
        let k = "\(occurrence):\(stepKey)"
        guard var list = attempts[k], let idx = list.firstIndex(where: { $0.attemptID == attemptID }) else {
            throw RoutineError.unsupportedAuthority
        }
        list[idx].state = state
        attempts[k] = list
        allAttemptsByID[attemptID] = list[idx]
    }

    func agentWrite(occurrence: String, stepKey: String, attemptID: String, agentNpub: String,
                    expectedRevision: Int, value: Any) throws -> Int {
        guard let att = allAttemptsByID[attemptID],
              att.stepKey == stepKey, att.agentNpub == agentNpub, att.state == "active"
        else { throw RoutineError.unsupportedAuthority }
        let k = "\(occurrence):\(stepKey)"
        let cur = revisions[k]?.last?.revision ?? 0
        guard cur == expectedRevision else { throw RoutineError.staleVersion }
        let canonical = try routineJSON(value)
        let bytes = Data(canonical.utf8)
        guard bytes.count <= 524_288 else { throw RoutineError.invalidResult }
        let next = cur + 1
        let rev = Revision(
            revision: next,
            attemptID: attemptID,
            attemptNo: att.attemptNo,
            writerNpub: agentNpub,
            data: bytes,
            sha256: SHA256Hex.of(bytes)
        )
        revisions[k, default: []].append(rev)
        return next
    }

    func agentRead(occurrence: String, stepKey: String, attemptID: String, agentNpub: String) throws -> RoutineStepDataRecord {
        guard let att = allAttemptsByID[attemptID],
              att.agentNpub == agentNpub, att.state == "active",
              stepKey == att.stepKey || att.upstreamSteps.contains(stepKey)
        else { throw RoutineError.unsupportedAuthority }
        return try readSync(occurrence: occurrence, stepKey: stepKey)
    }

    func readStepData(occurrence: String, stepKey: String) async throws -> RoutineStepDataRecord {
        try readSync(occurrence: occurrence, stepKey: stepKey)
    }

    private func readSync(occurrence: String, stepKey: String) throws -> RoutineStepDataRecord {
        let k = "\(occurrence):\(stepKey)"
        guard let latest = revisions[k]?.last else {
            let lastAtt = attempts[k]?.last
            return RoutineStepDataRecord(
                found: false, revision: 0,
                attemptID: lastAtt?.attemptID, attemptNo: lastAtt?.attemptNo,
                attemptState: lastAtt?.state, writerNpub: nil,
                data: Data("null".utf8), dataSHA256: nil, sizeBytes: 0, recordedAt: nil
            )
        }
        let attState = allAttemptsByID[latest.attemptID]?.state
        return RoutineStepDataRecord(
            found: true,
            revision: latest.revision,
            attemptID: latest.attemptID,
            attemptNo: latest.attemptNo,
            attemptState: attState,
            writerNpub: latest.writerNpub,
            data: latest.data,
            dataSHA256: latest.sha256,
            sizeBytes: latest.data.count,
            recordedAt: "2026-12-21T05:00:00Z"
        )
    }

    func revisionCount(occurrence: String, stepKey: String) -> Int {
        revisions["\(occurrence):\(stepKey)"]?.count ?? 0
    }

    func attemptStates(occurrence: String, stepKey: String) -> [String] {
        (attempts["\(occurrence):\(stepKey)"] ?? []).map(\.state)
    }
}

/// Minimal in-memory execution ledger for two-agent extract/rank E2E tests.
private actor TwoAgentLedgerServer {
    let scope: RoutineAuthority
    let executor: String
    let occurrence = stepId()
    let assignment = stepId()
    var claimID: String?
    var completionID: String?
    var admittedSourceID: String?
    var storedSummary: RoutineObject?
    var storedInlineBytes: Data?

    init(scope: RoutineAuthority) {
        self.scope = scope
        self.executor = scope.binding
    }

    var pins: [String: String] {
        [
            "channel_id": scope.channel, "binding_id": scope.binding, "subject_id": scope.routine,
            "subject_field": "routine_id", "family": "routine_decisions", "decision_id": scope.decision,
            "version_id": scope.edition, "grant_id": scope.grant, "payload_sha256": scope.snapshot,
        ]
    }

    func query(_ action: LedgerQuery) throws -> Data {
        let (_, body) = try action.request(scope)
        let req = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? RoutineObject)
        let reply: RoutineObject
        switch action {
        case .binding:
            reply = [
                "action": "enroll", "channel_id": scope.channel, "binding_id": scope.binding,
                "executor_id": executor, "public_key": scope.installation,
                "device_suite": scope.suite, "verified_fingerprint": scope.fingerprint,
            ]
        case .inspect:
            var intent: RoutineObject = pins
            if completionID != nil {
                intent["action"] = "complete"
                intent["occurrence_id"] = occurrence
                reply = ["head": ["id": completionID!, "intent": intent]]
            } else if let claimID {
                intent["action"] = "claim"
                intent["occurrence_id"] = occurrence
                reply = ["head": ["id": claimID, "intent": intent]]
            } else {
                intent["action"] = "assign"
                reply = ["head": ["id": assignment, "intent": intent]]
            }
        case .pending:
            reply = ["pending": []]
        case .admit:
            admittedSourceID = req["source_id"] as? String
            reply = ["occurrence_id": occurrence]
        case .read:
            var receipt: RoutineObject = [
                "admission": [
                    "workspace_id": scope.workspace, "app_npub": scope.app, "channel_id": scope.channel,
                    "subject_id": scope.routine, "version_id": scope.edition, "decision_id": scope.decision,
                    "trigger_key": "manual", "kind": "manual", "source_id": admittedSourceID ?? occurrence,
                    "occurrence_id": occurrence, "inputs": ["transcript": "02:10 Last Train. 18:40 Night Bakers."],
                ],
                "claim_id": claimID as Any,
                "start_id": claimID as Any,
                "completion": completionID as Any,
            ]
            if let completionID, let storedSummary, let storedInlineBytes {
                var intent: RoutineObject = pins
                intent["action"] = "complete"
                intent["occurrence_id"] = occurrence
                intent["result_sha256"] = SHA256Hex.of(storedInlineBytes)
                receipt["completion"] = completionID
                receipt["intent"] = intent
                receipt["result"] = storedSummary
            }
            reply = receipt
        case .prepareChat:
            reply = ["message_id": stepId()]
        }
        return Data(try routineJSON(reply).utf8)
    }

    func transition(_ consent: RoutineConsent, _ head: RoutineAuthority.Head, _ inline: Data?) throws -> Data {
        switch consent.operation {
        case .claim:
            let id = stepId()
            claimID = id
            return Data(try routineJSON(["id": id]).utf8)
        case .complete:
            guard let inline, inline.count <= 65536,
                  let obj = try JSONSerialization.jsonObject(with: inline) as? RoutineObject
            else { throw RoutineError.invalidResult }
            storedInlineBytes = inline
            storedSummary = obj
            let id = stepId()
            completionID = id
            return Data(try routineJSON(["id": id]).utf8)
        default:
            throw RoutineError.unsupportedAuthority
        }
    }
}

final class RoutineStepDataTests: XCTestCase {
    private func makeEngine(mode: ProviderMode = .byoCLISDK, dir: URL, store: InMemorySecretStore,
                            bridge: HostLaunchBridge) async throws -> (LocalAgentHostEngine, WorkspaceEnrollmentBinding) {
        let engine = try LocalAgentHostEngine(
            privateRoot: dir.appendingPathComponent("agent-\(stepId())"),
            secretStore: store,
            agentKey: stepId()
        )
        await engine.useBridge(bridge)
        try await engine.setProviderConfig(.init(
            mode: mode,
            modelId: mode == .byoCLISDK ? "cli" : "test/model",
            cliKind: mode == .byoCLISDK ? .claudeCode : nil
        ))
        try engine.db.setDesiredState(.enabled)
        let binding = WorkspaceEnrollmentBinding(
            id: stepId(),
            origin: "https://fixture.invalid",
            workspaceId: stepId(),
            appNpub: NostrKeys.npub(publicKeyHex: String(repeating: "a", count: 64))!,
            agentNpub: engine.identity.npub,
            trustedAuthors: [NostrKeys.npub(publicKeyHex: String(repeating: "b", count: 64))!],
            enabled: true
        )
        try engine.db.saveBinding(binding)
        return (engine, binding)
    }

    func testChatAndStepAuthoringToolsRespectLifetimeAndBinding() async throws {
        let root = try shortTempDir("tools")
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, binding) = try await makeEngine(mode: .byoOpenRouter, dir: root,
            store: InMemorySecretStore(), bridge: HostLaunchBridge())
        let channel = stepId()
        let active = LockedBox(true)
        let tools = await engine.boundRoutineTools(binding, channel: channel) { active.get() }
        let draft: RoutineObject = ["name": "Check", "summary": "Summary", "device": stepId(),
            "inputs": [], "outputs": ["answer": "ask.result"],
            "steps": [["key": "ask", "title": "Ask", "prompt": "Review", "dependencies": [],
                       "permissions": [], "inputs": [:]] as RoutineObject]]
        let result = try await tools("routine_validate", draft)
        XCTAssertTrue(result.contains("valid"))
        active.set(false)
        do { _ = try await tools("routine_validate", draft); XCTFail() }
        catch RoutineError.unsupportedAuthority {}
        active.set(true)
        var revoked = binding
        revoked.enabled = false
        try engine.db.saveBinding(revoked)
        do { _ = try await tools("routine_validate", draft); XCTFail() }
        catch RoutineError.unsupportedAuthority {}
    }

    func testReviewedStructuredStorageProfiles() throws {
        for (version, digest) in RoutineTool.storages {
            let profile = DeviceManifestTests().profile(storage: version, storageSha: digest)
            try RoutineTool.verifyProfile(profile)
            if ["8", "9"].contains(version) {
                try RoutineTool.verifyProfile(profile, requireStepData: true)
            } else {
                XCTAssertThrowsError(try RoutineTool.verifyProfile(profile, requireStepData: true))
            }
        }
        let mismatch = DeviceManifestTests().profile(storage: "9", storageSha: StepChunks.digest)
        XCTAssertThrowsError(try RoutineTool.verifyProfile(mismatch, requireStepData: true)) {
            XCTAssertEqual($0 as? RoutineError, .storageUnavailable)
        }
    }

    func testExpectedDataValidationAndNestedSchema() throws {
        // 1. Variable form mode: text, number, percentage (0..100), list of strings
        let fieldsExpected = RoutineExpectedData(
            mode: .fields,
            fields: [
                .init(key: "ideas", label: "Ideas", type: .list, required: true),
                .init(key: "recommendation", label: "Recommendation", type: .text, required: true),
                .init(key: "confidence", label: "Confidence", type: .percentage, required: true),
                .init(key: "episode_count", label: "Episode count", type: .number, required: true),
            ],
            validate: true,
            repairAttempts: 1
        )
        try fieldsExpected.validateDefinition()

        let valid: RoutineObject = [
            "ideas": ["Last Train", "Night Bakers"],
            "recommendation": "Last Train",
            "confidence": 85,
            "episode_count": 2,
        ]
        XCTAssertTrue(try RoutineSchemaValidator.validate(data: valid, against: fieldsExpected).isEmpty)

        // Missing confidence, invalid percentage > 100, non-string list item
        let invalid: RoutineObject = [
            "ideas": ["Last Train", 42],
            "recommendation": "Last Train",
            "confidence": 120,
        ]
        let errs = try RoutineSchemaValidator.validate(data: invalid, against: fieldsExpected)
        XCTAssertTrue(errs.contains(where: { $0.path == "$.episode_count" && $0.code == "required" }))
        XCTAssertTrue(errs.contains(where: { $0.path == "$.confidence" && $0.code == "maximum" }))
        XCTAssertTrue(errs.contains(where: { $0.path == "$.ideas[1]" && $0.code == "type_mismatch" }))

        // Missing step data entirely
        let missing = try RoutineSchemaValidator.validate(data: nil, against: fieldsExpected)
        XCTAssertEqual(missing.first?.code, "missing_step_data")

        // 2. Advanced nested schema mode (array of objects + additionalProperties: false)
        let nestedSchema = try RoutineJSONValue(any: [
            "type": "object",
            "additionalProperties": false,
            "required": ["winner", "ranked"],
            "properties": [
                "winner": ["type": "string"],
                "ranked": [
                    "type": "array",
                    "minItems": 1,
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["title", "score"],
                        "properties": [
                            "title": ["type": "string"],
                            "score": ["type": "number", "minimum": 0, "maximum": 100],
                        ],
                    ],
                ],
            ],
        ])
        let advancedExpected = RoutineExpectedData(mode: .advanced, schema: nestedSchema, validate: true, repairAttempts: 1)
        try advancedExpected.validateDefinition()

        let nestedValid: RoutineObject = [
            "winner": "Last Train",
            "ranked": [
                ["title": "Last Train", "score": 92],
                ["title": "Night Bakers", "score": 78],
            ],
        ]
        XCTAssertTrue(try RoutineSchemaValidator.validate(data: nestedValid, against: advancedExpected).isEmpty)

        let nestedBad: RoutineObject = [
            "winner": "Last Train",
            "ranked": [
                ["title": "Last Train", "score": 92, "extra": true],
                ["title": "Night Bakers", "score": -5],
            ],
        ]
        let nestedErrs = try RoutineSchemaValidator.validate(data: nestedBad, against: advancedExpected)
        XCTAssertTrue(nestedErrs.contains(where: { $0.path == "$.ranked[0].extra" && $0.code == "additional_property" }))
        XCTAssertTrue(nestedErrs.contains(where: { $0.path == "$.ranked[1].score" && $0.code == "minimum" }))

        // 3. RoutinePlan rejects expected_data on apple_on_device
        let agentNpub = NostrKeys.npub(publicKeyHex: String(repeating: "c", count: 64))!
        let badDraft = RoutineDraft(
            base: nil, name: "Bad On Device", summary: "Cannot use expected_data on apple_on_device",
            device: stepId(), inputs: [], outputs: [:],
            steps: [.init(key: "s1", title: "Step 1", prompt: "Go", dependencies: [], permissions: [],
                          inputs: [:], agent: agentNpub, provider: "apple_on_device", expectedData: fieldsExpected)]
        )
        XCTAssertThrowsError(try RoutinePlan(badDraft, channel: stepId(), agent: agentNpub, proposed: true))
    }

    private func shortTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func testRequiredNullAndInvertedBounds() throws {
        for (kind, suffix) in [("string", "Length"), ("array", "Items")] {
            XCTAssertThrowsError(try RoutineExpectedData.validateSchemaNode(.object([
                "type": .string(kind), "min" + suffix: .int(3), "max" + suffix: .int(2)])))
        }
        let expected = try RoutineExpectedData.parse(from: ["mode": "advanced", "validate": true,
            "schema": ["type": "object", "required": ["x"], "properties": ["x": ["type": "null"]]]] as RoutineObject)
        XCTAssertTrue(try RoutineSchemaValidator.validate(data: ["x": NSNull()], against: expected).isEmpty)
        XCTAssertEqual(try RoutineSchemaValidator.validate(data: RoutineObject(), against: expected).count, 1)
    }

    func testStructuredBatchesSavedWithoutCLI() async throws {
        let root = try shortTempDir("pi")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemorySecretStore()
        let bridge = HostLaunchBridge()
        let (cliEngine, binding) = try await makeEngine(mode: .byoOpenRouter, dir: root, store: store, bridge: bridge)
        let stepServer = StepDataServerFixture()
        let occ = stepId()
        let scope = RoutineAuthority(
            origin: binding.origin, service: NostrKeys.npub(publicKeyHex: String(repeating: "d", count: 64))!,
            workspace: binding.workspaceId, app: binding.appNpub, channel: stepId(),
            owner: binding.trustedAuthors[0], executor: cliEngine.identity.npub,
            installation: String(repeating: "e", count: 64), suite: RoutineMachine.suite,
            fingerprint: String(repeating: "f", count: 64), routine: stepId(),
            binding: stepId(), decision: stepId(), edition: stepId(), grant: stepId(),
            snapshot: String(repeating: "1", count: 64), workspaceDevice: true
        )
        let batches = RoutineExpectedData(mode: .fields, fields: [.init(key: "batches", type: .list)], validate: true)
        let first = try await cliEngine.routineAgent("Extract", inputs: Data("{}".utf8), binding: binding,
            routineScope: scope, stepKey: "extract", occurrence: occ, expectedData: batches, stepDataClient: stepServer,
            piStepRunner: { prompt in
                XCTAssertTrue(prompt.contains("batches"))
                return try routineAgentResult(Data(#"{"result":"OK","data":{"batches":["one"]}}"#.utf8))
            })
        XCTAssertEqual(first.stepDataRef?.revision, 1)
        XCTAssertEqual(first.data, Data(#"{"batches":["one"]}"#.utf8))
        let states = await stepServer.attemptStates(occurrence: occ, stepKey: "extract")
        XCTAssertEqual(states, ["succeeded"])
    }

    func testPiStructuredAnswerAndRepair() async throws {
        try await exercisePiRepair(deny: false)
        try await exercisePiRepair(deny: true)
    }

    private func exercisePiRepair(deny: Bool) async throws {
        let root = try shortTempDir("pi")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemorySecretStore()
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: root, store: store)
        defer { bridge.stop() }
        let (cliEngine, original) = try await makeEngine(mode: .byoOpenRouter, dir: root, store: store, bridge: bridge)
        let stepServer = StepDataServerFixture()
        let occ = stepId()
        let calls = LockedCounter()
        let server = try LocalHTTPTestServer { req in
            if req.pathAndQuery == "/chat/completions" {
                let initial = calls.increment() == 1
                if initial {
                    let text = #"{"result":"First answer","data":{"confidence":150}}"#
                    return RoutineSandboxTests.finalTurn(text)
                }
                let args = #"{"data":{"confidence":75}}"#
                let call = ["type": "function", "function": ["name": deny && !initial ? "bash" : "save_step_data", "arguments": args]] as RoutineObject
                return .json(200, ["choices": [["finish_reason": "tool_calls", "message": ["tool_calls": [call]]]]])
            }
            return .json(404, [:])
        }
        var binding = original
        binding.origin = server.baseURL
        try cliEngine.db.saveBinding(binding)
        try await cliEngine.setProviderConfig(.init(mode: .byoOpenRouter, modelId: "test/model", openRouterBaseURL: server.baseURL))
        try await cliEngine.setOpenRouterAPIKey("fixture")
        let expected = RoutineExpectedData(
            mode: .fields,
            fields: [.init(key: "confidence", label: "Confidence", type: .percentage, required: true)],
            validate: true,
            repairAttempts: 1
        )
        let scope = RoutineAuthority(
            origin: binding.origin, service: NostrKeys.npub(publicKeyHex: String(repeating: "d", count: 64))!,
            workspace: binding.workspaceId, app: binding.appNpub, channel: stepId(),
            owner: binding.trustedAuthors[0], executor: cliEngine.identity.npub,
            installation: String(repeating: "e", count: 64), suite: RoutineMachine.suite,
            fingerprint: String(repeating: "f", count: 64), routine: stepId(),
            binding: stepId(), decision: stepId(), edition: stepId(), grant: stepId(),
            snapshot: String(repeating: "1", count: 64), workspaceDevice: true
        )
        guard PiDurablePaths.locateDefault(hostPrivateRoot: root) != nil else { throw XCTSkip("Requires Pi runtime") }
        do {
            let result = try await cliEngine.routineAgent("Extract", inputs: Data("{}".utf8), binding: binding,
                routineScope: scope, stepKey: "score", occurrence: occ, expectedData: expected, stepDataClient: stepServer)
            XCTAssertFalse(deny)
            XCTAssertEqual(result.result, "First answer")
            XCTAssertEqual(result.stepDataRef?.revision, 2)
        } catch let failure as RoutineStepFailure where deny {
            XCTAssertTrue(failure.repairAttempted)
            XCTAssertEqual(failure.partial, "First answer")
            XCTAssertEqual(failure.stepDataRef?.revision, 1)
            XCTAssertEqual(failure.partialData, Data(#"{"confidence":150}"#.utf8))
        }
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(server.requests.count, 2)
        let states = await stepServer.attemptStates(occurrence: occ, stepKey: "score")
        XCTAssertEqual(states, ["failed", deny ? "failed" : "succeeded"])
    }

    func testHostBridgeRepairOnlyRestrictsNonStepDataWrites() throws {
        let root = try shortTempDir("br")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = InMemorySecretStore()
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: store, service: "test.bridge.\(stepId())", account: "agent")
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: root, store: store)
        defer { bridge.stop() }

        let ws = stepId()
        let ch = stepId()
        let app = NostrKeys.npub(publicKeyHex: String(repeating: "a", count: 64))!
        let routineID = stepId()
        let occID = stepId()
        let attemptID = stepId()
        let ctx = HostBridgeContext(
            origin: "https://fixture.invalid",
            workspace_id: ws,
            app_npub: app,
            channel_id: ch,
            job_id: stepId(),
            job_kind: "routine",
            routine_id: routineID,
            occurrence_id: occID,
            step_key: "extract_ideas",
            attempt_id: attemptID,
            attempt_no: 2,
            upstream_steps: ["seed"],
            repair_only: true
        )
        let policy = AgentSigningPolicy(allowedNStackOrigins: ["https://fixture.invalid"], allowedWorkspaces: [ws])
        let lease = try XCTUnwrap(bridge.open(context: ctx, agentId: "a1", agentNpub: identity.npub,
                                              sign: .init(identity: identity, policy: policy), authorized: { true }))
        defer { lease.close() }
        lease.attach(pid: getpid())
        let token = try XCTUnwrap(lease.environment["AMBULANDO_HOST_SESSION"])
        let now = Int(Date().timeIntervalSince1970)
        let body: RoutineObject = ["action": "write", "attempt_id": attemptID, "channel_id": ch,
            "subject_id": routineID, "occurrence_id": occID, "step_key": "extract_ideas",
            "expected_revision": 0, "data": ["confidence": 85.1]]
        let bytes = try JSONSerialization.data(withJSONObject: body)
        let bodyHash = SHA256Hex.of(bytes)
        var ordinary = ctx
        ordinary.repair_only = nil
        let normal = try XCTUnwrap(bridge.open(context: ordinary, agentId: "a1", agentNpub: identity.npub,
            sign: .init(identity: identity, policy: policy), authorized: { true }))
        defer { normal.close() }
        normal.attach(pid: getpid())
        let normalToken = try XCTUnwrap(normal.environment["AMBULANDO_HOST_SESSION"])
        func signs(_ session: String, _ path: String, _ data: Data?, digest: String? = nil) -> Bool {
            var request: RoutineObject = ["v": 1, "session": session, "op": "sign_nip98",
                "method": "POST", "url": "https://fixture.invalid/api/v5/workspaces/\(ws)/apps/\(app)/" + path,
                "body_sha256": digest ?? data.map { SHA256Hex.of($0) } ?? bodyHash, "created_at": now]
            request["body_base64"] = data?.base64EncodedString()
            return bridge.respond(to: request, peerUID: geteuid(), peerPID: getpid())["ok"] as? Bool == true
        }
        for session in [token, normalToken] {
            let route = "execution/step-data"
            XCTAssertFalse(signs(session, route, bytes))
            XCTAssertFalse(signs(session, "batch", bytes))
            XCTAssertFalse(signs(session, route, nil))
            XCTAssertFalse(signs(session, route, bytes, digest: SHA256Hex.of(Data())))
            for field in ["channel_id", "attempt_id", "occurrence_id", "subject_id", "step_key", "action"] {
                var changed = body
                changed[field] = stepId()
                XCTAssertFalse(signs(session, route, try JSONSerialization.data(withJSONObject: changed)))
            }
            let duplicate = Data("{\"action\":\"list\",".utf8) + bytes.dropFirst()
            XCTAssertFalse(signs(session, route, duplicate))
        }

        // 1. hello exposes routine execution context & repair_only
        let hello = bridge.respond(to: ["v": 1, "session": token, "op": "hello"], peerUID: geteuid(), peerPID: getpid())
        XCTAssertEqual(hello["ok"] as? Bool, true)
        let returnedCtx = try XCTUnwrap(hello["context"] as? [String: Any])
        XCTAssertEqual(returnedCtx["job_kind"] as? String, "routine")
        XCTAssertEqual(returnedCtx["occurrence_id"] as? String, occID)
        XCTAssertEqual(returnedCtx["attempt_id"] as? String, attemptID)
        XCTAssertEqual(returnedCtx["repair_only"] as? Bool, true)

        // 2. sign_nip98 DENIES POST .../execution/step-data during repair
        let stepDataRes = bridge.respond(to: [
            "body_base64": bytes.base64EncodedString(),
            "v": 1, "session": token, "op": "sign_nip98",
            "method": "POST",
            "url": "https://fixture.invalid/api/v5/workspaces/\(ws)/apps/\(app)/execution/step-data",
            "body_sha256": bodyHash,
            "created_at": now,
        ], peerUID: geteuid(), peerPID: getpid())
        XCTAssertEqual(stepDataRes["ok"] as? Bool, false)

        // 3. sign_nip98 DENIES chat/task writes during repair
        let chatWriteRes = bridge.respond(to: [
            "v": 1, "session": token, "op": "sign_nip98",
            "method": "POST",
            "url": "https://fixture.invalid/api/v4/flightdeck-pg/workspaces/\(ws)/channels/\(ch)/messages",
            "body_sha256": bodyHash,
            "created_at": now,
        ], peerUID: geteuid(), peerPID: getpid())
        XCTAssertEqual(chatWriteRes["ok"] as? Bool, false)
        XCTAssertEqual(chatWriteRes["code"] as? String, "operation_denied")

        // 4. sign_message DENIES during repair
        let msgRes = bridge.respond(to: [
            "v": 1, "session": token, "op": "sign_message",
            "workspace_id": ws, "channel_id": ch, "body": "sneaky post", "created_at": now,
        ], peerUID: geteuid(), peerPID: getpid())
        XCTAssertEqual(msgRes["ok"] as? Bool, false)
        XCTAssertEqual(msgRes["code"] as? String, "operation_denied")
    }

    func testTwoAgentExtractAndRankEndToEndWithRepairAndLargePayload() async throws {
        let root = try shortTempDir("ta")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = InMemorySecretStore()
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: root, store: store)
        defer { bridge.stop() }

        let (engine1, binding1) = try await makeEngine(mode: .byoCLISDK, dir: root, store: store, bridge: bridge)
        let (engine2, rawBinding2) = try await makeEngine(mode: .byoCLISDK, dir: root, store: store, bridge: bridge)
        // Put both agents on the exact same workspace & app
        let binding2 = WorkspaceEnrollmentBinding(
            id: rawBinding2.id, origin: binding1.origin, workspaceId: binding1.workspaceId,
            appNpub: binding1.appNpub,
            agentNpub: engine2.identity.npub, trustedAuthors: binding1.trustedAuthors, enabled: true
        )
        try engine2.db.saveBinding(binding2)

        let machine = try RoutineMachine(store: store)
        let device = stepId()
        let channel = stepId()
        let owner = binding1.trustedAuthors[0]
        let service = NostrKeys.npub(publicKeyHex: String(repeating: "d", count: 64))!

        let extractExpected = RoutineExpectedData(
            mode: .fields,
            fields: [
                .init(key: "ideas", label: "Ideas", type: .list, required: true),
                .init(key: "recommendation", label: "Recommendation", type: .text, required: true),
                .init(key: "confidence", label: "Confidence", type: .percentage, required: true),
                .init(key: "episode_count", label: "Episode count", type: .number, required: true),
            ],
            validate: true,
            repairAttempts: 1
        )
        let rankSchema = try RoutineJSONValue(any: [
            "type": "object",
            "required": ["winner", "ranked"],
            "properties": [
                "winner": ["type": "string"],
                "ranked": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "required": ["title", "score"],
                        "properties": [
                            "title": ["type": "string"],
                            "score": ["type": "number", "minimum": 0, "maximum": 100],
                        ],
                    ],
                ],
            ],
        ])
        let rankExpected = RoutineExpectedData(mode: .advanced, schema: rankSchema, validate: true, repairAttempts: 1)

        let draft = RoutineDraft(
            base: nil,
            name: "Podcast ideas",
            summary: "Extract podcast ideas then rank them",
            device: device,
            inputs: ["transcript"],
            outputs: ["ranking": "rank_ideas.data"],
            steps: [
                .init(key: "extract_ideas", title: "Extract ideas",
                      prompt: "Pitch two podcast episodes from the transcript and recommend one.",
                      dependencies: [], permissions: [], inputs: ["transcript": "input.transcript"],
                      agent: engine1.identity.npub, expectedData: extractExpected),
                .init(key: "rank_ideas", title: "Rank ideas",
                      prompt: "Retrieve the extracted ideas and rank them.",
                      dependencies: ["extract_ideas"], permissions: [], inputs: [:],
                      agent: engine2.identity.npub, expectedData: rankExpected),
            ]
        )
        let plan = try RoutinePlan(draft, channel: channel, agent: engine1.identity.npub, proposed: true)
        let editionBytes = Data(try routineJSON(plan.payload()).utf8)
        let digest = try plan.digest()

        let scope = RoutineAuthority(
            origin: binding1.origin, service: service, workspace: binding1.workspaceId,
            app: binding1.appNpub, channel: channel, owner: owner, executor: engine1.identity.npub,
            installation: machine.publicKey, suite: RoutineMachine.suite, fingerprint: machine.fingerprint,
            routine: plan.routine, binding: device, decision: stepId(), edition: plan.version,
            grant: plan.version, snapshot: digest, workspaceDevice: true
        )
        let review = RoutineReview(
            authority: scope, device: device, creator: stepId(), reviewer: stepId(), grantee: stepId(),
            version: plan.version, grant: plan.version, digest: digest, supported: []
        )

        let stepServer = StepDataServerFixture()
        let ledgerServer = TwoAgentLedgerServer(scope: scope)
        let ledger = RoutineLedger(
            scope: scope, executorID: ledgerServer.executor,
            query: { try await ledgerServer.query($0) },
            transition: { try await ledgerServer.transition($0, $1, $2) }
        )

        let canonical = #"{"confidence":85.1,"score":0.3,"x":1e-7}"#
        XCTAssertEqual(try RoutineDataStore.canonicalPayload(Data(("{\"data\":" + canonical + "}").utf8)), Data(canonical.utf8))
        let batch = try StepChunks.batch(channel: scope.channel, subject: scope.routine, occurrence: ledgerServer.occurrence,
            step: "extract_ideas", attempt: stepId(), revision: 1, bytes: Data(canonical.utf8))
        let chunks = try XCTUnwrap(batch["ops"] as? [RoutineObject])
        let saved = try StepChunks.decode(chunks, channel: scope.channel, subject: scope.routine,
            occurrence: ledgerServer.occurrence, step: "extract_ideas")
        XCTAssertEqual(saved.first?.bytes, Data(canonical.utf8))
        XCTAssertThrowsError(try StepChunks.decode(chunks + chunks, channel: scope.channel, subject: scope.routine,
            occurrence: ledgerServer.occurrence, step: "extract_ideas"))
        XCTAssertThrowsError(try StepChunks.decode(chunks, channel: scope.channel, subject: scope.routine,
            occurrence: stepId(), step: "extract_ideas"))

        let largeNotes = String(repeating: "podcast-transcript-detail-", count: 3200) // ~83 KiB (> 64 KiB!)
        let agent1Turns = LockedCounter()
        let seenRepairWriteFolders = LockedBox<[String]?>(nil)

        let driver = LedgerRoutineDriver(
            ledger: ledger,
            authority: { review },
            stepAgent: { step, agentNpub, data, occurrence, _, upstreamSteps in
                if step.key == "extract_ideas" {
                    XCTAssertEqual(agentNpub, engine1.identity.npub)
                    XCTAssertEqual(upstreamSteps, [])
                    return try await engine1.routineAgent(
                        step.prompt, inputs: data, binding: binding1, routineScope: scope,
                        stepKey: step.key, occurrence: occurrence, upstreamSteps: upstreamSteps,
                        expectedData: step.expectedData, stepDataClient: stepServer,
                        cliStepRunner: { promptText, writeFolders, lease in
                            let turn = agent1Turns.increment()
                            // Must reference Ambulando CLI, NEVER NStack CLI!
                            XCTAssertTrue(promptText.contains("ambulando routines step-data set"))
                            XCTAssertFalse(promptText.localizedCaseInsensitiveContains("nstack cli"))
                            let token = try XCTUnwrap(lease?.environment["AMBULANDO_HOST_SESSION"])
                            lease?.attach(pid: getpid())
                            let hello = bridge.respond(to: ["v": 1, "session": token, "op": "hello"], peerUID: geteuid(), peerPID: getpid())
                            let ctx = try XCTUnwrap(hello["context"] as? [String: Any])
                            let attemptID = try XCTUnwrap(ctx["attempt_id"] as? String)

                            if turn == 1 {
                                XCTAssertEqual(ctx["attempt_no"] as? Int, 1)
                                XCTAssertNil(ctx["repair_only"])
                                // Save >64 KiB JSON missing required `confidence` to trigger ONE restricted repair!
                                let rev = try await stepServer.agentWrite(
                                    occurrence: occurrence, stepKey: "extract_ideas",
                                    attemptID: attemptID, agentNpub: engine1.identity.npub,
                                    expectedRevision: 0,
                                    value: [
                                        "ideas": ["Last Train", "Night Bakers"],
                                        "recommendation": "Last Train",
                                        "episode_count": 2,
                                        "notes": largeNotes,
                                    ]
                                )
                                XCTAssertEqual(rev, 1)
                                return CLISDKRunOutput(status: "completed", text: "I'd record Last Train first. Night Bakers is my second pick.", exitCode: 0)
                            } else {
                                // Repair attempt 2: must be restricted (`repair_only: true`, empty writeFolders)
                                XCTAssertEqual(turn, 2)
                                XCTAssertEqual(ctx["attempt_no"] as? Int, 2)
                                XCTAssertEqual(ctx["repair_only"] as? Bool, true)
                                XCTAssertTrue(promptText.contains("$.confidence"))
                                seenRepairWriteFolders.set(writeFolders)
                                let rev = try await stepServer.agentWrite(
                                    occurrence: occurrence, stepKey: "extract_ideas",
                                    attemptID: attemptID, agentNpub: engine1.identity.npub,
                                    expectedRevision: 1,
                                    value: [
                                        "ideas": ["Last Train", "Night Bakers"],
                                        "recommendation": "Last Train",
                                        "confidence": 85,
                                        "episode_count": 2,
                                        "notes": largeNotes,
                                    ]
                                )
                                XCTAssertEqual(rev, 2)
                                return CLISDKRunOutput(status: "completed", text: "Added confidence=85 and saved.", exitCode: 0)
                            }
                        }
                    )
                } else {
                    XCTAssertEqual(step.key, "rank_ideas")
                    XCTAssertEqual(agentNpub, engine2.identity.npub)
                    XCTAssertEqual(upstreamSteps, ["extract_ideas"])
                    return try await engine2.routineAgent(
                        step.prompt, inputs: data, binding: binding2, routineScope: scope,
                        stepKey: step.key, occurrence: occurrence, upstreamSteps: upstreamSteps,
                        expectedData: step.expectedData, stepDataClient: stepServer,
                        cliStepRunner: { promptText, _, lease in
                            XCTAssertTrue(promptText.contains("ambulando routines step-data get --step extract_ideas"))
                            XCTAssertFalse(promptText.localizedCaseInsensitiveContains("nstack cli"))
                            let token = try XCTUnwrap(lease?.environment["AMBULANDO_HOST_SESSION"])
                            lease?.attach(pid: getpid())
                            let hello = bridge.respond(to: ["v": 1, "session": token, "op": "hello"], peerUID: geteuid(), peerPID: getpid())
                            let ctx = try XCTUnwrap(hello["context"] as? [String: Any])
                            let attemptID = try XCTUnwrap(ctx["attempt_id"] as? String)

                            // Agent 2 reads Agent 1's >64 KiB saved data via its active attempt!
                            let upstream = try await stepServer.agentRead(
                                occurrence: occurrence, stepKey: "extract_ideas",
                                attemptID: attemptID, agentNpub: engine2.identity.npub
                            )
                            XCTAssertTrue(upstream.found)
                            XCTAssertEqual(upstream.revision, 2)
                            XCTAssertGreaterThan(upstream.sizeBytes, 80_000)
                            let extracted = try XCTUnwrap(JSONSerialization.jsonObject(with: upstream.data) as? RoutineObject)
                            let ideas = try XCTUnwrap(extracted["ideas"] as? [String])
                            XCTAssertEqual(ideas, ["Last Train", "Night Bakers"])

                            // Agent 2 saves nested ranking schema!
                            let rev = try await stepServer.agentWrite(
                                occurrence: occurrence, stepKey: "rank_ideas",
                                attemptID: attemptID, agentNpub: engine2.identity.npub,
                                expectedRevision: 0,
                                value: [
                                    "winner": ideas[0],
                                    "ranked": [
                                        ["title": ideas[0], "score": 92],
                                        ["title": ideas[1], "score": 78],
                                    ],
                                ]
                            )
                            XCTAssertEqual(rev, 1)
                            return CLISDKRunOutput(status: "completed", text: "Ranked Last Train #1 (92) ahead of Night Bakers (78).", exitCode: 0)
                        }
                    )
                }
            }
        )

        let runInputs = Data(#"{"transcript":"02:10 Last Train. 18:40 Night Bakers."}"#.utf8)
        let failedServer = TwoAgentLedgerServer(scope: scope)
        let failedDriver = LedgerRoutineDriver(
            ledger: RoutineLedger(scope: scope, executorID: failedServer.executor,
                query: { try await failedServer.query($0) },
                transition: { try await failedServer.transition($0, $1, $2) }),
            authority: { review },
            stepAgent: { step, _, _, _, _, _ in
                let issue = RoutineStepValidationError(path: "$", code: "invalid", message: String(repeating: "x", count: 3000))
                throw RoutineStepFailure(step: step.key, code: "validation_failed", message: "Invalid data",
                    fatalAuthority: false, partial: "Initial answer", validationErrors: Array(repeating: issue, count: 500))
            })
        do {
            _ = try await ManualRoutine(pool: AgentCapacityPool(), driver: failedDriver, scope: scope, localDevice: device)
                .run(edition: editionBytes, occurrence: stepId(), inputs: runInputs)
            XCTFail("Expected validation failure")
        } catch let failure as RoutineStepFailure { XCTAssertEqual(failure.code, "validation_failed") }
        let failedBytes = await failedServer.storedInlineBytes
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(failedBytes)) as? RoutineObject)
        let failed = try XCTUnwrap((receipt["steps"] as? RoutineObject)?["extract_ideas"] as? RoutineObject)
        XCTAssertEqual(failed["validation_error_count"] as? Int, 500)
        XCTAssertEqual(failed["validation_errors_truncated"] as? Bool, true)
        XCTAssertNil(failed["validation_errors"])

        let finalOutputs = try await ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope, localDevice: device)
            .run(edition: editionBytes, occurrence: stepId(), inputs: runInputs)

        // Verify final outputs from Agent 2
        let finalObj = try XCTUnwrap(JSONSerialization.jsonObject(with: finalOutputs) as? RoutineObject)
        let ranking = try XCTUnwrap(finalObj["ranking"] as? RoutineObject)
        XCTAssertEqual(ranking["winner"] as? String, "Last Train")
        XCTAssertEqual(agent1Turns.value, 2)
        XCTAssertEqual(seenRepairWriteFolders.get(), [])

        // Verify >64 KiB summary trimming preserved durable NStack step_data pointer and prose!
        let occ = ledgerServer.occurrence
        let rawInlineBytes = await ledgerServer.storedInlineBytes
        let inlineBytes = try XCTUnwrap(rawInlineBytes)
        let summary = try XCTUnwrap(JSONSerialization.jsonObject(with: inlineBytes) as? RoutineObject)
        XCTAssertLessThanOrEqual(inlineBytes.count, 65_536)
        XCTAssertNotNil((summary["outputs"] as? RoutineObject)?["ranking"])
        let stepsMap = try XCTUnwrap(summary["steps"] as? RoutineObject)
        let extractSummary = try XCTUnwrap(stepsMap["extract_ideas"] as? RoutineObject)
        XCTAssertEqual(extractSummary["result"] as? String, "I'd record Last Train first. Night Bakers is my second pick.")
        XCTAssertEqual(extractSummary["data_omitted"] as? Bool, true)
        XCTAssertEqual(extractSummary["repair_attempted"] as? Bool, true)
        let extractRef = try XCTUnwrap(extractSummary["step_data"] as? RoutineObject)
        XCTAssertEqual(extractRef["stored_in_nstack"] as? Bool, true)
        XCTAssertEqual(extractRef["revision"] as? Int, 2)
        XCTAssertGreaterThan(extractRef["size_bytes"] as? Int ?? 0, 80_000)

        // Verify durable step data in NStack survived summary trimming and kept both attempts!
        let durableExtract = try await stepServer.readStepData(occurrence: occ, stepKey: "extract_ideas")
        XCTAssertTrue(durableExtract.found)
        XCTAssertEqual(durableExtract.revision, 2)
        let revCount = await stepServer.revisionCount(occurrence: occ, stepKey: "extract_ideas")
        XCTAssertEqual(revCount, 2)
        let states = await stepServer.attemptStates(occurrence: occ, stepKey: "extract_ideas")
        XCTAssertEqual(states, ["failed", "succeeded"])
    }

    func testRepairFailurePreservesFailedOutputAndToolLessCompatibility() async throws {
        let root = try shortTempDir("rf")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = InMemorySecretStore()
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: root, store: store)
        defer { bridge.stop() }

        let (cliEngine, binding) = try await makeEngine(mode: .byoCLISDK, dir: root, store: store, bridge: bridge)
        let stepServer = StepDataServerFixture()
        let occ = stepId()
        let expected = RoutineExpectedData(
            mode: .fields,
            fields: [.init(key: "confidence", label: "Confidence", type: .percentage, required: true)],
            validate: true,
            repairAttempts: 1
        )
        let scope = RoutineAuthority(
            origin: binding.origin, service: NostrKeys.npub(publicKeyHex: String(repeating: "d", count: 64))!,
            workspace: binding.workspaceId, app: binding.appNpub, channel: stepId(),
            owner: binding.trustedAuthors[0], executor: cliEngine.identity.npub,
            installation: String(repeating: "e", count: 64), suite: RoutineMachine.suite,
            fingerprint: String(repeating: "f", count: 64), routine: stepId(),
            binding: stepId(), decision: stepId(), edition: stepId(), grant: stepId(),
            snapshot: String(repeating: "1", count: 64), workspaceDevice: true
        )

        for scenario in ["firstThrow", "repairThrow", "repairExit"] {
            let run = stepId()
            let counter = LockedCounter()
            do {
                _ = try await cliEngine.routineAgent(
                    "Give confidence", inputs: Data("{}".utf8), binding: binding,
                    routineScope: scope, stepKey: "score", occurrence: run,
                    expectedData: expected, stepDataClient: stepServer,
                    cliStepRunner: { _, _, lease in
                        let turn = counter.increment()
                        let token = try XCTUnwrap(lease?.environment["AMBULANDO_HOST_SESSION"])
                        lease?.attach(pid: getpid())
                        let hello = bridge.respond(to: ["v": 1, "session": token, "op": "hello"], peerUID: geteuid(), peerPID: getpid())
                        let attempt = try XCTUnwrap((hello["context"] as? RoutineObject)?["attempt_id"] as? String)
                        _ = try await stepServer.agentWrite(occurrence: run, stepKey: "score", attemptID: attempt,
                            agentNpub: cliEngine.identity.npub, expectedRevision: turn - 1,
                            value: ["confidence": turn == 1 ? 150 : 80])
                        if scenario == "firstThrow" || (scenario == "repairThrow" && turn == 2) {
                            throw CancellationError()
                        }
                        return CLISDKRunOutput(status: turn == 1 ? "completed" : "failed", text: "Answer", exitCode: turn == 1 ? 0 : 7)
                    })
                XCTFail("Expected CLI failure")
            } catch let failure as RoutineStepFailure {
                XCTAssertEqual(failure.code, scenario == "repairExit" ? "cli_exit_7" : "cancelled")
                XCTAssertEqual(failure.stepDataRef?.revision, scenario == "firstThrow" ? 1 : 2)
                XCTAssertNotNil(failure.partialData)
                XCTAssertTrue(failure.validationErrors?.isEmpty ?? true)
            }
        }

        let turns = LockedCounter()
        do {
            _ = try await cliEngine.routineAgent(
                "Give confidence", inputs: Data("{}".utf8), binding: binding,
                routineScope: scope, stepKey: "score", occurrence: occ,
                expectedData: expected, stepDataClient: stepServer,
                cliStepRunner: { _, _, lease in
                    let t = turns.increment()
                    let token = try XCTUnwrap(lease?.environment["AMBULANDO_HOST_SESSION"])
                    lease?.attach(pid: getpid())
                    let hello = bridge.respond(to: ["v": 1, "session": token, "op": "hello"], peerUID: geteuid(), peerPID: getpid())
                    let attemptID = try XCTUnwrap((hello["context"] as? [String: Any])?["attempt_id"] as? String)
                    _ = try await stepServer.agentWrite(
                        occurrence: occ, stepKey: "score", attemptID: attemptID,
                        agentNpub: cliEngine.identity.npub, expectedRevision: t - 1,
                        value: ["confidence": t == 1 ? 150 : 200]
                    )
                    return CLISDKRunOutput(status: "completed", text: t == 1 ? "Initial failed prose answer" : "Still wrong", exitCode: 0)
                }
            )
            XCTFail("Expected validation_failed after exhausted repair")
        } catch let failure as RoutineStepFailure {
            XCTAssertEqual(failure.code, "validation_failed")
            XCTAssertEqual(failure.repairAttempted, true)
            XCTAssertEqual(failure.partial, "Initial failed prose answer")
            XCTAssertEqual(failure.stepDataRef?.revision, 2)
            XCTAssertEqual(failure.validationErrors?.first?.path, "$.confidence")
            XCTAssertEqual(turns.value, 2) // Strictly ONE repair attempt
            let states = await stepServer.attemptStates(occurrence: occ, stepKey: "score")
            XCTAssertEqual(states, ["failed", "failed"])
            let preserved = try await stepServer.readStepData(occurrence: occ, stepKey: "score")
            XCTAssertTrue(preserved.found)
            XCTAssertEqual(preserved.revision, 2)
        }

        let batches = RoutineExpectedData(mode: .fields, fields: [.init(key: "batches", type: .list)], validate: true)
        XCTAssertTrue(try batches.responsePrompt("Extract").contains("batches"))
        let reply = try routineAgentResult(Data(#"{"result":"OK","data":{"batches":["one"]}}"#.utf8))
        XCTAssertEqual(try batches.checked(reply, step: "extract").data, reply.data)
        XCTAssertThrowsError(try expected.checked(reply, step: "extract"))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    @discardableResult func increment() -> Int {
        lock.withLock { count += 1; return count }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    func set(_ value: T) { lock.withLock { storage = value } }
    func get() -> T { lock.withLock { storage } }
}

private final class StepTableTransport: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var rows = [RoutineObject]()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let reply: RoutineObject
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        switch url.lastPathComponent {
        case "state": reply = ["workspace_id": url.pathComponents[5], "mode": "standard"]
        case "capabilities":
            reply = DeviceManifestTests().profile(storage: "8", storageSha: StepChunks.digest)
        default:
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-nstack-app-data-manifest-version"), "8")
            var bytes = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&buffer, maxLength: 4096), n > 0 { bytes.append(contentsOf: buffer.prefix(n)) }
            }
            let body = try! JSONSerialization.jsonObject(with: bytes) as! RoutineObject
            if url.lastPathComponent == "batch" {
                let ops = body["ops"] as! [RoutineObject]
                XCTAssertTrue(ops.allSatisfy { $0["table"] as? String == StepChunks.table && $0["kind"] as? String == "insert" })
                Self.rows += ops
                reply = ["ok": true]
            } else {
                XCTAssertTrue(url.path.hasSuffix("/tables/routine_step_data/query"))
                reply = ["rows": Self.rows, "has_more": false]
            }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension RoutineStepDataTests {
    func testInstalledCLIThroughHostToAppData() async throws {
        let cli = NSHomeDirectory() + "/.local/bin/ambulando"
        guard FileManager.default.isExecutableFile(atPath: cli) else { throw XCTSkip("Requires Ambulando CLI") }
        let root = try shortTempDir("rpc")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemorySecretStore()
        let bridge = HostLaunchBridge()
        try bridge.listen(directory: root, store: secrets)
        defer { bridge.stop() }
        let (engine, binding) = try await makeEngine(dir: root, store: secrets, bridge: bridge)
        let scope = RoutineAuthority(origin: binding.origin, service: binding.trustedAuthors[0],
            workspace: binding.workspaceId, app: binding.appNpub, channel: stepId(),
            owner: binding.trustedAuthors[0], executor: binding.agentNpub,
            installation: String(repeating: "e", count: 64), suite: RoutineMachine.suite,
            fingerprint: String(repeating: "f", count: 64), routine: stepId(), binding: stepId(),
            decision: stepId(), edition: stepId(), grant: stepId(), snapshot: String(repeating: "1", count: 64), workspaceDevice: true)
        StepTableTransport.rows = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StepTableTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let run = stepId()
        let store = RoutineDataStore(client: NStackAgentClient(identity: engine.identity, urlSession: session),
                                     binding: binding, scope: scope, current: { true }, verifyRun: { XCTAssertEqual($0, run) })
        let attempt = try await store.openAttempt(occurrence: run, stepKey: "score", agentNpub: binding.agentNpub,
                                                  upstreamSteps: [], repairOnly: false)
        XCTAssertTrue(StepTableTransport.rows.isEmpty)
        var signer = HostLaunchBridge.Signer(identity: engine.identity, policy: .init())
        signer.stepExchange = { try await store.exchangeStepData($0, writer: binding.agentNpub) }
        let context = HostBridgeContext(origin: scope.origin, workspace_id: scope.workspace, app_npub: scope.app,
            channel_id: scope.channel, job_id: stepId(), job_kind: "routine", routine_id: scope.routine,
            version_id: scope.edition, occurrence_id: run, step_key: "score", attempt_id: attempt.attemptID, attempt_no: 1)
        let lease = try XCTUnwrap(bridge.open(context: context, agentId: stepId(), agentNpub: binding.agentNpub,
                                               sign: signer, authorized: { true }))
        defer { lease.close() }
        lease.attach(pid: getpid())
        func invoke(_ args: [String], success: Bool) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: cli)
            process.arguments = ["routines", "step-data"] + args + ["--json"]
            process.environment = lease.environment.merging(["HOME": root.path, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]) { a, _ in a }
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus == 0, success, output)
            return output
        }
        let file = root.appendingPathComponent("score.json")
        try Data(#"{"confidence":85.1}"#.utf8).write(to: file)
        let set = ["set", "--json-file", file.path, "--expected-revision", "0"]
        _ = try invoke(set, success: true)
        XCTAssertTrue(try invoke(["get"], success: true).contains("85.1"))
        XCTAssertTrue(try invoke(["get", "--history"], success: true).contains("history"))
        XCTAssertTrue(try invoke(["get", "--all"], success: true).contains("85.1"))
        XCTAssertTrue(try invoke(set, success: false).contains("step_data_conflict"))
        _ = try invoke(["get", "--step", "unrelated"], success: false)
        let original = StepTableTransport.rows
        var forged = try XCTUnwrap(original.first?["data"] as? RoutineObject)
        forged["attempt_id"] = stepId()
        StepTableTransport.rows[0]["data"] = forged
        _ = try invoke(["get"], success: false)
        forged["attempt_id"] = attempt.attemptID
        forged["payload_base64"] = Data("{}".utf8).base64EncodedString()
        StepTableTransport.rows[0]["data"] = forged
        _ = try invoke(["get"], success: false)
        StepTableTransport.rows = original
        try await store.closeAttempt(occurrence: run, stepKey: "score", attemptID: attempt.attemptID, state: "succeeded")
        _ = try invoke(["get"], success: false)
        lease.close()
        _ = try invoke(set, success: false)
        XCTAssertEqual(StepTableTransport.rows.count, 1)
    }
}
