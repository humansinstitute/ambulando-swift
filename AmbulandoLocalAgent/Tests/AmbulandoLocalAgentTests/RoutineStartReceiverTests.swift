import AmbulandoSyncCrypto
import CryptoKit
import Foundation
import XCTest
@testable import AmbulandoLocalAgent

final class RoutineStartReceiverTests: XCTestCase {
    private static func makeIdentity(seed: UInt8) throws -> (identity: LocalAgentIdentity, secret: Data) {
        let secret = Data(repeating: seed, count: 32)
        let store = InMemorySecretStore()
        try store.insert(service: KeychainLocalAgentSecretStore.identityService, account: "primary", data: secret)
        let id = try LocalAgentIdentity.loadOrCreate(secretStore: store, account: "primary")
        return (id, secret)
    }

    private static func signEvent(_ template: NostrEventTemplate, secret: Data) throws -> NostrEvent {
        try NostrSerialization.sign(template: template, secretScalar: secret)
    }

    private static func makeApprovedEdition(
        routineId: String,
        versionId: String,
        channelId: String,
        scopeId: String,
        deviceId: String,
        workspaceId: String,
        appNpub: String,
        executorNpub: String,
        ownerSecret: Data,
        allowedStarters: [String]? = nil,
        postToChat: Bool = false,
        inputs: [String] = ["topic"],
        expectedData: RoutineExpectedData? = nil
    ) throws -> (editionBytes: Data, declarationPayload: String, digest: String) {
        var manualExtra: [String: RoutineJSONValue] = [
            "scope_id": .string(scopeId),
            "channel_id": .string(channelId),
            "post_to_chat": .bool(postToChat),
            "output_step_id": .string("ask"),
        ]
        if let allowedStarters {
            manualExtra["allowed_starters"] = .array(allowedStarters.map { .string($0) })
        }
        let stepInputs: [String: String] = inputs.reduce(into: [:]) { $0[$1] = "input.\($1)" }
        let draft = RoutineDraft(
            base: nil,
            name: "Test Remote Routine",
            summary: "Verifies signed routine start records.",
            device: deviceId,
            inputs: inputs,
            outputs: ["final": "ask.result"],
            steps: [
                .init(
                    key: "ask",
                    title: "Ask",
                    prompt: "Answer clearly",
                    dependencies: [],
                    permissions: [],
                    inputs: stepInputs,
                    agent: executorNpub,
                    expectedData: expectedData
                )
            ],
            manualTriggerExtra: manualExtra
        )
        let plan = try RoutinePlan(draft, channel: channelId, agent: executorNpub, proposed: false)
        var payload = try plan.payload()
        payload["routine_id"] = routineId
        payload["version_id"] = versionId
        payload["version_no"] = 1
        let editionBytes = Data(try routineJSON(payload).utf8)
        let digest = SHA256Hex.of(editionBytes)
        let proofContent = try routineJSON([
            "app_npub": appNpub,
            "channel_id": channelId,
            "definition_sha256": digest,
            "type": "ambulando.routine.v1",
            "workspace_id": workspaceId,
        ])
        let proof = try signEvent(NostrEventTemplate(kind: 27187, tags: [], content: proofContent), secret: ownerSecret)
        payload["owner_proof"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proof))
        let declString = try routineJSON(payload)
        return (editionBytes, declString, digest)
    }

    private static func makeStartRow(
        origin: String,
        workspaceId: String,
        appNpub: String,
        channelId: String,
        scopeId: String,
        routineId: String,
        versionId: String,
        digest: String,
        bindingId: String,
        occurrenceId: String,
        machinePubkeyHex: String,
        starterSecret: Data,
        inputsJSON: String,
        postToChat: Bool,
        replyTo: [String: String]? = nil
    ) throws -> (row: RoutineDeclarationRow, raw: RoutineObject, event: NostrEvent) {
        let fingerprint = SHA256Hex.of(Data(hexString: machinePubkeyHex)!)
        let convKey = try NIP44.conversationKey(secret: starterSecret, peer: machinePubkeyHex)
        let sealedInputs = try NIP44.encryptStrict(inputsJSON, key: convKey)
        var contentObj: RoutineObject = [
            "type": "ambulando.routine.start.v2",
            "origin": origin,
            "workspace_id": workspaceId,
            "app_npub": appNpub,
            "channel_id": channelId,
            "subject_id": routineId,
            "version_id": versionId,
            "digest": digest,
            "binding_id": bindingId,
            "fingerprint": fingerprint,
            "scope_id": scopeId,
            "occurrence_id": occurrenceId,
            "post_to_chat": postToChat,
            "sealed_inputs": sealedInputs,
        ]
        if let replyTo { contentObj["reply_to"] = replyTo }
        let content = try routineJSON(contentObj)
        let event = try signEvent(NostrEventTemplate(kind: 27187, tags: [], content: content), secret: starterSecret)
        let payload = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        let raw: RoutineObject = [
            "id": occurrenceId,
            "workspace_id": workspaceId,
            "container_id": channelId,
            "row_version": "1",
            "deleted_at": NSNull(),
            "payload": payload,
        ]
        let row = RoutineDeclarationRow(
            id: occurrenceId, workspaceId: workspaceId, containerId: channelId,
            rowVersion: "1", deletedAt: nil, payload: payload
        )
        return (row, raw, event)
    }

    func testLocalRoutineDriverAcceptsExpectedDataAndEnforcesAllowedStarters() throws {
        let owner = try Self.makeIdentity(seed: 11)
        let executor = try Self.makeIdentity(seed: 12)
        let rick = try Self.makeIdentity(seed: 13)
        let app = try Self.makeIdentity(seed: 14)
        let service = try Self.makeIdentity(seed: 15)
        let store = InMemorySecretStore()
        let machine = try RoutineMachine(store: store)
        let workspace = UUID().uuidString.lowercased()
        let channel = UUID().uuidString.lowercased()
        let scopeId = UUID().uuidString.lowercased()
        let routineId = UUID().uuidString.lowercased()
        let versionId = UUID().uuidString.lowercased()
        let deviceId = UUID().uuidString.lowercased()

        let expectedSchema = try RoutineExpectedData.parse(from: [
            "mode": "advanced",
            "schema": [
                "type": "object",
                "properties": ["verdict": ["type": "string"]],
                "required": ["verdict"],
            ],
        ])
        let built = try Self.makeApprovedEdition(
            routineId: routineId, versionId: versionId, channelId: channel, scopeId: scopeId,
            deviceId: deviceId, workspaceId: workspace, appNpub: app.identity.npub,
            executorNpub: executor.identity.npub, ownerSecret: owner.secret,
            allowedStarters: [rick.identity.npub], inputs: [], expectedData: expectedSchema
        )
        let authority = RoutineAuthority(
            origin: "https://nstack.example", service: service.identity.npub, workspace: workspace,
            app: app.identity.npub, channel: channel, owner: owner.identity.npub,
            executor: executor.identity.npub, installation: machine.publicKey, suite: RoutineMachine.suite,
            fingerprint: machine.fingerprint, routine: routineId, binding: deviceId,
            decision: routineId, edition: versionId, grant: versionId,
            snapshot: built.digest, workspaceDevice: true
        )
        let decl = try LocalRoutineDeclaration(payload: Data(built.declarationPayload.utf8),
                                               approved: authority, localDevice: deviceId, previousVersion: 0)
        // Explicit allowlist includes both owner and Rick, and rejects anyone else.
        let starters = decl.plan.allowedStarters(owner: owner.identity.npub)
        XCTAssertTrue(starters.contains(owner.identity.npub))
        XCTAssertTrue(starters.contains(rick.identity.npub))
        XCTAssertFalse(starters.contains(try Self.makeIdentity(seed: 19).identity.npub))

        // LocalRoutineDriver now accepts expectedData != nil!
        let launch = RoutineLaunch(
            origin: authority.origin, service: authority.service, workspace: workspace, app: app.identity.npub,
            channel: channel, owner: owner.identity.npub, executor: executor.identity.npub,
            point: machine.publicKey, fingerprint: machine.fingerprint, routine: routineId,
            binding: deviceId, decision: routineId, version: versionId, grant: versionId,
            digest: built.digest, creator: routineId, reviewer: routineId, edition: built.editionBytes,
            inputs: Data("{}".utf8), source: UUID().uuidString.lowercased(), workspaceDevice: true
        )
        struct NoopJournal: LocalRoutineJournal {
            func reserve(_ scope: RoutineAuthority, occurrence: String, slot: Date?, start: Data) async throws {}
            func append(_ scope: RoutineAuthority, event: Data) async throws {}
        }
        _ = try LocalRoutineDriver(
            declaration: decl, launch: launch, journal: NoopJournal(),
            consent: { launch.review },
            agent: { _, _, _, _, _, _ in RoutineResult(result: "ok") },
            post: { _, _, _, _ in UUID().uuidString.lowercased() }
        )

        // Invalid reply_to.channel_id fails closed at LocalRoutineDriver init.
        var badReplyLaunch = launch
        badReplyLaunch.replyToChannelId = UUID().uuidString.lowercased()
        badReplyLaunch.replyToThreadId = UUID().uuidString.lowercased()
        let immutableBadReply = badReplyLaunch
        XCTAssertThrowsError(try LocalRoutineDriver(
            declaration: decl, launch: immutableBadReply, journal: NoopJournal(),
            consent: { immutableBadReply.review },
            agent: { _, _, _, _, _, _ in RoutineResult(result: "ok") },
            post: { _, _, _, _ in UUID().uuidString.lowercased() }
        ))
    }

    func testAutopilotReceiptCanonicalization() throws {
        // Generated with expectedV2ReceiptContent at Autopilot 1bb46b0.
        let content = try RoutineStartEnvelope.receiptContent(startEventId: String(repeating: "a", count: 64),
            outcome: "completed", sealedAnswers: ["npub2": "ab/c", "npub1": "xyz+"], errorSummary: nil)
        XCTAssertEqual(content, "ambulando.start.v2/completed/38a44ba1ef94312935800772993afcad4fe57d125a50818ae024e2a3e259fbb7")
    }

    func testRoutineStartEnvelopeParsingAndHeadlessNIP44RoundTrip() throws {
        let owner = try Self.makeIdentity(seed: 21)
        let rick = try Self.makeIdentity(seed: 22)
        let app = try Self.makeIdentity(seed: 23)
        let store = InMemorySecretStore()
        let machine = try RoutineMachine(store: store)
        let origin = "https://nstack.example"
        let workspace = UUID().uuidString.lowercased()
        let channel = UUID().uuidString.lowercased()
        let scopeId = UUID().uuidString.lowercased()
        let routineId = UUID().uuidString.lowercased()
        let versionId = UUID().uuidString.lowercased()
        let bindingId = UUID().uuidString.lowercased()
        let occurrenceId = UUID().uuidString.lowercased()
        let threadId = UUID().uuidString.lowercased()
        let digest = String(repeating: "a", count: 64)

        let (row, _, startEvent) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: digest, bindingId: bindingId, occurrenceId: occurrenceId,
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: #"{"topic":"simplification"}"#, postToChat: true,
            replyTo: ["channel_id": channel, "thread_id": threadId]
        )

        // Valid v2 start parses cleanly.
        let parsed = RoutineStartEnvelope.parseQueuedStart(
            row: row, expectedOrigin: origin, expectedWorkspace: workspace,
            expectedApp: app.identity.npub, expectedFingerprint: machine.fingerprint
        )
        guard case .valid(let start) = parsed else {
            return XCTFail("Expected valid queued start, got \(parsed)")
        }
        XCTAssertEqual(start.initiatorNpub, rick.identity.npub)
        XCTAssertEqual(start.replyToChannelId, channel)
        XCTAssertEqual(start.replyToThreadId, threadId)

        // RoutineMachine decrypts Rick's sealed_inputs headlessly (no unlocked desktop identity).
        let opened = try machine.openSealedInputs(start.sealedInputs, senderPublicKeyHex: startEvent.pubkey)
        XCTAssertEqual(String(decoding: opened, as: UTF8.self), #"{"topic":"simplification"}"#)

        // Dual-sealing answer for both Rick and owner; both can decrypt using host_receipt.pubkey.
        let answerBytes = Data("All clean — verdict green.".utf8)
        let rickBox = try machine.sealAnswer(answerBytes, recipientNpub: rick.identity.npub)
        let ownerBox = try machine.sealAnswer(answerBytes, recipientNpub: owner.identity.npub)
        let envelopeJSON = try RoutineStartEnvelope.buildEnvelope(
            startEvent: startEvent, outcome: "completed",
            sealedAnswers: [rick.identity.npub: rickBox, owner.identity.npub: ownerBox],
            machine: machine
        )

        let envObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(envelopeJSON.utf8)) as? RoutineObject)
        XCTAssertEqual(envObj["type"] as? String, "ambulando.routine.start.envelope.v1")
        XCTAssertEqual(envObj["outcome"] as? String, "completed")
        // Original start_event is preserved verbatim (same id & sig).
        let savedStart = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(envObj["start_event"])))
        XCTAssertEqual(savedStart, startEvent)
        // Receipt is signed by RoutineMachine (kind 27236).
        let receipt = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(envObj["host_receipt"])))
        XCTAssertEqual(receipt.kind, 27236)
        XCTAssertEqual(receipt.pubkey, machine.publicKey)
        XCTAssertTrue(NostrSerialization.verify(receipt))

        // Rick and owner independently decrypt their sealed answers.
        let rickConv = try NIP44.conversationKey(secret: rick.secret, peer: receipt.pubkey)
        XCTAssertEqual(try NIP44.decryptStrict(rickBox, key: rickConv), "All clean — verdict green.")
        let ownerConv = try NIP44.conversationKey(secret: owner.secret, peer: receipt.pubkey)
        XCTAssertEqual(try NIP44.decryptStrict(ownerBox, key: ownerConv), "All clean — verdict green.")

        // Settled envelope row is ignored on subsequent polls (idempotent by occurrence_id).
        let settledRow = RoutineDeclarationRow(
            id: row.id, workspaceId: row.workspaceId, containerId: row.containerId,
            rowVersion: "2", deletedAt: nil, payload: envelopeJSON
        )
        XCTAssertEqual(
            RoutineStartEnvelope.parseQueuedStart(
                row: settledRow, expectedOrigin: origin, expectedWorkspace: workspace,
                expectedApp: app.identity.npub, expectedFingerprint: machine.fingerprint
            ),
            .ignore
        )

        // Invalid reply_to.channel_id returns .invalid (triggers rejected_invalid).
        let (badReplyRow, _, _) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: digest, bindingId: bindingId, occurrenceId: UUID().uuidString.lowercased(),
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: #"{"topic":"x"}"#, postToChat: true,
            replyTo: ["channel_id": UUID().uuidString.lowercased(), "thread_id": threadId]
        )
        if case .invalid = RoutineStartEnvelope.parseQueuedStart(
            row: badReplyRow, expectedOrigin: origin, expectedWorkspace: workspace,
            expectedApp: app.identity.npub, expectedFingerprint: machine.fingerprint
        ) {
            // Expected fail-closed rejection.
        } else {
            XCTFail("Expected invalid reply_to to fail closed")
        }
    }

    func testSSEStreamParsesRoutineStartPendingWakeup() async throws {
        final class SSEMockProtocol: URLProtocol {
            nonisolated(unsafe) static var body = Data()
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Self.body)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let channelId = UUID().uuidString.lowercased()
        let routineId = UUID().uuidString.lowercased()
        let occurrenceId = UUID().uuidString.lowercased()
        let workspaceId = UUID().uuidString.lowercased()
        let sseText = "event: connected\ndata: {\"cursor\":\"v4:10\",\"poll_ms\":1000}\n\n"
            + "event: flightdeck_pg.event\ndata: {\"event_type\":\"flightdeck_pg.message.created\",\"payload\":{\"id\":\"ignored\"}}\n\n"
            + "event: flightdeck_pg.event\ndata: {\"event_type\":\"routine_start_pending\",\"payload\":{\"type\":\"routine_start_pending\",\"workspace_id\":\"\(workspaceId)\",\"channel_id\":\"\(channelId)\",\"routine_id\":\"\(routineId)\",\"occurrence_id\":\"\(occurrenceId)\"}}\n\n"
        SSEMockProtocol.body = Data(sseText.utf8)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SSEMockProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let agent = try Self.makeIdentity(seed: 31)
        let app = try Self.makeIdentity(seed: 32)
        let owner = try Self.makeIdentity(seed: 33)
        let client = NStackAgentClient(identity: agent.identity, urlSession: session)
        let binding = WorkspaceEnrollmentBinding(
            origin: "https://nstack.example", workspaceId: workspaceId,
            appNpub: app.identity.npub, agentNpub: agent.identity.npub,
            trustedAuthors: [owner.identity.npub]
        )
        let stream = try await client.streamWorkspaceEvents(binding: binding)
        var events: [WorkspaceWakeEvent] = []
        for try await ev in stream { events.append(ev) }
        XCTAssertEqual(events, [
            .connected(cursor: "v4:10"),
            .routineStartPending(channelId: channelId, routineId: routineId, occurrenceId: occurrenceId),
        ])
    }

    func testHostPickupExecutesAuthorizedAgentStartRejectsUnlistedAndNotifiesFailureDM() async throws {
        final class FakeNStackServer: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                    let (status, data) = try handler(request)
                    let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json"])!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString.lowercased())
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = InMemorySecretStore(usesFakeCLI: true)
        let machine = try RoutineMachine(store: store)
        let owner = try Self.makeIdentity(seed: 41)
        let rick = try Self.makeIdentity(seed: 42)
        let outsider = try Self.makeIdentity(seed: 43)
        let app = try Self.makeIdentity(seed: 44)
        let service = try Self.makeIdentity(seed: 45)

        let origin = "https://nstack.example"
        let workspace = UUID().uuidString.lowercased()
        let scopeId = UUID().uuidString.lowercased()
        let channel = UUID().uuidString.lowercased()
        let dmChannelId = UUID().uuidString.lowercased()
        let threadId = UUID().uuidString.lowercased()
        let routineId = UUID().uuidString.lowercased()
        let versionId = UUID().uuidString.lowercased()
        let bindingId = UUID().uuidString.lowercased()

        // Create a CLI fixture script that succeeds when topic != "fail", fails when topic == "fail".
        let cli = root.appendingPathComponent("fixture-cli")
        try """
        #!/bin/sh
        if echo "$@" | grep -q "trigger-fail"; then
          exit 1
        fi
        echo '{"type":"result","result":"Verified answer from host"}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FakeNStackServer.self]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let registry = try LocalAgentRegistry(
            hostRoot: root,
            baseParent: root.appendingPathComponent("agents-home"),
            secretStore: store,
            urlSession: session
        )
        let engine = try LocalAgentHostEngine(
            privateRoot: root.appendingPathComponent("agent-primary"),
            secretStore: store,
            urlSession: session
        )
        try engine.db.setDesiredState(.enabled)
        let binding = WorkspaceEnrollmentBinding(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            agentNpub: engine.identity.npub, trustedAuthors: [owner.identity.npub]
        )
        try engine.db.saveBinding(binding)
        try await engine.setProviderConfig(.init(mode: .byoCLISDK, modelId: "cli", cliKind: .claudeCode,
                                                 cliExecutablePath: cli.path))
        await registry.registerTestEngine(id: "primary", engine: engine)
        await registry.setRoutineStepOverride { _, _, inputsData, _ in
            if String(decoding: inputsData, as: UTF8.self).contains("trigger-fail") {
                throw RoutineError.emptyReply
            }
            if inputsData.count > 15_000 { return RoutineResult(result: String(repeating: "z", count: 16_384)) }
            return RoutineResult(result: "Verified answer from host")
        }

        let approved = try Self.makeApprovedEdition(
            routineId: routineId, versionId: versionId, channelId: channel, scopeId: scopeId,
            deviceId: bindingId, workspaceId: workspace, appNpub: app.identity.npub,
            executorNpub: engine.identity.npub, ownerSecret: owner.secret,
            allowedStarters: [rick.identity.npub], postToChat: true, inputs: ["topic"]
        )

        final class ServerState: @unchecked Sendable {
            let lock = NSLock()
            var unavailable = false
            var blockTerminal = true
            var blockDM = true
            var blockPost = false
            var declarationRows: [String: RoutineObject] = [:]
            var postedMessages: [(channel: String, body: RoutineObject)] = []
            var dmChannelEnsuredFor: [[String]] = []
        }
        let serverState = ServerState()
        serverState.declarationRows[routineId] = [
            "id": routineId, "workspace_id": workspace, "container_id": channel,
            "row_version": "1", "deleted_at": NSNull(), "payload": approved.declarationPayload,
        ]

        FakeNStackServer.handler = { req in
            let url = try XCTUnwrap(req.url)
            let path = url.path
            var bodyData = req.httpBody ?? Data()
            if bodyData.isEmpty, let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    bodyData.append(buf, count: n)
                }
            }
            if path == "/.well-known/nstack.json" {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "schema": "nstack.discovery.v1",
                    "schema_version": 1,
                    "stack": ["tower_npub": service.identity.npub, "name": "Test NStack"],
                    "services": [[
                        "id": "tower",
                        "kind": "tower",
                        "endpoint": origin,
                        "capabilities": ["flightdeck.pg", "agent_notifications.v1"],
                    ]],
                ]))
            }
            if path.hasSuffix("/sync-encryption") {
                return (200, try JSONSerialization.data(withJSONObject: ["enabled": false]))
            }
            if path.hasSuffix("/capabilities") {
                let digest = NStackAgentClient.localRoutineManifest
                return (200, try JSONSerialization.data(withJSONObject: [
                    "contract": "app-data-v5", "ready": true,
                    "manifest_version": "10", "manifest_sha256": digest,
                    "storage_manifest_version": "10", "storage_manifest_sha256": digest,
                    "features": ["atomic_batch"],
                    "tables": [
                        ["name": "routine_declarations", "binding": ["verified": true, "state": "active"]],
                        ["name": "routine_history", "binding": ["verified": true, "state": "active"]],
                    ],
                ]))
            }
            if path.hasSuffix("/tables/routines/rows/\(routineId)") {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "row": ["id": routineId, "workspace_id": workspace, "container_id": channel,
                            "deleted_at": NSNull(), "state": "active"],
                ]))
            }
            if path.hasSuffix("/tables/routine_declarations/query") {
                let query = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? RoutineObject)
                let page = Int(query["after"] as? String ?? "0") ?? 0
                let rows = serverState.lock.withLock { Array(serverState.declarationRows.values) }
                let response: RoutineObject = ["rows": page < 10 ? [] : rows,
                                               "has_more": page < 10, "after": String(page + 1)]
                return (200, try JSONSerialization.data(withJSONObject: response))
            }
            if path.contains("/tables/routine_declarations/rows/") {
                if serverState.lock.withLock({ serverState.unavailable }) {
                    return (503, Data("{}".utf8))
                }
                let key = url.lastPathComponent
                let row = serverState.lock.withLock { serverState.declarationRows[key] }
                guard let row else { return (404, Data("{\"code\":\"missing\"}".utf8)) }
                return (200, try JSONSerialization.data(withJSONObject: ["row": row]))
            }
            if path.hasSuffix("/batch") {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? RoutineObject)
                let ops = try XCTUnwrap(body["ops"] as? [RoutineObject])
                var results: [RoutineObject] = []
                for op in ops {
                    let table = op["table"] as? String ?? ""
                    let key = op["key"] as? String ?? ""
                    let kind = op["kind"] as? String ?? ""
                    let data = op["data"] as? RoutineObject ?? [:]
                    if table == "routine_declarations", kind == "update" {
                        let expected = op["expected_row_version"] as? String ?? ""
                        if expected == "2", serverState.lock.withLock({ serverState.blockTerminal }) {
                            return (503, Data("{}".utf8))
                        }
                        let updated: RoutineObject? = serverState.lock.withLock {
                            guard var current = serverState.declarationRows[key],
                                  (current["row_version"] as? String) == expected else { return nil }
                            let nextRev = String((Int(expected) ?? 0) + 1)
                            current["row_version"] = nextRev
                            current["payload"] = data["payload"]
                            serverState.declarationRows[key] = current
                            return current
                        }
                        guard let updated else {
                            return (200, try JSONSerialization.data(withJSONObject: ["conflict": true]))
                        }
                        results.append(["table": table, "key": key, "row": updated])
                    } else if table == "routine_history", kind == "insert" {
                        results.append(["table": table, "key": key, "row": [
                            "id": key, "workspace_id": workspace, "container_id": channel,
                            "payload": data["payload"] ?? "",
                        ]])
                    }
                }
                return (200, try JSONSerialization.data(withJSONObject: [
                    "status": "committed",
                    "client_mutation_id": body["client_mutation_id"] ?? "",
                    "results": results,
                ]))
            }
            if path == "/api/v4/flightdeck-pg/workspaces/\(workspace)/members" {
                return (200, try JSONSerialization.data(withJSONObject: [
                    "members": [
                        ["actor": ["actor_id": UUID().uuidString.lowercased(), "kind": "agent", "npub": rick.identity.npub, "display_name": "Rick"]],
                        ["actor": ["actor_id": UUID().uuidString.lowercased(), "kind": "human", "npub": owner.identity.npub, "display_name": "Pete"]],
                    ],
                ]))
            }
            if path == "/api/v4/flightdeck-pg/workspaces/\(workspace)/scopes/\(scopeId)/channels" {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? RoutineObject)
                let participants = (body["participant_npubs"] as? [String]) ?? []
                serverState.lock.withLock { serverState.dmChannelEnsuredFor.append(participants) }
                return (200, try JSONSerialization.data(withJSONObject: [
                    "channel": ["id": dmChannelId, "kind": "dm", "participant_npubs": participants],
                ]))
            }
            if path.contains("/channels/") && path.hasSuffix("/messages") {
                let parts = path.split(separator: "/").map(String.init)
                let targetChannel = parts[parts.count - 2]
                if targetChannel == channel, serverState.lock.withLock({ serverState.blockPost }) {
                    return (503, Data("{}".utf8))
                }
                if targetChannel == dmChannelId, serverState.lock.withLock({ serverState.blockDM }) {
                    return (503, Data("{}".utf8))
                }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? RoutineObject)
                serverState.lock.withLock { serverState.postedMessages.append((targetChannel, body)) }
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["id": UUID().uuidString.lowercased()],
                ]))
            }
            return (404, Data("{\"code\":\"not_found\"}".utf8))
        }

        // Case 1: Unlisted outsider signer is rejected fail-closed with `rejected_invalid` and ZERO execution.
        let outsiderOcc = UUID().uuidString.lowercased()
        let (outsiderRow, outsiderRaw, _) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: approved.digest, bindingId: bindingId, occurrenceId: outsiderOcc,
            machinePubkeyHex: machine.publicKey, starterSecret: outsider.secret,
            inputsJSON: #"{"topic":"intruder"}"#, postToChat: true
        )
        serverState.lock.withLock { serverState.declarationRows[outsiderOcc] = outsiderRaw }
        let outsiderOutcome = await registry.processRemoteStartRow(outsiderRow, engine: engine, binding: binding, machine: machine)
        XCTAssertEqual(outsiderOutcome, "rejected_invalid")
        XCTAssertTrue(serverState.lock.withLock { serverState.postedMessages.isEmpty })

        // Case 2: Explicitly allowlisted Rick starts Routine with reply_to -> runs headlessly, replies in-thread tagging @Rick,
        // preserves start_event verbatim, signs kind 27236 completed receipt, dual-seals answers for Rick and owner.
        let rickOcc = UUID().uuidString.lowercased()
        let (rickRow, rickRaw, rickStartEvent) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: approved.digest, bindingId: bindingId, occurrenceId: rickOcc,
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: #"{"topic":"happy-path"}"#, postToChat: true,
            replyTo: ["channel_id": channel, "thread_id": threadId]
        )
        serverState.lock.withLock { serverState.declarationRows[rickOcc] = rickRaw }
        serverState.lock.withLock { serverState.unavailable = true }
        let pending = await registry.processRemoteStartRow(rickRow, engine: engine, binding: binding, machine: machine)
        XCTAssertNil(pending)
        XCTAssertEqual(serverState.lock.withLock { serverState.declarationRows[rickOcc]?["payload"] as? String },
                       rickRaw["payload"] as? String)
        serverState.lock.withLock { serverState.unavailable = false }
        // The start is on page eleven, beyond the old scan limit.
        await registry.pollPendingRemoteRoutineStarts()

        XCTAssertEqual(try engine.db.pendingRoutineDeliveries().count, 1)
        XCTAssertEqual(serverState.lock.withLock { serverState.declarationRows[rickOcc]?["row_version"] as? String }, "2")
        let reopened = try LocalAgentDatabase(path: engine.db.path)
        XCTAssertEqual(try reopened.pendingRoutineDeliveries().count, 1)
        serverState.lock.withLock { serverState.blockTerminal = false }
        var changed = binding
        changed.appNpub = owner.identity.npub
        try engine.db.saveBinding(changed)
        await registry.pollPendingRemoteRoutineStarts()
        XCTAssertEqual(try reopened.pendingRoutineDeliveries().count, 1)
        try engine.db.saveBinding(binding)
        await registry.pollPendingRemoteRoutineStarts()
        XCTAssertTrue(try engine.db.pendingRoutineDeliveries().isEmpty)
        let finalRow = try XCTUnwrap(serverState.lock.withLock { serverState.declarationRows[rickOcc] })
        XCTAssertEqual(finalRow["row_version"] as? String, "3")
        let finalEnv = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(finalRow["payload"] as? String).utf8)) as? RoutineObject)
        XCTAssertEqual(finalEnv["outcome"] as? String, "completed")
        let savedStart = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(finalEnv["start_event"])))
        XCTAssertEqual(savedStart, rickStartEvent)
        let answers = try XCTUnwrap(finalEnv["sealed_answers"] as? [String: String])
        XCTAssertNotNil(answers[rick.identity.npub])
        XCTAssertNotNil(answers[owner.identity.npub])

        let messages = serverState.lock.withLock { serverState.postedMessages }
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].channel, channel)
        XCTAssertEqual(messages[0].body["thread_id"] as? String, threadId)
        let sentMentions = try XCTUnwrap(messages[0].body["mentions"] as? [[String: String]])
        XCTAssertEqual(sentMentions.first?["npub"], rick.identity.npub)
        XCTAssertEqual(sentMentions.first?["label"], "Rick")
        XCTAssertTrue((messages[0].body["body"] as? String)?.contains("@[Rick](mention:agent:\(rick.identity.npub))") == true)

        // Replaying the same occurrence_id does nothing.
        let replayOutcome = await registry.processRemoteStartRow(rickRow, engine: engine, binding: binding, machine: machine)
        XCTAssertNil(replayOutcome)

        // Case 3: Failure on a Rick-initiated run without reply_to -> executor ensures 1:1 DM with Rick and posts bounded failure summary.
        let failOcc = UUID().uuidString.lowercased()
        let (failRow, failRaw, _) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: approved.digest, bindingId: bindingId, occurrenceId: failOcc,
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: #"{"topic":"trigger-fail"}"#, postToChat: false
        )
        serverState.lock.withLock { serverState.declarationRows[failOcc] = failRaw }
        let failOutcome = await registry.processRemoteStartRow(failRow, engine: engine, binding: binding, machine: machine)
        XCTAssertEqual(failOutcome, "failed")
        XCTAssertEqual(try engine.db.pendingRoutineDeliveries().count, 1)
        serverState.lock.withLock { serverState.blockDM = false }
        await registry.pollPendingRemoteRoutineStarts()
        XCTAssertTrue(try engine.db.pendingRoutineDeliveries().isEmpty)
        let dmEnsured = serverState.lock.withLock { serverState.dmChannelEnsuredFor }
        XCTAssertEqual(dmEnsured.count, 2)
        XCTAssertTrue(dmEnsured[0].contains(rick.identity.npub))
        let allMessages = serverState.lock.withLock { serverState.postedMessages }
        XCTAssertEqual(allMessages.last?.channel, dmChannelId)
        XCTAssertTrue((allMessages.last?.body["body"] as? String)?.contains("Routine run failed") == true)
        // A failed completion post also needs a failure notice, even while the post awaits reconciliation.
        let postOcc = UUID().uuidString.lowercased()
        let (postRow, postRaw, _) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: approved.digest, bindingId: bindingId, occurrenceId: postOcc,
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: #"{"topic":"post-failure"}"#, postToChat: true
        )
        serverState.lock.withLock {
            serverState.declarationRows[postOcc] = postRaw
            serverState.blockPost = true
        }
        let postOutcome = await registry.processRemoteStartRow(postRow, engine: engine, binding: binding, machine: machine)
        XCTAssertEqual(postOutcome, "failed")
        XCTAssertEqual(serverState.lock.withLock { serverState.postedMessages.filter { $0.channel == dmChannelId }.count }, 2)
        // A valid large start plus two padded NIP-44 answers exceeds the 64 KiB row budget.
        let largeOcc = UUID().uuidString.lowercased()
        let (largeRow, largeRaw, largeStart) = try Self.makeStartRow(
            origin: origin, workspaceId: workspace, appNpub: app.identity.npub,
            channelId: channel, scopeId: scopeId, routineId: routineId, versionId: versionId,
            digest: approved.digest, bindingId: bindingId, occurrenceId: largeOcc,
            machinePubkeyHex: machine.publicKey, starterSecret: rick.secret,
            inputsJSON: try routineJSON(["topic": String(repeating: "x", count: 16_000)]), postToChat: false
        )
        serverState.lock.withLock {
            serverState.declarationRows[largeOcc] = largeRaw
            serverState.blockTerminal = true
        }
        let unconfirmed = await registry.processRemoteStartRow(largeRow, engine: engine, binding: binding, machine: machine)
        XCTAssertNil(unconfirmed)
        XCTAssertEqual(try reopened.pendingRoutineDeliveries().count, 1)
        serverState.lock.withLock { serverState.blockTerminal = false }
        await registry.pollPendingRemoteRoutineStarts()
        XCTAssertTrue(try reopened.pendingRoutineDeliveries().isEmpty)
        let encoded = try XCTUnwrap(serverState.lock.withLock { serverState.declarationRows[largeOcc]?["payload"] as? String })
        XCTAssertLessThanOrEqual(encoded.utf8.count, 65_536)
        let compact = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? RoutineObject)
        XCTAssertEqual(compact["outcome"] as? String, "failed")
        XCTAssertTrue((compact["error_summary"] as? String)?.contains("Do not replay") == true)
        XCTAssertEqual((compact["start_event"] as? RoutineObject)?["id"] as? String, largeStart.id)
        let signed = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(compact["host_receipt"])))
        XCTAssertTrue(NostrSerialization.verify(signed))
        XCTAssertEqual(signed.pubkey, machine.publicKey)
        try? await Task.sleep(for: .milliseconds(50))
    }
}
