import FxProtocol
import CryptoKit
import XCTest

@testable import AmbulandoLocalAgent

private func id() -> String { UUID().uuidString.lowercased() }
private func npub(_ byte: UInt8) -> String {
    NostrKeys.npub(publicKeyHex: Data(repeating: byte, count: 32).hexString)!
}
private let channel = id()
private let workspace = id()
private let fxDirectory = id()
private let device = id()
private func draft(
    _ base: RoutineDraft.Base? = nil, dependencies: [String] = ["read"],
    mapping: String = "read.data"
) -> RoutineDraft {
    .init(
        base: base, name: "Priorities", summary: "Review / select", device: device,
        inputs: ["query"], outputs: ["visible": "choose.result", "files": "read.files", "folder": "read.dir"],
        steps: [
            .init(
                key: "choose", title: "Choose", prompt: "Pick three", dependencies: dependencies,
                permissions: [], inputs: ["tasks": mapping]),
            .init(
                key: "read", title: "Review", prompt: "Read tasks", dependencies: [],
                permissions: ["tasks.read"], inputs: ["filter": "input.query"]),
        ])
}

private final class RoutineTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
            let event = try JSONDecoder().decode(
                NostrEvent.self, from: XCTUnwrap(Data(base64Encoded: String(header.dropFirst(6)))))
            XCTAssertTrue(NostrSerialization.verify(event))
            XCTAssertTrue(event.tags.contains(["u", url.absoluteString]))
            var response: RoutineObject
            if url.path.hasSuffix("/sync-encryption") {
                response = ["enabled": false]
            } else if url.path.hasSuffix("/messages") {
                XCTAssertEqual(url.path, "/api/v4/flightdeck-pg/workspaces/\(workspace)/channels/\(channel)/messages")
                var bytes = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        bytes.append(contentsOf: buffer.prefix(count))
                    }
                }
                XCTAssertTrue(event.tags.contains(["payload", SHA256Hex.of(bytes)]))
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? RoutineObject)
                let run = body["routine_run"] as? [String: String]
                XCTAssertEqual(body["create_thread"] as? Bool, true)
                let signature = try XCTUnwrap(body["message_signature"] as? RoutineObject)
                let signed = try JSONDecoder().decode(NostrEvent.self,
                    from: JSONSerialization.data(withJSONObject: XCTUnwrap(signature["nostr_event"])))
                XCTAssertTrue(NostrSerialization.verify(signed))
                XCTAssertEqual(signed.pubkey, event.pubkey)
                XCTAssertEqual(signed.content, body["body"] as? String)
                if let run {
                    XCTAssertEqual(body["client_request_id"] as? String, run["run_id"])
                    XCTAssertEqual(signed.content.utf8.count, 100000)
                    XCTAssertTrue(signed.tags.contains(["run_id", try XCTUnwrap(run["run_id"])]))
                } else {
                    XCTAssertEqual(signed.content, "🍎 hello")
                    XCTAssertFalse(signed.tags.contains { $0.first == "run_id" || $0.first == "routine_id" })
                    XCTAssertNotNil(body["metadata"])
                }
                XCTAssertFalse(signed.tags.contains { $0.first == "thread_id" })
                response = ["message": ["id": prior]]
            } else if url.path.hasSuffix("/encryption/state") {
                response = [
                    "workspace_id": workspace, "mode": url.host == "encrypted.invalid" ? "e1" : "standard",
                ]
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-nstack-app-data-manifest-version"), "6")
                XCTAssertTrue(url.path.hasPrefix("/api/v5/workspaces/\(workspace)/apps/"))
                let digest = "687eda7ca74f4dc323fb5510400b199b7c4d39afc58ce043bd33050fa91e724c"
                if url.path.hasSuffix("/capabilities") {
                    let tables: [RoutineObject] = [
                        "routines", "routine_versions", "routine_steps", "routine_triggers",
                        "routine_editions", "routine_assignments", "routine_decisions",
                    ].map {
                        ["name": $0, "binding": ["verified": true, "state": "active"] as RoutineObject]
                    }
                    response = [
                        "contract": "app-data-v5", "app_slug": "ambulando", "ready": true,
                        "manifest_version": "6", "storage_manifest_version": "6", "manifest_sha256": digest,
                        "storage_manifest_sha256": digest, "features": ["channel_approval_v1", "atomic_batch"],
                        "read_profile": [
                            "version": "6", "verified": true, "selection": "x-nstack-app-data-manifest-version",
                        ] as RoutineObject,
                        "tables": tables,
                    ]
                } else if url.path.contains("/tables/routine_versions/rows/") {
                    response = [
                        "row": [
                            "workspace_id": workspace, "container_id": channel, "deleted_at": NSNull(),
                            "id": url.lastPathComponent, "routine_id": prior, "version_no": 1, "state": "draft",
                        ] as RoutineObject
                    ]
                } else {
                    XCTAssertTrue(url.path.hasSuffix("/batch"))
                    XCTAssertEqual(url.host, "fixture.invalid")
                    var bytes = request.httpBody ?? Data()
                    if let stream = request.httpBodyStream {
                        stream.open()
                        defer { stream.close() }
                        var buffer = [UInt8](repeating: 0, count: 4096)
                        while true {
                            let n = stream.read(&buffer, maxLength: 4096)
                            if n <= 0 { break }
                            bytes.append(contentsOf: buffer.prefix(n))
                        }
                    }
                    XCTAssertTrue(event.tags.contains(["payload", SHA256Hex.of(bytes)]))
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? RoutineObject)
                    let ops = try XCTUnwrap(body["ops"] as? [RoutineObject])
                    let results: [RoutineObject] = try ops.map { op in
                        XCTAssertEqual(op["container_id"] as? String, channel)
                        XCTAssertEqual(op["kind"] as? String, "insert")
                        let table = try XCTUnwrap(op["table"] as? String)
                        XCTAssertTrue(
                            [
                                "routines", "routine_steps", "routine_triggers", "routine_versions",
                                "routine_editions",
                            ].contains(table))
                        var row = try XCTUnwrap(op["data"] as? RoutineObject)
                        row["id"] = op["key"]
                        row["workspace_id"] = workspace
                        row["container_id"] = channel
                        return ["row": row, "table": table]
                    }
                    response = [
                        "status": "committed", "client_mutation_id": try XCTUnwrap(body["client_mutation_id"]),
                        "results": results,
                    ]
                }
            }
            client?.urlProtocol(
                self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: response))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
private let prior = id()

final class RoutineEngineTests: XCTestCase, @unchecked Sendable {
    func testLocalCleanupPreservesEvidenceAcrossRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = [device, id()], source = id(), occurrence = id()
        let journal = try AttemptJournal(root: root, boundary: boundary)
        let answers = RoutineAnswers(directory: journal.directory)
        try journal.begin(source)
        try journal.update(source, "running", occurrence: occurrence)
        try answers.save(.init(step: "one", partial: false, text: "only copy", data: nil), occurrence: occurrence)
        try answers.mark(occurrence, .posted)
        XCTAssertThrowsError(try journal.deleteCompletedAnswers(occurrence, isQueued: { false }))
        try journal.update(source, "completed")
        for state in [RoutineSyncStatus.pendingDelivery, .pendingSync, .deliveryStopped, .savedLocally] {
            try answers.mark(occurrence, state)
            XCTAssertThrowsError(try journal.deleteCompletedAnswers(occurrence, isQueued: { false }))
        }
        try answers.mark(occurrence, .privateResult)
        for other in [[id(), boundary[1]], [device, id()]] {
            XCTAssertThrowsError(try AttemptJournal(root: root, boundary: other).deleteCompletedAnswers(occurrence, isQueued: { false }))
        }
        XCTAssertEqual(try answers.load(occurrence).first?.text, "only copy")
        XCTAssertThrowsError(try journal.deleteCompletedAnswers(occurrence, isQueued: { true }))
        let message = id()
        try answers.recordMessage(message, occurrence: occurrence)
        let fd = open(journal.directory.appendingPathComponent(".execution").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try journal.deleteCompletedAnswers(occurrence, isQueued: { false }))
        close(fd)
        let before = try Data(contentsOf: journal.file(source))
        try AttemptJournal(root: root, boundary: boundary).deleteCompletedAnswers(occurrence, isQueued: { false })
        XCTAssertTrue(try answers.load(occurrence).isEmpty)
        XCTAssertEqual(try answers.postedMessage(occurrence), message)
        XCTAssertEqual(try answers.status(occurrence), .privateResult)
        XCTAssertEqual(try Data(contentsOf: journal.file(source)), before)
    }

    func testSignedDraftAndProposal() async throws {
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RoutineTransport.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let client = NStackAgentClient(identity: identity, urlSession: session)
        func send(_ tool: RoutineTool, _ draft: RoutineDraft, host: String = "fixture.invalid") async throws
            -> String
        {
            let binding = WorkspaceEnrollmentBinding(
                origin: "https://" + host, workspaceId: workspace,
                appNpub: identity.npub, agentNpub: identity.npub)
            return try await client.authorRoutine(
                tool, data: JSONEncoder().encode(draft), binding: binding, channel: channel, current: { true })
        }
        let first = try await send(.draft, draft())
        XCTAssertTrue(first.contains("\"state\":\"draft\""))
        let base = RoutineDraft.Base(routine: prior, version: id(), number: 1)
        let next = try await send(.propose, draft(base))
        XCTAssertTrue(next.contains("\"number\":2"))
        let plan = try RoutinePlan(draft(base), channel: channel, agent: npub(4), proposed: true)
        let ops = try plan.operations()
        XCTAssertEqual(
            ops.compactMap { $0["table"] as? String },
            ["routine_versions", "routine_steps", "routine_steps", "routine_triggers", "routine_editions"])
        XCTAssertEqual(ops.last?["key"] as? String, plan.version)
        XCTAssertEqual((ops[0]["data"] as? RoutineObject)?["supersedes_version_id"] as? String, base.version)
        XCTAssertNil(RoutineTool(rawValue: "routine_approve"))
        XCTAssertNil(RoutineTool(rawValue: "routine_run"))
        do {
            _ = try await send(.propose, draft(), host: "encrypted.invalid")
            XCTFail()
        } catch RoutineError.unsupportedAuthority {}
        do {
            _ = try await send(.propose, draft(.init(routine: prior, version: id(), number: 2)))
            XCTFail()
        } catch RoutineError.staleVersion {}
    }

    func testApprovedEditionCannotSubstituteWorkspaceAgent() throws {
        let plan = try RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true)
        let edition = Data(try routineJSON(plan.payload()).utf8)
        try RoutineEditionReview.validate(edition, routine: plan.routine, version: plan.version,
            channel: channel, agent: npub(4), digest: plan.digest())
        XCTAssertThrowsError(try RoutineEditionReview.validate(edition, routine: plan.routine,
            version: plan.version, channel: channel, agent: npub(5), digest: plan.digest()))
    }

    func testBadGraphsAndMappings() throws {
        for bad in [
            draft(dependencies: ["unknown"]), draft(dependencies: ["choose"]),
            draft(dependencies: ["read", "read"]),
            draft(dependencies: []), draft(mapping: "read.data.secret"), draft(mapping: "input.absent"),
        ] {
            XCTAssertThrowsError(try RoutinePlan(bad, channel: channel, agent: npub(4), proposed: true))
        }
        XCTAssertThrowsError(try RoutineTool.verifyProfile(["ready": true]))
    }

    private func makeScope(_ plan: RoutinePlan, direct: Bool = false) throws -> RoutineAuthority {
        let point = P256.Signing.PrivateKey().publicKey.x963Representation
        return RoutineAuthority(
            origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: npub(3), executor: npub(4), installation: point.hexString,
            suite: InstallationChallenge.suite, fingerprint: SHA256Hex.of(point),
            routine: plan.routine, binding: id(), decision: id(), edition: plan.version, grant: direct ? plan.version : id(),
            snapshot: try plan.digest())
    }

    func testManualRequestWaitsForOriginalHostAndRejectsReplayOrChangedPreview() async throws {
        let scope = try makeScope(RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true), direct: true)
        let server = LedgerFixture(scope)
        let inputs = Data("{}".utf8)
        let host = RoutineLedger(scope: scope, executorID: server.executor,
            query: { try await server.query($0) }, transition: { try await server.send($0, $1, $2) },
            requestedOccurrence: server.occurrence)
        _ = try await server.query(.admit(trigger: "manual", source: id(), inputs: inputs, post: false))
        let run = server.occurrence
        let accepted = try await host.admit(trigger: "manual", source: run, inputs: inputs, post: false)
        XCTAssertEqual(accepted.id, run)
        do {
            _ = try await host.admit(trigger: "manual", source: run, inputs: inputs, post: true)
            XCTFail("preview upgraded")
        } catch RoutineError.unsupportedAuthority {}
        _ = try await server.send(.init(scope: scope, operation: .claim, occurrence: run), host.head(), nil)
        do {
            _ = try await host.admit(trigger: "manual", source: run, inputs: inputs, post: false)
            XCTFail("consumed request replayed")
        } catch RoutineError.unsupportedAuthority {}
        let starts = await server.claims
        XCTAssertEqual(starts, 1)
    }

    func testInterruptedScheduledSlotIsConsumedWithoutReplay() async throws {
        let scope = try makeScope(RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true))
        let server = LedgerFixture(scope)
        let host = RoutineLedger(scope: scope, executorID: server.executor,
            query: { try await server.query($0) }, transition: { try await server.send($0, $1, $2) })
        let source = id(), inputs = Data("{}".utf8)
        let slot = try await host.admit(trigger: "schedule", source: source, inputs: inputs)
        _ = try await server.send(.init(scope: scope, operation: .claim, occurrence: slot.id), host.head(), nil)
        await server.expireStart()
        do {
            _ = try await host.admit(trigger: "schedule", source: source, inputs: inputs)
            XCTFail("interrupted slot repeated")
        } catch ScheduleRecovery.alreadyStarted {}
    }

    func testDirectAssignmentAndDormantSchedules() throws {
        let plan = try RoutinePlan(branchJoinDraft(), channel: channel, agent: npub(4), proposed: true)
        let parent = try XCTUnwrap(plan.operations().first?["data"] as? RoutineObject)
        XCTAssertEqual(parent["state"] as? String, "paused")
        for direct in [true, false] {
            let scope = try makeScope(plan, direct: direct)
            let authority = RoutineReview(authority: scope, device: device, creator: id(), reviewer: "", grantee: "",
                version: plan.version, grant: scope.grant, digest: scope.snapshot, supported: Set(plan.permissions))
            if direct {
                try authority.verify(plan, expected: scope, localDevice: device)
                XCTAssertThrowsError(try authority.verify(plan, expected: scope, localDevice: id()))
            } else {
                XCTAssertThrowsError(try authority.verify(plan, expected: scope, localDevice: device))
            }
        }
        try RoutineLaunch.requireActive("active")
        for state in ["active", "paused"] {
            try RoutineLaunch.requireActive(state, queuedManual: true)
        }
        for state in ["archived", "", "unknown"] {
            XCTAssertThrowsError(try RoutineLaunch.requireActive(state, queuedManual: true))
        }
        for state in ["paused", "archived", ""] {
            XCTAssertThrowsError(try RoutineLaunch.requireActive(state))
        }
    }

    func testScheduleBackoffReleasesCapacityAndRotates() {
        let keys = (1...9).map(String.init)
        let now = ContinuousClock.now
        var queue = HostScheduleDispatch()
        let due = Date()
        let first = queue.select(keys: keys.reversed(), active: [], now: now) { _ in due }
        XCTAssertEqual(first.map { $0.0 }, Array(keys.prefix(8)))
        for (key, _) in first { queue.failed(key, now: now) }
        let next = queue.select(keys: keys, active: [], now: now.advanced(by: .seconds(15))) { _ in due }
        XCTAssertEqual(next.map { $0.0 }, ["9"])
        let retry = queue.select(keys: keys, active: ["9"], now: now.advanced(by: .seconds(45))) { _ in due }
        XCTAssertEqual(retry.count, 7)
        XCTAssertEqual(queue.select(keys: keys, active: [], now: now.advanced(by: .seconds(60))) { _ in due }.first?.0, "8")
    }

    func testScheduleClock() throws {
        let clock = ISO8601DateFormatter()
        let monday = try XCTUnwrap(clock.date(from: "2026-12-14T00:00:00Z"))
        let cursor = monday.addingTimeInterval(-6 * 86400)
        var schedule = RoutineSchedule(timezone: "Australia/Perth", weekdays: [1,2,3,4,5], hour: 8, minute: 0)
        XCTAssertNil(try schedule.due(after: monday.addingTimeInterval(-3600), now: monday.addingTimeInterval(-1)))
        XCTAssertEqual(try schedule.due(after: cursor, now: monday), monday)
        let wake = monday.addingTimeInterval(7200)
        XCTAssertEqual(try schedule.due(after: cursor, now: wake), monday)
        XCTAssertNil(try schedule.due(after: monday, now: wake))
        schedule.missed = "skip"
        XCTAssertNil(try schedule.due(after: cursor, now: wake))
        XCTAssertEqual(try schedule.due(after: cursor, now: monday.addingTimeInterval(15)), monday)
        schedule.missed = "catch_up_all"
        XCTAssertEqual(try schedule.due(after: cursor, now: wake), cursor.addingTimeInterval(86400))
        XCTAssertThrowsError(try RoutineSchedule(timezone: "local", weekdays: [1], hour: 8, minute: 0).validate())
    }

    func testScheduledWakeAndRestart() async throws {
        var definition = draft()
        definition.schedule = RoutineSchedule(timezone: "Australia/Perth", weekdays: [1,2,3,4,5], hour: 8, minute: 0)
        let plan = try RoutinePlan(definition, channel: channel, agent: npub(4), proposed: true)
        XCTAssertEqual(try plan.operations().filter { $0["table"] as? String == "routine_triggers" }.count, 2)
        let authority = try makeScope(plan)
        let driver = Fixture(scope: authority)
        let monday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T00:00:00Z"))
        let edition = try JSONSerialization.data(withJSONObject: plan.payload())
        var changed = try plan.payload()
        changed["assigned_device_id"] = id()
        XCTAssertThrowsError(try RoutinePlan(edition: JSONSerialization.data(withJSONObject: changed), scope: authority))
        changed = try plan.payload()
        var triggers = try XCTUnwrap(changed["triggers"] as? [[String: String]])
        triggers[1]["config_json"] = triggers[1]["config_json"]?.replacingOccurrences(of: #""hour":8"#, with: #""hour":7"#)
        changed["triggers"] = triggers
        XCTAssertThrowsError(try RoutinePlan(edition: JSONSerialization.data(withJSONObject: changed), scope: authority))
        func record(_ fixture: Fixture) -> ScheduledRoutine {
            ScheduledRoutine(scope: authority, edition: edition, inputs: Data(#"{"query":"open"}"#.utf8),
                             cursor: monday.addingTimeInterval(-5 * 86400), driver: fixture)
        }
        let wake = monday.addingTimeInterval(3600)
        for (machine, key) in [(id(), authority.installation), (device, "another key")] {
            do {
                try await record(driver).evaluate(now: wake, device: machine, installation: key, pool: AgentCapacityPool())
                XCTFail()
            } catch RoutineError.unsupportedAuthority {}
        }
        let pool = AgentCapacityPool()
        let key = [authority.origin, authority.service, workspace, authority.app, channel, plan.routine]
        try pool.reserveRun(key, maximum: 1)
        do {
            try await record(driver).evaluate(now: wake, device: device, installation: authority.installation, pool: pool)
            XCTFail()
        } catch is AgentCapacityPool.Full {}
        pool.releaseRun(key)
        try await record(driver).evaluate(now: wake, device: device, installation: authority.installation, pool: pool)
        do {
            try await record(driver).evaluate(now: wake.addingTimeInterval(30), device: device,
                                              installation: authority.installation, pool: AgentCapacityPool())
            XCTFail()
        } catch Fixture.Duplicate.seen {}
        let slots = await driver.slots
        XCTAssertEqual(slots, [monday])
        let history = await driver.history
        XCTAssertEqual(history.filter { $0 == "complete choose" }.count, 1)
        do {
            let revoked = Fixture(scope: authority)
            await revoked.revokeAfterClaim()
            do {
                try await record(revoked).evaluate(now: wake, device: device, installation: authority.installation, pool: pool)
                XCTFail()
            } catch RoutineError.unsupportedAuthority {}
            let stopped = await revoked.history
            XCTAssertEqual(stopped, ["begin", "claim read", "interrupted read"])
        }
    }

    func testListRoundTripAndConsolidation() async throws {
        let routine = RoutineDraft(base: nil, name: "Batches", summary: "Join", device: device,
            inputs: [], outputs: ["answer": "join.result"], steps: [
                .init(key: "source", title: "Source", prompt: "Batches", dependencies: [], permissions: [], inputs: [:]),
                .init(key: "map", title: "Map", prompt: "Process {{item}}", dependencies: ["source"],
                      permissions: [], inputs: [:], extraConfig: ["for_each": .string("source.batches")]),
                .init(key: "join", title: "Join", prompt: "Join", dependencies: ["map"],
                      permissions: [], inputs: ["results": "map.result"])
            ])
        let plan = try RoutinePlan(routine, channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let driver = Fixture(scope: scope)
        let pool = AgentCapacityPool()
        var limits = AgentCapacity()
        limits.agents = 1
        limits.reserved = 0
        try pool.configure(limits)
        let engine = ManualRoutine(pool: pool, driver: driver, scope: scope, localDevice: device)
        let output = try await engine.run(edition: JSONSerialization.data(withJSONObject: plan.payload()),
                                          occurrence: id(), inputs: Data("{}".utf8))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: output)["answer"], "Done")
        let history = await driver.history
        XCTAssertEqual(history.filter { $0 == "complete map" }.count, 1)
    }

    func testApprovedOutputAndRevocation() async throws {
        let plan = try RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true)
        let authority = try makeScope(plan)
        let driver = Fixture(scope: authority)
        let engine = ManualRoutine(
            pool: AgentCapacityPool(), driver: driver, scope: authority, localDevice: device)
        let inputs = Data(#"{"query":"open"}"#.utf8)
        var payload = try plan.payload()
        let edition = try JSONSerialization.data(withJSONObject: payload)
        payload["summary"] = "Different work"
        XCTAssertThrowsError(
            try RoutinePlan(edition: JSONSerialization.data(withJSONObject: payload), scope: authority))
        let output = try await engine.run(edition: edition, occurrence: id(), inputs: inputs)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? RoutineObject)
        XCTAssertEqual(fields["visible"] as? String, "Three priorities")
        XCTAssertEqual(fields["files"] as? [String], [driver.file])
        XCTAssertEqual(fields["folder"] as? String, driver.dir)
        let review = try await driver.review()
        XCTAssertThrowsError(try review.verify(plan, expected: authority, localDevice: id()))
        XCTAssertThrowsError(
            try review.verify(
                RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true), expected: authority,
                localDevice: device))
        let denied = RoutineReview(
            authority: authority, device: device, creator: review.creator, reviewer: review.reviewer,
            grantee: review.grantee, version: plan.version, grant: authority.grant, digest: authority.snapshot,
            supported: [])
        XCTAssertThrowsError(try denied.verify(plan, expected: authority, localDevice: device))
        await driver.revokeAfterClaim()
        do {
            _ = try await engine.run(edition: edition, occurrence: id(), inputs: inputs)
            XCTFail()
        } catch RoutineError.unsupportedAuthority {}
        let history = await driver.history
        XCTAssertEqual(
            history,
            [
                "begin", "claim read", "complete read", "claim choose", "complete choose", "begin", "claim read",
                "interrupted read",
            ])
    }
}

private actor Fixture: FxStorage {
    func read(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
              object: String, member: String?, maximum: Int) throws -> Data {
        guard scope == self.scope, object == fxDirectory, member == "sample.txt" else {
            throw RoutineError.unsupportedAuthority
        }
        return Data("hello".utf8)
    }

    func stage(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String,
               file: String, folder: String?, json: Data) throws -> (file: String, folder: String?) {
        XCTAssertEqual(scope, self.scope)
        XCTAssertEqual(file, "answer.json")
        XCTAssertEqual(folder, "answers")
        XCTAssertEqual(json, Data(#""HELLO""#.utf8))
        return (self.file, dir)
    }

    let scope: RoutineAuthority
    let file = id(), dir = id(), reviewer = id(), author = id()
    var history = [String]()
    var revoke = false, revoked = false
    init(scope: RoutineAuthority) { self.scope = scope }
    func revokeAfterClaim() { revoke = true }
    func review() throws -> RoutineReview {
        .init(
            authority: scope, device: device, creator: author, reviewer: reviewer, grantee: reviewer,
            version: scope.edition, grant: revoked ? id() : scope.grant, digest: scope.snapshot,
            supported: ["tasks.read", "fx.read", "fx.write"])
    }
    enum Duplicate: Error { case seen }
    var occurrences = Set<String>()
    var slots = [Date]()
    func begin(_ scope: RoutineAuthority, occurrence: String, inputs: Data, scheduledAt: Date?) throws {
        guard occurrences.insert(occurrence).inserted else { throw Duplicate.seen }
        if let scheduledAt { slots.append(scheduledAt) }
        history.append("begin")
    }
    func claim(_ consent: RoutineConsent, step: String) -> RoutineAuthority.Head {
        XCTAssertEqual(consent.scope, scope)
        XCTAssertEqual(consent.operation, .claim)
        history.append("claim " + step)
        revoked = revoke
        return .started(
            previous: id(), occurrence: consent.occurrence)
    }
    func restrictedAgent(scope: RoutineAuthority, startEvent: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) throws -> RoutineResult {
        XCTAssertEqual(scope, self.scope)
        guard case .started(_, let occurrence) = startEvent, occurrences.contains(occurrence), !revoked else {
            throw RoutineError.unsupportedAuthority
        }
        if prompt == "Batches" { return .init(result: "ready", data: Data(#"{"batches":[1,2,3]}"#.utf8)) }
        if prompt.hasPrefix("Process ") { return .init(result: prompt) }
        if prompt == "Join" {
            let joined = try JSONDecoder().decode([String: String].self, from: inputs)
            XCTAssertEqual(joined["results"], #"["Process 1","Process 2","Process 3"]"#)
            return .init(result: "Done")
        }
        if prompt == "Read tasks" {
            XCTAssertEqual(permissions, ["tasks.read"])
            XCTAssertEqual(String(decoding: inputs, as: UTF8.self), #"{"filter":"open"}"#)
            return .init(result: "Found", data: Data("[1,2,3]".utf8), files: [file], dir: dir)
        }
        XCTAssertEqual(permissions, [])
        XCTAssertEqual(String(decoding: inputs, as: UTF8.self), #"{"tasks":[1,2,3]}"#)
        return .init(result: "Three priorities")
    }
    func complete(
        _ scope: RoutineAuthority, startEvent: RoutineAuthority.Head, step: String, result: RoutineResult,
        finalOutputs: Data?
    ) {
        XCTAssertEqual(finalOutputs != nil, step == "choose" || step == "join")
        history.append("complete " + step)
    }
    func interrupted(_ scope: RoutineAuthority, occurrence: String, step: String) {
        history.append("interrupted " + step)
    }
}

extension RoutineEngineTests {
    private func signedWorker() throws -> FxWorker {
        guard let path = ProcessInfo.processInfo.environment["FX_TEST_HELPER"] else {
            throw XCTSkip("Set FX_TEST_HELPER to the signed nested executable")
        }
        let executable = URL(fileURLWithPath: path)
        let host = (0..<5).reduce(executable) { url, _ in url.deletingLastPathComponent() }
        let info = host.appendingPathComponent("Info.plist")
        let fields = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any]
        return FxWorker(executable: executable, expectedIdentifier: fields?["AmbulandoFxIdentifier"] as? String
            ?? "studio.otherstuff.ambulando.mac.fx")
    }

    func testFxScopedTransform() async throws {
        let worker = try signedWorker()
        let source = #"{"directory":"\#(fxDirectory)","folder":"answers","label":"Answer","member":"sample.txt","operation":"uppercase","output":"answer.json"}"#
        let spec = RoutineDraft(base: nil, name: "Example", summary: "Uppercase", device: device,
            inputs: [], outputs: ["visible": "choose.result", "files": "choose.files", "dir": "choose.dir", "data": "choose.data"],
            steps: [.init(key: "choose", title: "Choose", prompt: "Uppercase", dependencies: [],
                permissions: ["fx.read", "fx.write"], inputs: [:], functionSource: source)])
        let plan = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let driver = Fixture(scope: scope)
        let engine = ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope, localDevice: device, fx: worker)
        let edition = try JSONSerialization.data(withJSONObject: plan.payload())
        let output = try await engine.run(edition: edition, occurrence: id(), inputs: Data("{}".utf8))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? RoutineObject)
        XCTAssertEqual(fields["visible"] as? String, "Answer HELLO")
        XCTAssertEqual(fields["data"] as? String, "HELLO")
        XCTAssertEqual(fields["files"] as? [String], [driver.file])
        XCTAssertEqual(fields["dir"] as? String, driver.dir)
        let changed = String(decoding: edition, as: UTF8.self).replacingOccurrences(of: "sample.txt", with: "other.txt")
        XCTAssertThrowsError(try RoutinePlan(edition: Data(changed.utf8), scope: scope))
        let outside = source.replacingOccurrences(of: fxDirectory, with: id())
        do {
            _ = try await worker.execute(outside, inputs: Data("{}".utf8), driver: driver, scope: scope,
                startEvent: .started(previous: id(), occurrence: id()), step: "choose", verify: {})
            XCTFail("Unapproved object was accessible")
        } catch RoutineError.unsupportedAuthority {}
        for unsafe in ["../outside", "/etc/hosts", "a/b", ".."] {
            let bad = source.replacingOccurrences(of: "sample.txt", with: unsafe)
            XCTAssertThrowsError(try FxProgram.parse(bad, digest: FxProgram.digest(bad)))
        }
    }

    func testFxLimits() async throws {
        var worker = try signedWorker()
        let source = #"{"input":"text","label":"Result","operation":"lowercase"}"#
        let data = Data(#"{"text":"HI"}"#.utf8)
        let request = try FxRequest(source: source, digest: FxProgram.digest(source), arguments: data, content: nil)
        let reply = try await worker.invoke(request)
        XCTAssertEqual(reply.result, "Result hi")
        do {
            _ = try await worker.invoke(FxRequest(source: source, digest: "bad", arguments: data, content: nil))
            XCTFail()
        } catch FxError.invalid {}
        let text = String(repeating: "🐝Z", count: 80000)
        let long = try await worker.invoke(FxRequest(source: source, digest: FxProgram.digest(source),
            arguments: JSONEncoder().encode(["text": text]), content: nil))
        XCTAssertEqual(long.result, "Result " + text.lowercased())
        worker.timeout = .zero
        do { _ = try await worker.invoke(request); XCTFail() } catch FxError.timeout {}
        let normal = try signedWorker()
        let job = Task { try await normal.invoke(request) }
        try await Task.sleep(for: .milliseconds(2))
        job.cancel()
        do { _ = try await job.value; XCTFail() } catch is CancellationError {}
    }

    func testFxIndependentQueue() async throws {
        let pool = AgentCapacityPool()
        XCTAssertEqual(pool.settings.functions, 5)
        var limits = AgentCapacity()
        limits.functions = 1
        limits.queued = 1
        try pool.configure(limits)
        func ticket() -> AgentCapacityPool.Ticket { .init(lane: [id()], interactive: false, created: 0) }
        let first = ticket(), next = ticket(), agent = ticket()
        try pool.submitRoutine(first, function: true)
        try pool.submitRoutine(agent)
        XCTAssertTrue(pool.hasPermit(agent))
        try pool.submitRoutine(next, function: true)
        XCTAssertThrowsError(try pool.submitRoutine(ticket(), function: true))
        pool.finish(first)
        var permits = next.signal.stream.makeAsyncIterator()
        let granted = await permits.next() != nil
        XCTAssertTrue(granted)
        pool.finish(next)
        pool.finish(agent)
    }
}

private actor LedgerFixture {
    private var expiry = Date().addingTimeInterval(100)
    private var rejectCompletion = false
    private(set) var renewals = 0
    private var priorClaim: String?
    func simulateLongRun() {
        expiry = Date().addingTimeInterval(40)
        rejectCompletion = true
    }
    func expireStart() { expiry = Date().addingTimeInterval(-120) }
    func acceptWithoutAcknowledgement(_ inline: Data) throws {
        stored = try JSONSerialization.jsonObject(with: inline) as? RoutineObject
        completion = id()
    }
    var reassigned = false
    func reassign() { reassigned = true }
    func replaceStart() { claim = id() }
    let scope: RoutineAuthority
    let executor: String
    let occurrence = id()
    let admittedScope: String
    var assignment = id(), claim: String?, completion: String?
    var admission: RoutineObject?
    var stored: RoutineObject?
    var messages = Set<String>()
    var deliveries = 0
    var claims = 0
    init(_ authority: RoutineAuthority, scopeID: String = id()) {
        admittedScope = scopeID
        scope = authority
        executor = authority.workspaceDevice == true ? authority.binding : id()
    }

    var pins: [String: String] {
        ["channel_id": scope.channel, "binding_id": scope.binding, "subject_id": scope.routine,
         "subject_field": "routine_id", "family": "routine_decisions", "decision_id": scope.decision,
         "version_id": scope.edition, "grant_id": scope.grant, "payload_sha256": scope.snapshot]
    }

    func publish(_ chat: RoutineChat) throws -> String {
        XCTAssertEqual(chat.run["run_id"], occurrence)
        XCTAssertEqual(chat.body, (stored?["delivery"] as? RoutineObject)?["body"] as? String)
        XCTAssertTrue(messages.insert(occurrence).inserted, "Lost acknowledgement must not duplicate a post")
        throw URLError(.networkConnectionLost)
    }

    func query(_ action: LedgerQuery) throws -> Data {
        let (url, body) = try action.request(scope)
        XCTAssertEqual(url.host, "fixture.invalid")
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? RoutineObject)
        var value: RoutineObject
        switch action {
        case .binding:
            value = ["action": "enroll", "executor_id": executor, "binding_id": scope.binding,
                "channel_id": scope.channel, "device_suite": scope.suite,
                "public_key": scope.installation, "verified_fingerprint": scope.fingerprint]
        case .inspect:
            var intent = pins
            if reassigned { intent["decision_id"] = id(); intent["version_id"] = id() }
            intent["action"] = completion != nil ? "complete" : claim != nil ? "claim" : "assign"
            intent["occurrence_id"] = occurrence
            if let priorClaim, completion == nil {
                intent["action"] = "renew"
                intent["previous_id"] = priorClaim
            }
            value = ["head": ["id": completion ?? claim ?? assignment, "intent": intent,
                "expires_at": ISO8601DateFormatter().string(from: expiry)] as RoutineObject]
        case .prepareChat(let requested):
            XCTAssertEqual(requested, occurrence)
            XCTAssertEqual(request["action"] as? String, "prepare_chat")
            XCTAssertNotNil(completion)
            XCTAssertNotNil(stored?["delivery"])
            deliveries += 1
            value = messages.contains(requested) ? ["message_id": occurrence] : ["message_id": NSNull()]
        case .admit(let trigger, _, _, _):
            XCTAssertTrue(url.path.hasSuffix("/execution/admission"))
            var row = request
            row["workspace_id"] = scope.workspace
            row["app_npub"] = scope.app
            row["decision_id"] = scope.decision
            row["occurrence_id"] = occurrence
            row["scope_id"] = admittedScope
            row["kind"] = trigger
            if let admission {
                guard try routineJSON(admission) == routineJSON(row) else { throw RoutineError.unsupportedAuthority }
            }
            admission = row
            value = ["occurrence_id": occurrence]
        case .read(let requested):
            XCTAssertEqual(requested, occurrence)
            value = ["admission": try XCTUnwrap(admission)]
            value["claim_id"] = claim
            value["start_id"] = claim
            if let completion, let stored {
                var intent = pins
                intent["action"] = "complete"
                intent["occurrence_id"] = occurrence
                intent["result_sha256"] = SHA256Hex.of(Data(try routineJSON(stored).utf8))
                value["completion"] = completion
                value["intent"] = intent
                value["result"] = stored
            }
        case .pending:
            value = ["pending": claim == nil ? [admission].compactMap { $0 } : []]
        }
        return Data(try routineJSON(value).utf8)
    }

    func storedJSON() throws -> String? { try stored.map { try routineJSON($0) } }

    /// The ledger history item shape clients parse: admission, completion event and inline result.
    func historyItemJSON() throws -> String? {
        guard let admission, let stored, let completion else { return nil }
        return try routineJSON(["admission": admission, "completion": completion, "result": stored] as RoutineObject)
    }

    func send(_ consent: RoutineConsent, _ head: RoutineAuthority.Head, _ inline: Data?) throws -> Data {
        XCTAssertEqual(consent.scope, scope)
        XCTAssertEqual(consent.occurrence, occurrence)
        switch consent.operation {
        case .claim:
            guard claim == nil, head == .ready(previous: assignment) else { throw RoutineError.staleVersion }
            claims += 1
            let event = id()
            claim = event
            return Data(try routineJSON(["id":event]).utf8)
        case .complete(let digest):
            guard case .started(let previous, _) = head, previous == claim, completion == nil
            else { throw RoutineError.staleVersion }
            if rejectCompletion {
                rejectCompletion = false
                throw URLError(.notConnectedToInternet)
            }
            let bytes = try XCTUnwrap(inline)
            XCTAssertEqual(SHA256Hex.of(bytes), digest)
            stored = try JSONSerialization.jsonObject(with: bytes) as? RoutineObject
            completion = id()
            throw URLError(.networkConnectionLost)
        default: throw RoutineError.unsupportedAuthority
        }
    }
}

extension RoutineEngineTests {
    func testMixedAgentLaunchPreservesReviewedPermissions() throws {
        let draft = RoutineDraft(base: nil, name: "Mixed", summary: "Test", device: device, inputs: [],
            outputs: ["answer":"review.result"], steps: [
                .init(key: "ask", title: "Ask", prompt: "Summarize", dependencies: [], permissions: [],
                      inputs: [:], provider: "apple_on_device"),
                .init(key: "review", title: "Review", prompt: "Review", dependencies: ["ask"],
                      permissions: ["document.read"], inputs: ["text":"ask.result"])
            ])
        let plan = try RoutinePlan(draft, channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let request = try RoutineLaunch(origin: scope.origin, service: scope.service, workspace: workspace,
            app: scope.app, channel: channel, owner: scope.owner, executor: scope.executor, point: scope.installation,
            fingerprint: scope.fingerprint, routine: plan.routine, binding: device, decision: id(),
            version: plan.version, grant: id(), digest: plan.digest(), creator: id(), reviewer: id(),
            edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id())
        XCTAssertEqual(try request.validate().permissions, ["document.read"])
    }

    func testSingleClaimJSONAgentToSandboxAndLostCompletionReply() async throws {
        let spec = RoutineDraft(base: nil, name: "Transform", summary: "Test", device: device, inputs: [],
            outputs: ["answer":"choose.data"], steps: [
                .init(key: "ask", title: "Ask", prompt: "Say hello", dependencies: [], permissions: [],
                      inputs: [:], provider: "apple_on_device"),
                .init(key: "choose", title: "Uppercase", prompt: "Transform", dependencies: ["ask"],
                      permissions: [], inputs: ["text":"ask.data"],
                      functionSource: #"{"input":"text","label":"Answer","operation":"uppercase"}"#)
            ])
        let plan = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let server = LedgerFixture(scope)
        let ledger = RoutineLedger(scope: scope, executorID: server.executor, query: {
            try await server.query($0)
        }, transition: { try await server.send($0, $1, $2) })
        let reviewer = Fixture(scope: scope)
        let edition = Data(try routineJSON(plan.payload()).utf8)
        let source = id()
        func run() async throws -> Data {
            let driver = LedgerRoutineDriver(ledger: ledger, authority: { try await reviewer.review() },
                provider: "apple_on_device", agent: { _, _ in
                    try routineAgentResult(Data(#"{"result":"Hello","data":"hello"}"#.utf8))
                })
            return try await ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope,
                localDevice: device, fx: signedWorker()).run(edition: edition, occurrence: source, inputs: Data("{}".utf8))
        }
        let output = try await run()
        XCTAssertEqual(String(decoding: output, as: UTF8.self), #"{"answer":"HELLO"}"#)
        do { _ = try await run(); XCTFail("replayed") } catch let error as RoutineLaunchFailure { XCTAssertTrue(error.message.contains("already exists")) }
        let claims = await server.claims
        XCTAssertEqual(claims, 1)
        XCTAssertThrowsError(try routineAgentResult(Data(#"{"result":"x","data":null,"files":[]}"#.utf8)))
    }

    func testScheduledMachineUpgradeAgentToFxAndReceipt() async throws {
        var spec = RoutineDraft(base: nil, name: "Transform", summary: "Test", device: device, inputs: [],
            outputs: ["answer":"choose.data"], steps: [
                .init(key: "ask", title: "Ask", prompt: "Say hello", dependencies: [], permissions: [],
                      inputs: [:], provider: "apple_on_device"),
                .init(key: "choose", title: "Uppercase", prompt: "Transform", dependencies: ["ask"],
                      permissions: [], inputs: ["text":"ask.data"],
                      functionSource: #"{"input":"text","label":"Answer","operation":"uppercase"}"#)
            ])
        spec.manualTriggerExtra = ["post_to_chat": .bool(false)]
        spec.schedule = RoutineSchedule(timezone: "UTC", weekdays: [1,2,3,4,5,6,7], hour: 8, minute: 0)
        let plan = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapping = SyntheticAgentWrappingKeyStore(status: .loginKeychainOnly(
            bundleIdentifier: AgentDataProtectionWrappingKeyStore.helperBundleIdentifier, reason: "ad hoc"))
        let vault = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)
        let agent = try LocalAgentIdentity.loadOrCreate(secretStore: vault)
        let machine = try RoutineMachine(store: vault)
        XCTAssertNotEqual(agent.publicKeyHex, machine.publicKey)
        let request = try RoutineLaunch(origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: npub(3), executor: npub(4), point: machine.publicKey,
            fingerprint: machine.fingerprint, routine: plan.routine, binding: device, decision: id(),
            version: plan.version, grant: id(), digest: plan.digest(), creator: id(), reviewer: id(),
            edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id(), workspaceDevice: true)
        _ = try request.graph()
        let scope = request.scope
        var posting = spec
        posting.manualTriggerExtra = ["post_to_chat": .bool(true)]
        let invalidPlan = try RoutinePlan(posting, channel: channel, agent: npub(4), proposed: true)
        var scheduledPost = request
        scheduledPost.trigger = "schedule"
        XCTAssertThrowsError(try RoutineDelivery(scheduledPost, plan: invalidPlan))
        let slot = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T08:00:00Z"))
        let entry = HostSchedule(request: request, cursor: slot.addingTimeInterval(-60))
        let key = try entry.key
        let host = try LocalAgentRegistry(hostRoot: root, baseParent: root.appendingPathComponent("homes"), secretStore: vault)
        let enabled = try await host.updateSchedule(key: key, enable: true, request: request)
        XCTAssertEqual(enabled, Data([1]))
        XCTAssertNotNil(try HostSchedule.load(vault)[key])
        await host.shutdownAll()
        // Reopen an overdue slot without a matching local executor. The
        // host must leave its cursor intact and expose the failure.
        try HostSchedule.save([key:entry], to: vault)
        let reopened = EncryptedLocalAgentSecretStore(hostRoot: root, wrappingKeys: wrapping)
        XCTAssertEqual(try RoutineMachine(store: reopened).publicKey, machine.publicKey)
        XCTAssertEqual(try LocalAgentIdentity.loadOrCreate(secretStore: reopened).npub, agent.npub)
        let restarted = try LocalAgentRegistry(hostRoot: root, baseParent: root.appendingPathComponent("homes"), secretStore: reopened)
        let loop = Task { await restarted.runHostSchedules() }
        for _ in 0..<100 {
            if try HostSchedule.load(reopened)[key]?.failure != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        loop.cancel()
        await loop.value
        let saved = try XCTUnwrap(HostSchedule.load(reopened)[key])
        XCTAssertEqual(saved.failure, 2)
        XCTAssertEqual(saved.cursor, entry.cursor)
        try await restarted.retireSchedule(key: key, scope: scope, state: "paused")
        XCTAssertNotNil(try HostSchedule.load(reopened)[key])
        try await restarted.retireSchedule(key: key, scope: scope, state: "archived")
        let stopped = try await restarted.updateSchedule(key: key, enable: nil, request: nil)
        XCTAssertEqual(stopped, Data([0]))
        XCTAssertNil(try HostSchedule.load(reopened)[key])
        await restarted.shutdownAll()
        XCTAssertEqual(try saved.request.validate().draft.schedule?.due(after: saved.cursor, now: slot), slot)
        XCTAssertNil(try Data(contentsOf: reopened.url).range(of: Data("Say hello".utf8)))
        XCTAssertEqual(saved.request.scope.workspaceDevice, true)
        let installed = try RoutineMachine(store: reopened)
        let server = LedgerFixture(scope)
        let ledger = RoutineLedger(scope: scope, executorID: server.executor, query: {
            let request = try installed.request(.query($0), scope: scope)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return try await server.query($0)
        }, transition: { consent, head, inline in
            let auth = try RoutineAuthentication.offline(scope: scope, head: head).authorize(
                consent.operation, occurrence: consent.occurrence, requested: scope, inline: inline,
                installation: installed, executor: { _ in throw RoutineError.unsupportedAuthority },
                consent: { consent }, currentHead: { head })
            let request = try installed.request(.transition(auth), scope: scope)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return try await server.send(consent, head, inline)
        })
        let reviewer = Fixture(scope: scope)
        let edition = saved.request.edition
        let source = try RoutineWake.source(origin: scope.origin, service: scope.service, workspace: workspace,
            app: scope.app, channel: channel, routine: plan.routine, version: plan.version, slot: slot)
        func run() async throws -> Data {
            let driver = LedgerRoutineDriver(ledger: ledger, authority: { try await reviewer.review() },
                provider: "apple_on_device", agent: { _, _ in
                    try routineAgentResult(Data(#"{"result":"Hello","data":"hello"}"#.utf8))
                })
            var scheduled = saved.request
            scheduled.trigger = "schedule"
            scheduled.slot = slot
            await driver.configure(delivery: try RoutineDelivery(scheduled, plan: plan), store: reopened, journal: nil)
            return try await ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope,
                localDevice: device, fx: signedWorker()).run(edition: edition, occurrence: source, inputs: Data("{}".utf8), scheduledAt: slot)
        }
        let output = try await run()
        XCTAssertEqual(String(decoding: output, as: UTF8.self), #"{"answer":"HELLO"}"#)
        do { _ = try await run(); XCTFail("replayed") } catch ScheduleRecovery.completed {}
        let receipt = try await ledger.read(.read(server.occurrence))
        XCTAssertNotNil(receipt["completion"])
        let terminal = try XCTUnwrap(receipt["result"] as? RoutineObject)
        let steps = try XCTUnwrap(terminal["steps"] as? RoutineObject)
        let function = try XCTUnwrap(steps["choose"] as? RoutineObject)
        XCTAssertNotNil(function["result"])
        XCTAssertNil(terminal["delivery"])
        XCTAssertEqual(terminal["post_to_chat"] as? Bool, false)
        let claims = await server.claims
        XCTAssertEqual(claims, 1)
        XCTAssertThrowsError(try routineAgentResult(Data(#"{"result":"x","data":null,"files":[]}"#.utf8)))
    }

    func testTriggersAndConditions() throws {
        let actor = id(), parent = id()
        var spec = draft()
        spec.triggers = [.init(kind: .api, source: actor, version: nil), .init(kind: .routine, source: parent, version: nil)]
        let plan = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let roundTrip = try RoutinePlan(edition: Data(routineJSON(plan.payload()).utf8), scope: scope)
        let event = id()
        func key(_ source: String, _ path: [String]) throws -> String {
            try RoutineInvocation(kind: path.isEmpty ? .api : .routine, source: source, event: event, version: nil,
                scope: scope, device: device, inputs: Data(), ancestors: path)
                .occurrence(plan: roundTrip, expected: scope, machine: device)
        }
        XCTAssertEqual(try key(actor, []), try key(actor, []))
        XCTAssertThrowsError(try key(id(), []))
        XCTAssertThrowsError(try key(parent, [scope.routine, parent]))
        XCTAssertThrowsError(try key(parent, [parent, parent]))
        XCTAssertThrowsError(try key(parent, (0..<7).map { _ in id() } + [parent]))
        for kind in [RoutineAction.Kind.document, .html_artefact, .napplet, .file_data] {
            let action = RoutineAction(kind: kind, target: id(), revision: 1, whenTrue: "ok")
            try action.checkCondition(Data(#"{"ok":true}"#.utf8))
            XCTAssertThrowsError(try action.checkCondition(Data(#"{"ok":1}"#.utf8)))
            XCTAssertThrowsError(try action.checkCondition(Data(#"{"ok":false}"#.utf8)))
        }
    }
}

private struct FixtureActions: RoutineActionDriver {
    let next: ManualRoutine
    let edition: Data
    let asset: Data
    func read(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
              inputs: Data) throws -> (target: String, revision: Int, result: RoutineResult) {
        (action.target, action.revision, try action.decode(asset, scope: scope, inputs: inputs))
    }
    func child(_ action: RoutineAction, scope: RoutineAuthority, startEvent: RoutineAuthority.Head,
               step: String) -> (engine: ManualRoutine, edition: Data) { (next, edition) }
}

extension RoutineEngineTests {
    func testMappedReadAndChildWithOnePermit() async throws {
        let pool = AgentCapacityPool()
        var settings = AgentCapacity()
        settings.agents = 1
        settings.reserved = 0
        try pool.configure(settings)
        let parentID = id(), file = id()
        let raw = Data(#"{"value":"hello"}"#.utf8)
        let asset: RoutineObject = [
            "file": ["id": file, "workspace_id": workspace, "channel_id": channel, "row_version":"2"],
            "object": ["encoding":"base64","base64_data":raw.base64EncodedString(),"sha256_hex":SHA256Hex.of(raw)]
        ]
        let bytes = Data(try routineJSON(asset).utf8)
        let childDraft = RoutineDraft(base: nil, name: "Child", summary: "Pass through", device: device,
            inputs: ["word"], outputs: ["answer":"ask.data"], steps: [
                .init(key: "ask", title: "Ask", prompt: "Echo", dependencies: [], permissions: [],
                      inputs: ["word":"input.word"])
            ], triggers: [.init(kind: .routine, source: parentID, version: nil)])
        let child = try RoutinePlan(childDraft, channel: channel, agent: npub(4), proposed: true)
        let spec = RoutineDraft(base: .init(routine: parentID, version: id(), number: 1),
            name: "Parent", summary: "Read field", device: device, inputs: ["key"], outputs: ["answer":"call.data"],
            steps: [
                .init(key: "get", title: "Read", prompt: "Select field", dependencies: [],
                      permissions: ["file_data.read"], inputs: ["field":"input.key"],
                      action: .init(kind: .file_data, target: file, revision: 2)),
                .init(key: "call", title: "Child", prompt: "Echo", dependencies: ["get"],
                      permissions: ["routine.invoke"], inputs: ["word":"get.data"],
                      action: .init(kind: .trigger_routine, target: child.routine, revision: child.number,
                                    edition: child.version, digest: try child.digest()))
            ])
        let parent = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
        let point = P256.Signing.PrivateKey().publicKey.x963Representation
        func engine(_ plan: RoutinePlan, actions: FixtureActions?) throws -> ManualRoutine {
            let launch = try RoutineLaunch(origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
                app: npub(2), channel: channel, owner: npub(3), executor: npub(4), point: point.hexString,
                fingerprint: SHA256Hex.of(point), routine: plan.routine, binding: device, decision: id(),
                version: plan.version, grant: id(), digest: plan.digest(), creator: id(), reviewer: id(),
                edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id())
            let server = LedgerFixture(launch.scope)
            let ledger = RoutineLedger(scope: launch.scope, executorID: server.executor,
                query: { try await server.query($0) }, transition: { try await server.send($0,$1,$2) })
            let driver = LedgerRoutineDriver(ledger: ledger, authority: { launch.review }, actions: actions,
                provider: nil, agent: { _, args in
                    XCTAssertEqual(String(decoding: args, as: UTF8.self), #"{"word":"hello"}"#)
                    return RoutineResult(result: "Echo", data: Data(#""hello""#.utf8))
                })
            return ManualRoutine(pool: pool, driver: driver, scope: launch.scope, localDevice: device)
        }
        let next = try engine(child, actions: nil)
        let actions = FixtureActions(next: next, edition: Data(try routineJSON(child.payload()).utf8), asset: bytes)
        let runner = try engine(parent, actions: actions)
        let stale = RoutineAction(kind: .file_data, target: file, revision: 3)
        XCTAssertThrowsError(try stale.decode(bytes, scope: runner.scope, inputs: Data("{}".utf8)))
        let output = try await runner.run(edition: Data(routineJSON(parent.payload()).utf8),
            occurrence: id(), inputs: Data(#"{"key":"value"}"#.utf8))
        XCTAssertEqual(String(decoding: output, as: UTF8.self), #"{"answer":{"answer":"hello"}}"#)
    }
}

// MARK: - Per-step agents, parallel joins, failure history, shared v6 fixture

private actor StepProbe {
    var running = 0, peak = 0
    var calls = [String: (agent: String, inputs: String)]()
    func enter(_ step: String, agent: String, inputs: Data) {
        running += 1
        peak = max(peak, running)
        calls[step] = (agent, String(decoding: inputs, as: UTF8.self))
    }
    func leave() { running -= 1 }
}

extension RoutineEngineTests {
    private func sharedFixture() throws -> RoutineObject {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/routine-v6-canonical.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? RoutineObject)
    }

    private func fixtureScope(routine: String, edition: String, channel: String, executor: String,
                              snapshot: String) -> RoutineAuthority {
        let point = P256.Signing.PrivateKey().publicKey.x963Representation
        return RoutineAuthority(
            origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: npub(3), executor: executor, installation: point.hexString,
            suite: InstallationChallenge.suite, fingerprint: SHA256Hex.of(point),
            routine: routine, binding: id(), decision: id(), edition: edition, grant: id(), snapshot: snapshot)
    }

    func testSharedV6FixtureRoundTripsPerStepAgentsAndUnknownConfig() throws {
        let fixture = try sharedFixture()
        let fixtureChannel = try XCTUnwrap(fixture["channel_id"] as? String)
        for name in ["simple_daily_v1", "branch_join_v1", "branch_join_edited_v2"] {
            let sample = try XCTUnwrap(fixture[name] as? RoutineObject)
            let payload = try XCTUnwrap(sample["payload"] as? RoutineObject)
            let canonical = try routineJSON(payload)
            let expected = try XCTUnwrap(sample["definition_sha256"] as? String)
            XCTAssertEqual(SHA256Hex.of(Data(canonical.utf8)), expected, name)
            let steps = try XCTUnwrap(payload["steps"] as? [RoutineObject])
            let first = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(try XCTUnwrap(steps.first?["config_json"] as? String).utf8)) as? RoutineObject)
            let executor = try XCTUnwrap(first["agent"] as? String)
            let scope = fixtureScope(routine: try XCTUnwrap(payload["routine_id"] as? String),
                                     edition: try XCTUnwrap(payload["version_id"] as? String),
                                     channel: fixtureChannel, executor: executor, snapshot: expected)
            let plan = try RoutinePlan(edition: Data(canonical.utf8), scope: scope)
            // Byte-exact canonical re-emission keeps unknown config keys and per-step agents.
            XCTAssertEqual(try routineJSON(plan.payload()), canonical, name)
            XCTAssertEqual(try plan.digest(), expected, name)
            let version = try XCTUnwrap(plan.operations().first { $0["table"] as? String == "routine_versions" })
            XCTAssertEqual((version["data"] as? RoutineObject)?["permissions_sha256"] as? String,
                           sample["permissions_sha256"] as? String, name)
            XCTAssertEqual(plan.order.map { plan.effectiveAgent(for: $0) },
                           try steps.map { step in
                               let config = try JSONSerialization.jsonObject(
                                   with: Data((step["config_json"] as! String).utf8)) as! RoutineObject
                               return config["agent"] as! String
                           }.reordered(by: plan.order.map(\.key), keys: steps.map { $0["step_key"] as! String }))
            // The approved executor must be the primary step agent.
            XCTAssertThrowsError(try RoutinePlan(edition: Data(canonical.utf8), scope: fixtureScope(
                routine: scope.routine, edition: scope.edition, channel: fixtureChannel,
                executor: npub(9), snapshot: expected)))
            // Tampering with any byte fails the pinned digest.
            var altered = payload
            altered["summary"] = "tampered"
            let tampered = try routineJSON(altered)
            XCTAssertThrowsError(try RoutinePlan(edition: Data(tampered.utf8), scope: scope))
        }
        let join = try XCTUnwrap(fixture["branch_join_v1"] as? RoutineObject)
        let joinPayload = try XCTUnwrap(join["payload"] as? RoutineObject)
        for (field, replacement) in [("kind", "webhook_magic")] {
            var payload = joinPayload
            var steps = try XCTUnwrap(payload["steps"] as? [RoutineObject])
            steps[0][field] = replacement
            payload["steps"] = steps
            let bytes = Data(try routineJSON(payload).utf8)
            let first = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data((steps[0]["config_json"] as! String).utf8)) as? RoutineObject)
            XCTAssertThrowsError(try RoutinePlan(edition: bytes, scope: fixtureScope(
                routine: payload["routine_id"] as! String, edition: payload["version_id"] as! String,
                channel: fixtureChannel, executor: first["agent"] as! String, snapshot: SHA256Hex.of(bytes))),
                "unsupported step kind must fail closed")
        }
        var payload = joinPayload
        var triggers = try XCTUnwrap(payload["triggers"] as? [[String: String]])
        triggers.append(["trigger_key": "webhook", "kind": "webhook", "config_json": "{}"])
        payload["triggers"] = triggers
        let bytes = Data(try routineJSON(payload).utf8)
        let steps = try XCTUnwrap(payload["steps"] as? [RoutineObject])
        let first = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data((steps[0]["config_json"] as! String).utf8)) as? RoutineObject)
        XCTAssertThrowsError(try RoutinePlan(edition: bytes, scope: fixtureScope(
            routine: payload["routine_id"] as! String, edition: payload["version_id"] as! String,
            channel: fixtureChannel, executor: first["agent"] as! String, snapshot: SHA256Hex.of(bytes))),
            "unsupported trigger kind must fail closed")
    }

    private func branchJoinDraft(failing: Bool = false) -> RoutineDraft {
        RoutineDraft(base: nil, name: "Briefing", summary: "Fan out and join", device: device,
            inputs: [], outputs: ["final": "ada.result"], steps: [
                .init(key: "socrates", title: "Review", prompt: "Review repos", dependencies: [],
                      permissions: [], inputs: [:], agent: npub(4)),
                .init(key: "rick", title: "Brief", prompt: "Brief", dependencies: ["socrates"],
                      permissions: [], inputs: ["review": "socrates.result"], agent: npub(11)),
                .init(key: "brick", title: failing ? "Fail" : "Risks", prompt: failing ? "Fail" : "Risks",
                      dependencies: ["socrates"], permissions: [], inputs: ["review": "socrates.result"],
                      agent: npub(12)),
                .init(key: "ada", title: "Join", prompt: "Join", dependencies: ["rick", "brick"],
                      permissions: [], inputs: ["briefing": "rick.result", "risks": "brick.result"],
                      agent: npub(13)),
            ], schedule: .init(timezone: "Australia/Perth", weekdays: [1, 2, 3, 4, 5, 6, 7], hour: 6, minute: 0))
    }

    /// Set ROUTINE_SAMPLE_DIR to write the serialized ledger history items for cross-client parity.
    private func writeSample(_ name: String, _ json: String?) throws {
        guard let dir = ProcessInfo.processInfo.environment["ROUTINE_SAMPLE_DIR"], let json else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    private func runBranchJoin(failing: Bool, piFailure: Bool = false, scheduledAt: Date? = nil) async throws
        -> (Result<Data, Error>, StepProbe, RoutineObject?)
    {
        let plan = try RoutinePlan(branchJoinDraft(failing: failing), channel: channel, agent: npub(4), proposed: true)
        XCTAssertEqual(plan.allAgents, [npub(4), npub(11), npub(12), npub(13)].sorted())
        let scope = try makeScope(plan)
        let server = LedgerFixture(scope)
        let ledger = RoutineLedger(scope: scope, executorID: server.executor, query: {
            try await server.query($0)
        }, transition: { try await server.send($0, $1, $2) })
        let reviewer = Fixture(scope: scope)
        let probe = StepProbe()
        let driver = LedgerRoutineDriver(ledger: ledger, authority: { try await reviewer.review() }) {
            step, agent, inputs, _, _ in
            await probe.enter(step.key, agent: agent, inputs: inputs)
            defer { Task { await probe.leave() } }
            if step.key == "rick" || step.key == "brick" { try await Task.sleep(for: .milliseconds(300)) }
            if step.prompt == "Fail" {
                if piFailure {
                    return try LocalAgentHostEngine.parseRoutinePiOutput(
                        #"{"status":"failed","completionError":"non_final_stop","answer":{"text":"private","stopReason":"length"},"detail":"secret","outputLimit":8192}"#,
                        provider: .byoOpenRouter, step: step.key, runnerError: "agent_failed")
                }
                throw RoutineStepFailure(step: step.key, code: "cli_exit_2", message: "Repository unreadable",
                                         fatalAuthority: false)
            }
            return RoutineResult(result: step.key.uppercased() + " reply")
        }
        let runner = ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope, localDevice: device)
        let outcome: Result<Data, Error>
        do {
            outcome = .success(try await runner.run(edition: Data(routineJSON(plan.payload()).utf8),
                                                    occurrence: id(), inputs: Data("{}".utf8), scheduledAt: scheduledAt))
        } catch { outcome = .failure(error) }
        let storedJSON = try await server.storedJSON()
        if !piFailure { try writeSample(failing ? "routine-run-failed-step.json" : "routine-run-scheduled-success.json",
                        try await server.historyItemJSON()) }
        return (outcome, probe, try storedJSON.flatMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? RoutineObject
        })
    }

    func testParallelBranchesJoinAndRoutePerStepAgents() async throws {
        // A scheduled 06:00 Australia/Perth slot admitted as a "schedule" occurrence.
        var perth = Calendar(identifier: .gregorian)
        perth.timeZone = TimeZone(identifier: "Australia/Perth")!
        let slot = perth.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 6))!
        let (outcome, probe, stored) = try await runBranchJoin(failing: false, scheduledAt: slot)
        let output = try outcome.get()
        XCTAssertEqual(String(decoding: output, as: UTF8.self), #"{"final":"ADA reply"}"#)
        let peak = await probe.peak
        XCTAssertEqual(peak, 2, "rick and brick run concurrently after socrates")
        let calls = await probe.calls
        XCTAssertEqual(calls["socrates"]?.agent, npub(4))
        XCTAssertEqual(calls["rick"]?.agent, npub(11))
        XCTAssertEqual(calls["brick"]?.agent, npub(12))
        XCTAssertEqual(calls["ada"]?.agent, npub(13))
        XCTAssertEqual(calls["rick"]?.inputs, #"{"review":"SOCRATES reply"}"#)
        XCTAssertEqual(calls["ada"]?.inputs, #"{"briefing":"RICK reply","risks":"BRICK reply"}"#)
        let record = try XCTUnwrap(stored)
        XCTAssertEqual(record["state"] as? String, "succeeded")
        let steps = try XCTUnwrap(record["steps"] as? RoutineObject)
        XCTAssertEqual(Set(steps.keys), ["socrates", "rick", "brick", "ada"])
        XCTAssertEqual((steps["brick"] as? RoutineObject)?["agent"] as? String, npub(12))
        XCTAssertEqual((steps["ada"] as? RoutineObject)?["state"] as? String, "succeeded")
    }

    func testFailedStepCommitsPerStepErrorHistory() async throws {
        let (outcome, _, stored) = try await runBranchJoin(failing: true)
        guard case .failure(let error) = outcome else { return XCTFail("failing step must fail the run") }
        XCTAssertEqual((error as? RoutineStepFailure)?.code, "cli_exit_2")
        let record = try XCTUnwrap(stored, "failure must be committed to the ledger, not dropped")
        XCTAssertEqual(record["state"] as? String, "failed")
        XCTAssertEqual(record["failed_step"] as? String, "brick")
        XCTAssertEqual(record["error_code"] as? String, "cli_exit_2")
        let steps = try XCTUnwrap(record["steps"] as? RoutineObject)
        XCTAssertEqual((steps["socrates"] as? RoutineObject)?["state"] as? String, "succeeded")
        let failed = try XCTUnwrap(steps["brick"] as? RoutineObject)
        XCTAssertEqual(failed["state"] as? String, "failed")
        XCTAssertNotNil(failed["started_at"])
        XCTAssertNotNil(failed["finished_at"])
        XCTAssertNotNil(failed["inputs"])
        XCTAssertEqual(failed["error"] as? String, "Repository unreadable")
        XCTAssertEqual(failed["agent"] as? String, npub(12))
        XCTAssertNil(steps["ada"], "join never starts after an upstream failure")
    }

    func testFailureClassificationRedactsAndBoundsMessages() {
        let fatal = RoutineStepFailure.classify(RoutineError.unsupportedAuthority, step: "a")
        XCTAssertTrue(fatal.fatalAuthority)
        let cancelled = RoutineStepFailure.classify(CancellationError(), step: "a")
        XCTAssertEqual(cancelled.code, "cancelled")
        struct Long: LocalizedError { var errorDescription: String? { String(repeating: "x", count: 5000) } }
        XCTAssertLessThanOrEqual(RoutineStepFailure.classify(Long(), step: "a").message.count, 1000)
    }

    func testManualSocketSurvivesBootstrapDeadline() async throws {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return XCTFail("socketpair") }
        let client = RoutinePipe(fd: pair[0]), host = RoutinePipe(fd: pair[1])
        defer { close(client.fd); close(host.fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: 20_000)
        XCTAssertEqual(setsockopt(client.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                                  socklen_t(MemoryLayout<timeval>.size)), 0)
        try client.awaitManualRun()
        let reply = Task.detached {
            try await Task.sleep(for: .milliseconds(100))
            try host.write(.init(output: Data([42])))
        }
        XCTAssertEqual(try client.read().output, Data([42]))
        try await reply.value
    }

    func testCrashRecoverySurvivesNextLaunchAndPreservesPause() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try AttemptJournal(root: root, boundary: [id()])
        let starting = id(), running = id(), next = id(), occurrence = id()
        // Establish the host lock files, then simulate a process exit by
        // leaving both nonterminal rows behind with neither lock held.
        _ = try await journal.perform(id()) { Data() }
        try journal.begin(starting)
        try journal.begin(running)
        try journal.update(running, "running", occurrence: occurrence)
        let original = try Data(contentsOf: journal.file(running))
        XCTAssertEqual(try journal.list(readOnly: true).filter { $0.state == "failed" }.count, 2)
        XCTAssertEqual(try Data(contentsOf: journal.file(running)), original)
        do {
            _ = try await journal.perform(next) {
                let rows = try journal.list(readOnly: true)
                XCTAssertEqual(rows.first { $0.source == next }?.state, "starting")
                XCTAssertEqual(rows.filter { $0.state == "failed" }.count, 2)
                XCTAssertEqual(rows.first { $0.source == running }?.occurrenceID, occurrence)
                return try await journal.runOnHost(next) {
                    try RoutineLaunch.requireActive("paused")
                    XCTFail("Paused run entered execution")
                    return Data()
                }
            }
            XCTFail("Expected paused failure")
        } catch let failure as RoutineLaunchFailure {
            XCTAssertTrue(failure.message.contains("Enable Routine"))
            XCTAssertTrue(failure.message.contains("schedules will resume"))
        }
        XCTAssertEqual(try journal.list(readOnly: true).filter { $0.state == "failed" }.count, 3)
    }

    func testHostOwnsManualJournalWithoutDesktopWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try AttemptJournal(root: root, boundary: [id()])
        let source = id()
        let result = try await journal.perform(source) {
            try await journal.runOnHost(source) {
                XCTAssertEqual(try journal.list(readOnly: true).first?.state, "starting")
                try journal.update(source, "running", occurrence: "run")
                let session = RoutineSession(step: "one", agent: "agent", job: "job", activity: .promptSent)
                try journal.activity(source, occurrence: "other", session: session)
                XCTAssertNil(try journal.list(readOnly: true).first?.sessions)
                try journal.activity(source, occurrence: "run", session: session)
                XCTAssertEqual(try journal.list(readOnly: true).first?.sessions?.first?.activity, .promptSent)
                try journal.activity(source, occurrence: "run", session: session, ended: true)
                XCTAssertEqual(try journal.list(readOnly: true).first?.sessions?.count, 0)
                XCTAssertEqual(try journal.list(readOnly: true).first?.state, "running")
                return Data("ok".utf8)
            }
        }
        XCTAssertEqual(result, Data("ok".utf8))
        XCTAssertEqual(try journal.list(readOnly: true).first?.state, "completed")
        do {
            _ = try await journal.perform(source) { XCTFail("Replayed"); return Data() }
            XCTFail("Duplicate source accepted")
        } catch is RoutineLaunchFailure {}
    }

    func testLostReplyPreservesBothHostOutcomes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try AttemptJournal(root: root, boundary: [id()])
        for success in [true, false] {
            let source = id()
            do {
                _ = try await journal.perform(source) {
                    _ = try? await journal.runOnHost(source) {
                        guard success else { throw RoutineError.invalidMapping }
                        return Data([42])
                    }
                    throw RoutineError.writeUnconfirmed
                }
                XCTFail("Reply was lost")
            } catch RoutineReplyLost.completed(let completed) {
                XCTAssertTrue(success)
                XCTAssertEqual(completed, source)
            }
            catch is RoutineLaunchFailure { XCTAssertFalse(success) }
            let row = try XCTUnwrap(journal.list().first { $0.source == source })
            XCTAssertEqual(row.state, success ? "completed" : "failed")
            XCTAssertEqual(row.error, success ? nil : RoutineError.invalidMapping.localizedDescription)
        }
    }

    func testManualHostOwnsRunAfterDisconnect() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try AttemptJournal(root: root, boundary: [id()])
        let source = id(), occurrence = id()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try AgentKeyChannel.socketAt(root, server: false, name: "routine.sock")) {
            XCTAssertTrue(RoutineLaunchFailure.describe($0).contains("enable Agents"))
        }
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        XCTAssertThrowsError(try AgentKeyChannel.socketAt(blocked, server: true, name: "routine.sock"))
        let listener = try AgentKeyChannel.socketAt(root, server: true, name: "routine.sock")
        let client = try AgentKeyChannel.socketAt(root, server: false, name: "routine.sock")
        let peer = accept(listener, nil, nil)
        defer { close(listener); close(client); close(peer) }
        XCTAssertGreaterThanOrEqual(peer, 0)
        let ready = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        let host = Task {
            for await _ in ready.stream {
                defer { shutdown(peer, SHUT_RDWR) }
                return try await journal.runOnHost(source) {
                    try journal.update(source, "running", occurrence: occurrence)
                    shutdown(peer, SHUT_RDWR)
                    for await _ in finish.stream { break }
                    return Data([42])
                }
            }
            throw CancellationError()
        }
        defer { ready.continuation.finish(); finish.continuation.finish() }
        do {
            _ = try await journal.perform(source) {
                ready.continuation.yield(())
                return try RoutinePipe(fd: client).read().output ?? Data()
            }
            XCTFail("Expected disconnect")
        } catch RoutineReplyLost.pending(let pending) { XCTAssertEqual(pending, source) }
        XCTAssertEqual(try journal.list().first?.state, "running")
        do {
            _ = try await journal.perform(id()) { XCTFail("Duplicate launch"); return Data() }
            XCTFail("Expected active host")
        } catch RoutineReplyLost.alreadyActive {}
        finish.continuation.yield(())
        let result = try await host.value
        XCTAssertEqual(result, Data([42]))
        XCTAssertEqual(try journal.list().map(\.state), ["completed"])
        XCTAssertEqual(try journal.list().first?.occurrenceID, occurrence)
        do {
            _ = try await journal.runOnHost(source) { XCTFail("Replayed"); return Data() }
            XCTFail("Expected replay rejection")
        } catch is RoutineLaunchFailure {}
    }

    func testOnlySuccessfulChatPostsCanUseLargerSignedResult() {
        var fields: RoutineObject = ["state": "succeeded", "post_to_chat": false]
        XCTAssertEqual(RoutineDelivery.maximumResultBytes(for: fields), 65_536)
        fields["delivery"] = ["body": "Reply"]
        XCTAssertEqual(RoutineDelivery.maximumResultBytes(for: fields), 65_536)
        fields["post_to_chat"] = true
        XCTAssertEqual(RoutineDelivery.maximumResultBytes(for: fields), 1_310_720)
        fields["state"] = "failed"
        XCTAssertEqual(RoutineDelivery.maximumResultBytes(for: fields), 65_536)
    }

    func testRoutineChatBodyMatchesExecutionService() {
        let suffix = "… (See Run for the full result.)"
        let prefix = String(repeating: "x", count: 100_000 - suffix.utf8.count - 2)
        XCTAssertEqual(RoutineDelivery.chatBody("\u{FEFF} " + prefix + "👋" + String(repeating: "z", count: 9400)), prefix + suffix)
        XCTAssertEqual(RoutineDelivery.chatBody("  reply\n"), "reply")
        XCTAssertEqual(RoutineDelivery.chatBody("  "), "Routine completed without text output.")
        XCTAssertEqual(RoutineDelivery.chatBody(prefix + suffix), prefix + suffix)
    }

    func testLocalAgentLaunchAndDeliveryRecovery() async throws {
        try await verifyDeliveryRecovery(fixture: nil)
    }

    func testRoutinePostsFinalAgentSignatureThroughChat() async throws {
        let identity = try LocalAgentIdentity.loadOrCreate(secretStore: InMemorySecretStore())
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RoutineTransport.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let client = NStackAgentClient(identity: identity, urlSession: session)
        let plan = try RoutinePlan(branchJoinDraft(), channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan, direct: true)
        let binding = WorkspaceEnrollmentBinding(origin: scope.origin, workspaceId: workspace,
            appNpub: scope.app, agentNpub: identity.npub, trustedAuthors: [scope.owner])
        _ = try await client.sendAgentMessage(binding: binding, channelId: channel, threadId: nil,
            body: " 🍎 hello  \n", deliveryId: id(), jobId: id())
        for body in ["", "   ", String(repeating: "x", count: 64_001)] {
            do {
                _ = try await client.sendAgentMessage(binding: binding, channelId: channel, threadId: nil,
                    body: body, deliveryId: id(), jobId: id())
                XCTFail("Ordinary chat signer accepted invalid input")
            } catch LocalAgentError.message { }
        }
        let answer = String(repeating: "x", count: 100000)
        let destination = id()
        var result: RoutineObject = ["state": "succeeded", "post_to_chat": true, "output_step_id": "final",
            "scope_id": destination, "delivery": ["scope_id": destination, "body": answer],
            "steps": ["final": ["agent": identity.npub, "result": answer, "state": "succeeded"]]]
        let chat = try RoutineChat(scope: scope, occurrence: id(), result: result)
        let message = try await client.postRoutineChat(chat, binding: binding) { true }
        XCTAssertEqual(message, prior)
        result["delivery"] = ["scope_id": destination, "body": "changed"]
        XCTAssertThrowsError(try RoutineChat(scope: scope, occurrence: id(), result: result))
        result["state"] = "failed"
        XCTAssertThrowsError(try RoutineChat(scope: scope, occurrence: id(), result: result))
    }

    func testLongPostRetryWithoutRepeatingAgent() async throws {
        try await verifyDeliveryRecovery(fixture: String(repeating: "x", count: 17353))
        try await verifyDeliveryRecovery(fixture: String(repeating: "x", count: 100000))
    }

    private func verifyDeliveryRecovery(fixture: String?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemorySecretStore(usesFakeCLI: true)
        let machine = try RoutineMachine(store: store)
        let engine = try LocalAgentHostEngine(privateRoot: root.appendingPathComponent("host"), secretStore: store)
        try engine.db.setDesiredState(.enabled)
        let binding = WorkspaceEnrollmentBinding(origin: "https://fixture.invalid", workspaceId: workspace,
            appNpub: npub(2), agentNpub: engine.identity.npub, trustedAuthors: [npub(3)])
        try engine.db.saveBinding(binding)
        let cli = root.appendingPathComponent("fixture-cli")
        try """
        #!/bin/sh
        echo '{"type":"result","result":"Fixture final turn"}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try await engine.setProviderConfig(.init(mode: .byoCLISDK, modelId: "cli", cliKind: .claudeCode,
                                                 cliExecutablePath: cli.path))
        let scopeID = id()
        var spec = RoutineDraft(base: nil, name: "Fixture", summary: "Local only", device: device, inputs: [],
            outputs: ["final": "ask.result"], steps: [
                .init(key: "ask", title: "Ask", prompt: "Say hello", dependencies: [], permissions: [], inputs: [:])
            ], manualTriggerExtra: ["scope_id": .string(scopeID), "channel_id": .string(channel)])
        let legacy = try RoutinePlan(spec, channel: channel, agent: engine.identity.npub, proposed: true)
        spec.manualTriggerExtra?["post_to_chat"] = .bool(true)
        let plan = try RoutinePlan(spec, channel: channel, agent: engine.identity.npub, proposed: true)
        var launch = try RoutineLaunch(origin: binding.origin, service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: npub(3), executor: engine.identity.npub, point: machine.publicKey,
            fingerprint: machine.fingerprint, routine: plan.routine, binding: device, decision: id(),
            version: plan.version, grant: plan.version, digest: plan.digest(), creator: id(), reviewer: id(),
            edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id(), workspaceDevice: true)
        let scope = launch.scope
        _ = try launch.graph()
        XCTAssertFalse(try RoutineDelivery(launch, plan: plan).enabled)
        launch.trigger = "schedule"
        XCTAssertTrue(try RoutineDelivery(launch, plan: plan).enabled)
        launch.trigger = "manual"
        launch.scopeID = id()
        XCTAssertThrowsError(try RoutineDelivery(launch, plan: plan))
        launch.scopeID = scopeID
        launch.postToChat = true
        for trigger in ["manual", "schedule"] {
            var old = launch
            old.trigger = trigger
            for requested in [nil, true, false] as [Bool?] {
                old.postToChat = requested
                XCTAssertFalse(try RoutineDelivery(old, plan: legacy).enabled)
            }
        }
        let parallel = RoutineDraft(base: nil, name: "Parallel", summary: "Test", device: device, inputs: [],
            outputs: ["one":"rick.result","two":"brick.result"], steps: Array(branchJoinDraft().steps.dropLast()),
            manualTriggerExtra: ["post_to_chat": .bool(true)])
        let graph = try RoutinePlan(parallel, channel: channel, agent: npub(4), proposed: true)
        XCTAssertThrowsError(try RoutineDelivery(launch, plan: graph))
        launch.outputStepID = "socrates"
        XCTAssertThrowsError(try RoutineDelivery(launch, plan: graph))
        launch.outputStepID = "brick"
        XCTAssertEqual(try RoutineDelivery(launch, plan: graph).output, "brick")
        launch.outputStepID = nil
        let request = launch
        let delivery = try RoutineDelivery(request, plan: plan)
        XCTAssertEqual(try delivery.message(result: String(repeating: "👋", count: 3000), failed: false)["body"]!.utf8.count, 12000)
        XCTAssertFalse(try delivery.message(result: "private", failed: true)["body"]!.contains("private"))
        XCTAssertFalse(try delivery.message(result: " ", failed: false)["body"]!.isEmpty)
        let journal = try AttemptJournal(root: root, scope: scope)
        let server = LedgerFixture(scope, scopeID: scopeID)
        let ledger = RoutineLedger(scope: scope, executorID: server.executor, query: {
            _ = try machine.request(.query($0), scope: scope)
            return try await server.query($0)
        }, transition: { consent, head, inline in
            let auth = try RoutineAuthentication.offline(scope: scope, head: head).authorize(
                consent.operation, occurrence: consent.occurrence, requested: scope, inline: inline,
                installation: machine, executor: { _ in throw RoutineError.unsupportedAuthority },
                consent: { consent }, currentHead: { head })
            _ = try machine.request(.transition(auth), scope: scope)
            return try await server.send(consent, head, inline)
        }, publishChat: { chat in
            XCTAssertEqual(chat.author, engine.identity.npub)
            return try await server.publish(chat)
        })
        let driver = LedgerRoutineDriver(ledger: ledger, authority: { request.review }) { step, _, data, occurrence, admittedScope in
            XCTAssertEqual(admittedScope, scopeID)
            XCTAssertEqual(try journal.list().first?.state, "running")
            if let fixture { return RoutineResult(result: fixture) }
            return try await engine.routineAgent(step.prompt, inputs: data, binding: binding, routineScope: scope,
                                                 scopeID: scopeID, stepKey: step.key, occurrence: occurrence)
        }
        await driver.configure(delivery: delivery, store: store, journal: journal)
        let result = try await journal.perform(request.source) {
            XCTAssertEqual(try journal.list().first?.state, "starting")
            return try await ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope,
                localDevice: device).run(edition: request.edition, occurrence: request.source, inputs: request.inputs)
        }
        let expected = fixture ?? "Fixture final turn"
        XCTAssertEqual(RoutineDelivery.chatBody(expected), expected)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: result)["final"], expected)
        let reopened = try AttemptJournal(root: root, scope: scope)
        XCTAssertEqual(try reopened.list().first?.state, "completed")
        XCTAssertEqual(try reopened.list().first?.occurrenceID, server.occurrence)
        XCTAssertThrowsError(try reopened.begin(request.source))
        try journal.begin(id())
        XCTAssertTrue(try reopened.list().first?.error?.contains("interrupted") == true)
        XCTAssertTrue(try AttemptJournal(root: root, boundary: [id()]).list().isEmpty)
        let receipt = try await ledger.read(.read(server.occurrence))
        let record = try XCTUnwrap(receipt["result"] as? RoutineObject)
        XCTAssertEqual(record["delivery"] as? [String:String], ["body":RoutineDelivery.chatBody(expected),"scope_id":scopeID])
        let restarted = DeliveryOutbox()
        let pending = try await restarted.pending(store)
        XCTAssertEqual(pending.count, 1)
        for item in pending { try await restarted.flush(item, ledger: ledger, store: store) }
        let after = try await restarted.pending(store)
        XCTAssertTrue(after.isEmpty)
        let calls = await server.deliveries, messages = await server.messages, claims = await server.claims
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(claims, 1)
        do { _ = try await journal.perform(id()) { throw RoutineError.profileUnavailable }; XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("profile")) }
        XCTAssertEqual(try reopened.list().first?.state, "failed")
    }

    func testLegacySavedStepDoesNotProveFailureOrAuthorizeDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try RoutinePlan(branchJoinDraft(), channel: channel, agent: npub(4), proposed: true)
        let scope = try makeScope(plan)
        let journal = try AttemptJournal(root: root, scope: scope)
        let answers = try RoutineAnswers(root: root, scope: scope)
        let source = id(), occurrence = id()
        try journal.begin(source)
        try journal.update(source, "running", occurrence: occurrence)
        try answers.save(.init(step: "ada", partial: false, text: "Saved", data: nil), occurrence: occurrence)
        try journal.update(source, "failed", error: RoutineError.writeUnconfirmed)
        XCTAssertEqual(try journal.list(readOnly: true).first?.state, "unconfirmed")
        XCTAssertEqual(try journal.list().first?.state, "failed")
        XCTAssertNil(try answers.status(occurrence))
        let store = InMemorySecretStore()
        let queue = DeliveryOutbox()
        let pending = try await queue.pending(store)
        XCTAssertTrue(pending.isEmpty)
        let item = PendingDelivery(scope: scope, occurrence: occurrence, digest: SHA256Hex.of(Data("Saved".utf8)))
        try await queue.enqueue(item, store: store)
        let wrong = try makeScope(plan)
        let ledger = RoutineLedger(scope: wrong, executorID: id(), query: { _ in
            XCTFail("Different authority must never query the ledger")
            throw RoutineError.unsupportedAuthority
        }, transition: { _, _, _ in
            XCTFail("Different authority must never sign a transition")
            throw RoutineError.unsupportedAuthority
        })
        do {
            try await queue.flush(item, ledger: ledger, store: store)
            XCTFail("Expected authority mismatch")
        } catch RoutineError.unsupportedAuthority {}
        let remaining = try await queue.pending(store)
        XCTAssertEqual(remaining, [item])
    }

    func testSavedInstructionPreviewRenewalAndPendingSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        for mode in ["private", "preview", "post", "replaced", "expired", "unsigned", "lostAck", "reassigned"] {
            let scopeID = id()
            let enabled = mode != "private"
            let spec = RoutineDraft(base: nil, name: "Answer", summary: "Fixture", device: device, inputs: [],
                outputs: ["result":"result.result"], steps: [
                    .init(key: "result", title: "Answer", prompt: "Fixture", dependencies: [], permissions: [], inputs: [:])
                ], manualTriggerExtra: ["scope_id": .string(scopeID), "channel_id": .string(channel),
                    "post_to_chat": .bool(enabled), "output_step_id": .string("result")])
            let plan = try RoutinePlan(spec, channel: channel, agent: npub(4), proposed: true)
            let scope = try makeScope(plan, direct: true)
            var launch = try RoutineLaunch(origin: scope.origin, service: scope.service, workspace: workspace,
                app: scope.app, channel: channel, owner: scope.owner, executor: scope.executor, point: scope.installation,
                fingerprint: scope.fingerprint, routine: plan.routine, binding: device, decision: scope.decision,
                version: plan.version, grant: plan.version, digest: plan.digest(), creator: id(), reviewer: id(),
                edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id())
            launch.trigger = "schedule"
            XCTAssertEqual(try RoutineDelivery(launch, plan: plan).enabled, enabled)
            launch.trigger = "manual"
            launch.postToChat = mode != "preview"
            let delivery = try RoutineDelivery(launch, plan: plan)
            XCTAssertEqual(delivery.enabled, enabled && mode != "preview")
            let server = LedgerFixture(scope, scopeID: scopeID)
            await server.simulateLongRun()
            let ledger = RoutineLedger(scope: scope, executorID: server.executor,
                query: { try await server.query($0) }, transition: { try await server.send($0, $1, $2) },
                publishChat: { try await server.publish($0) })
            let reviewer = Fixture(scope: scope)
            let driver = LedgerRoutineDriver(ledger: ledger, authority: { try await reviewer.review() }) { _, _, _, _, _ in
                return RoutineResult(result: "Saved answer")
            }
            let store = InMemorySecretStore()
            let answers = try RoutineAnswers(root: root, scope: scope)
            let journal = try AttemptJournal(root: root, scope: scope)
            await driver.configure(delivery: delivery, store: store, journal: journal, answers: answers)
            let request = launch
            do {
                _ = try await journal.perform(request.source) {
                    try await ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope,
                        localDevice: device).run(edition: request.edition, occurrence: request.source, inputs: request.inputs)
                }
                XCTFail("Missing completion must stay pending")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Sync unconfirmed"), error.localizedDescription) }
            let occurrence = server.occurrence
            XCTAssertEqual(try journal.list().first?.state, "pendingSync")
            XCTAssertEqual(try answers.status(occurrence), .pendingSync)
            XCTAssertEqual(try answers.load(occurrence).first?.text, "Saved answer")
            let queue = DeliveryOutbox()
            let pending = try await queue.pending(store)
            let item = try XCTUnwrap(pending.first)
            if mode == "replaced" { await server.replaceStart() }
            if mode == "expired" { await server.expireStart() }
            if mode == "lostAck" { try await server.acceptWithoutAcknowledgement(XCTUnwrap(item.inline)) }
            if ["reassigned", "lostAck"].contains(mode) { await server.reassign() }
            let terminal = ["replaced", "unsigned", "reassigned"].contains(mode)
            do {
                try await queue.flush(item, ledger: ledger, store: store, answers: answers,
                                      canComplete: mode != "unsigned")
                XCTAssertTrue(terminal || !delivery.enabled || mode == "lostAck")
                if mode == "lostAck" {
                    XCTAssertEqual(try answers.status(occurrence), .deliveryStopped)
                    XCTAssertEqual(try answers.load(occurrence).first?.text, "Saved answer")
                }
            } catch {
                guard !terminal && delivery.enabled else { throw error }
                XCTAssertEqual(try answers.status(occurrence), .pendingDelivery)
                let queued = try await queue.pending(store)
                let locator = try XCTUnwrap(queued.first)
                XCTAssertNil(locator.inline)
                try await queue.flush(locator, ledger: ledger, store: store, answers: answers)
                XCTAssertEqual(try answers.status(occurrence), .posted)
            }
            let persisted = try JSONDecoder().decode(RoutineAttempt.self, from: Data(contentsOf: journal.file(request.source)))
            XCTAssertEqual(persisted.state, terminal ? "savedLocally" : "completed")
            XCTAssertNil(persisted.error)
            let remaining = try await queue.pending(store)
            XCTAssertTrue(remaining.isEmpty)
            if terminal {
                XCTAssertEqual(try answers.status(occurrence), .savedLocally)
                XCTAssertEqual(try answers.load(occurrence).first?.text, "Saved answer")
                let completion = await server.completion
                XCTAssertNil(completion)
            }
            if !delivery.enabled { XCTAssertEqual(try answers.status(occurrence), .privateResult) }
            let claims = await server.claims, renewals = await server.renewals, messages = await server.messages
            XCTAssertEqual(claims, 1)
            XCTAssertEqual(renewals, 0)
            XCTAssertEqual(messages.count, ["post", "expired"].contains(mode) ? 1 : 0)
            if !messages.isEmpty {
                XCTAssertEqual(try answers.postedMessage(occurrence), occurrence)
            }
        }
    }

    func testRuntimeLinePreservesLargeSplitUnicodeFrame() throws {
        var buffer = LineBuffer()
        let text = String(repeating: "🧭安", count: 2_500_000)
        let data = Data((text + "\n").utf8)
        XCTAssertTrue(buffer.append(data.prefix(16_777_217)).isEmpty)
        let frame = try XCTUnwrap(buffer.append(data.dropFirst(16_777_217)).first)
        XCTAssertTrue(frame.utf8.elementsEqual(text.utf8))
    }

    func testLongRoutineReadbackAfterLostReceiptAndPartialStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let large = String(repeating: "🧭安全 e\u{301}\n", count: 50000)
        for interrupted in [false, true] {
            let plan = try RoutinePlan(branchJoinDraft(), channel: channel, agent: npub(4), proposed: true)
            let scope = try makeScope(plan)
            let server = LedgerFixture(scope)
            let ledger = RoutineLedger(scope: scope, executorID: server.executor, query: {
                try await server.query($0)
            }, transition: { try await server.send($0, $1, $2) })
            let reviewer = Fixture(scope: scope)
            let driver = LedgerRoutineDriver(ledger: ledger, authority: { try await reviewer.review() }) {
                step, _, inputs, _, _ in
                if step.key != "socrates" {
                    let mapped = try JSONDecoder().decode([String: String].self, from: inputs)
                    XCTAssertFalse(mapped.isEmpty)
                    XCTAssertTrue(mapped.values.allSatisfy { $0.utf8.elementsEqual(large.utf8) })
                }
                let partial = interrupted && step.key == "ada"
                let frame: RoutineObject = ["status": partial ? "failed" : "done",
                    "answer": ["text": large, "stopReason": partial ? "length" : "stop"],
                    "detail": "private-canary"]
                return try LocalAgentHostEngine.parseRoutinePiOutput(routineJSON(frame), provider: .byoOpenRouter,
                                                                     step: step.key)
            }
            try await driver.configure(delivery: nil, store: InMemorySecretStore(), journal: nil,
                                       answers: RoutineAnswers(root: root, scope: scope))
            let runner = ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope, localDevice: device)
            do {
                let final = try await runner.run(edition: Data(routineJSON(plan.payload()).utf8), occurrence: id(),
                                                 inputs: Data("{}".utf8))
                XCTAssertFalse(interrupted)
                XCTAssertTrue(try JSONDecoder().decode([String: String].self, from: final)["final"] == large)
            } catch let failure as RoutineStepFailure {
                XCTAssertTrue(interrupted)
                XCTAssertEqual(failure.step, "ada")
            }
            let saved = try RoutineAnswers(root: root, scope: scope).load(server.occurrence)
            XCTAssertEqual(saved.count, 4)
            XCTAssertTrue(saved.allSatisfy { $0.text.utf8.elementsEqual(large.utf8) })
            XCTAssertEqual(saved.filter(\.partial).map(\.step), interrupted ? ["ada"] : [])
            let remote = try await server.storedJSON() ?? ""
            XCTAssertTrue(remote.contains("local_output"))
            XCTAssertFalse(remote.contains("private-canary"))
            XCTAssertLessThanOrEqual(remote.utf8.count, 65536)
            let claims = await server.claims
            XCTAssertEqual(claims, 1)
        }
    }

    func testPiFailurePersistsSafeRunAndStepDiagnostics() async throws {
        let (_, _, stored) = try await runBranchJoin(failing: true, piFailure: true)
        let record = try XCTUnwrap(stored)
        let detail = try XCTUnwrap(record["error"] as? String)
        let steps = try XCTUnwrap(record["steps"] as? RoutineObject)
        XCTAssertEqual((steps["brick"] as? RoutineObject)?["error"] as? String, detail)
        for field in ["provider=byo_openrouter", "stop=length", "answer=7 bytes"] {
            XCTAssertTrue(detail.contains(field))
        }
        XCTAssertFalse(detail.contains("private"))
        XCTAssertFalse(detail.contains("secret"))
        XCTAssertNil(steps["ada"])
    }

    func testRoutineFinalAnswerBoundary() throws {
        func parse(_ raw: String) throws -> RoutineResult {
            try LocalAgentHostEngine.parseRoutinePiOutput(raw, provider: .managedTinfoil, step: "one")
        }
        XCTAssertEqual(try parse(#"{"status":"done","answer":{"text":"OK","stopReason":"stop"}}"#).result, "OK")
        for raw in [
            "private",
            #"{"status":"done","answer":{"text":"private"}}"#,
            #"{"status":"done","answer":{"text":"private","stopReason":null}}"#,
            #"{"status":"done","answer":{"text":"private","stopReason":"private"}}"#,
            #"{"status":"done","answer":{"text":"private","stopReason":"stop"},"completionError":"pending_tool"}"#,
            #"{"status":"done","answer":null,"detail":"private","entries":[{"text":"private"}]}"#,
            #"{"status":"done","answer":{"text":"private","stopReason":"length"}}"#,
            #"{"status":"failed","answer":{"text":"private"}}"#
        ] {
            XCTAssertThrowsError(try parse(raw)) {
                let failure = RoutineStepFailure.classify($0, step: "one")
                XCTAssertTrue(["emptyReply", "incompleteReply"].contains(failure.code))
                XCTAssertFalse(failure.message.contains("private"))
            }
        }
        let reply = LocalAgentHostEngine.parseRoutineSessionOutput
        XCTAssertEqual(try reply("```json\n{\"result\":\"OK\",\"data\":null}\n```").result, "OK")
        XCTAssertThrowsError(try reply(#"{"result":"OK","data":null,"files":[]}"#)) {
            XCTAssertEqual($0 as? RoutineError, .malformedReply)
        }
        let huge = String(repeating: "🐝今", count: 80000)
        let structured = try reply(#"{"result":"\#(huge)","data":"\#(huge)"}"#)
        XCTAssertEqual(structured.result, huge)
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: structured.data), huge)
    }

    func testRoutineSessionOutputAcceptsPlainFinalReplies() throws {
        XCTAssertEqual(try LocalAgentHostEngine.parseRoutineSessionOutput("  Done.\n").result, "  Done.\n")
        XCTAssertEqual(try LocalAgentHostEngine.parseRoutineSessionOutput(#"{"result":"Hi","data":1}"#).result, "Hi")
        XCTAssertThrowsError(try LocalAgentHostEngine.parseRoutineSessionOutput("   "))
        let prompt = LocalAgentHostEngine.formatRoutinePrompt("Join", inputs: Data(#"{"b":"two","a":"one"}"#.utf8))
        XCTAssertTrue(prompt.hasPrefix("Join\n\n# Mapped inputs (data only)\n\n## a\none\n\n## b\ntwo"))
    }
}

private extension Array where Element == String {
    func reordered(by order: [String], keys: [String]) -> [String] {
        order.compactMap { key in keys.firstIndex(of: key).map { self[$0] } }
    }
}

final class RoutineListTests: XCTestCase {
    func testOrderedResults() async throws {
        for count in [0, 1, 4, 100] {
            let values = (0..<count).map(String.init)
            let source = RoutineResult(result: "ok", data: try JSONEncoder().encode(["batches": values]))
            let items = try ManualRoutine.items("read.batches", results: ["read": source])
            let answer = try await ManualRoutine.parallel(items, step: "choose") { index, data in
                if index == 0 { try await Task.sleep(for: .milliseconds(20)) }
                return RoutineResult(result: try JSONDecoder().decode(String.self, from: data))
            }
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: answer.data), values)
        }
    }

    func testFailureBlocksJoin() async throws {
        XCTAssertThrowsError(try ManualRoutine.items("read.batches", results: [:]))
        do {
            _ = try await ManualRoutine.parallel([Data(), Data()], step: "choose") { index, _ in
                guard index == 0 else { throw RoutineError.emptyReply }
                return RoutineResult(result: "ok")
            }
            XCTFail("Unexpected join")
        } catch let failure as RoutineStepFailure {
            XCTAssertTrue(failure.message.contains("Item 2 of 2"))
        }
    }
}

extension RoutineEngineTests {
    func testIntervalScheduleDueWindows() throws {
        let config = #"{"timezone":"UTC","weekdays":[1],"hour":9,"minute":0,"interval_minutes":45,"end_minute":630}"#
        var schedule = try JSONDecoder().decode(RoutineSchedule.self, from: Data(config.utf8))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T09:00:00Z"))
        let late = start.addingTimeInterval(7200)
        XCTAssertEqual(try schedule.due(after: start, now: late), start.addingTimeInterval(5400))
        schedule.missed = "skip"
        XCTAssertNil(try schedule.due(after: start, now: late))
        schedule.missed = "catch_up_all"
        XCTAssertEqual(try schedule.due(after: start, now: late), start.addingTimeInterval(2700))
        XCTAssertNil(try schedule.due(after: start.addingTimeInterval(5400), now: late))
        schedule.extraConfig?["interval_minutes"] = .int(14)
        XCTAssertThrowsError(try schedule.validate())
    }
}

private actor LocalHistoryFixture: LocalRoutineJournal {
    var entries = [Data]()
    func reserve(_ scope: RoutineAuthority, occurrence: String, slot: Date?, start: Data) throws {
        guard entries.isEmpty else { throw RoutineError.staleVersion }
        entries.append(start)
    }
    func append(_ scope: RoutineAuthority, event: Data) { entries.append(event) }
}

extension RoutineEngineTests {
    func testLocalSignedDeclarationAndPinnedRun() async throws {
        let plan = try RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true)
        let base = try makeScope(plan, direct: true)
        var payload = try plan.payload()
        let content = try routineJSON(["app_npub": base.app, "channel_id": channel,
            "definition_sha256": base.snapshot, "type": "ambulando.routine.v1", "workspace_id": workspace])
        let proof = try NostrSerialization.sign(template: .init(kind: 27187, tags: [], content: content),
                                                secretScalar: Data(repeating: 3, count: 32))
        payload["owner_proof"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proof))
        let bytes = Data(try routineJSON(payload).utf8)
        let inputs = Data(#"{"query":"test"}"#.utf8)
        let launch = RoutineLaunch(origin: base.origin, service: base.service, workspace: workspace,
            app: base.app, channel: channel, owner: try XCTUnwrap(NostrKeys.npub(publicKeyHex: proof.pubkey)),
            executor: base.executor, point: base.installation, fingerprint: base.fingerprint, routine: plan.routine,
            binding: device, decision: plan.routine, version: plan.version, grant: base.grant,
            digest: base.snapshot, creator: id(), reviewer: "", edition: Data(try routineJSON(plan.payload()).utf8),
            inputs: inputs, source: id())
        let scope = launch.scope
        let signed = try LocalRoutineDeclaration(payload: bytes, approved: scope, localDevice: device, previousVersion: 0)
        XCTAssertThrowsError(try LocalRoutineDeclaration(payload: bytes, approved: scope, localDevice: device, previousVersion: 1))
        XCTAssertThrowsError(try LocalRoutineDeclaration(payload: bytes, approved: base, localDevice: device, previousVersion: 0))
        payload["name"] = "changed"
        XCTAssertThrowsError(try LocalRoutineDeclaration(payload: Data(routineJSON(payload).utf8),
            approved: scope, localDevice: device, previousVersion: 0))
        let journal = LocalHistoryFixture()
        let driver = try LocalRoutineDriver(declaration: signed, launch: launch, journal: journal,
            consent: { RoutineReview(authority: scope, device: device, creator: launch.creator, reviewer: "", grantee: "", version: scope.edition, grant: scope.grant, digest: scope.snapshot, supported: Set(plan.permissions)) }, agent: { step, _, _, _, _, _ in RoutineResult(result: step.key) },
            post: { _, _, _, _ in throw RoutineError.unsupportedAuthority })
        let failedJournal = LocalHistoryFixture()
        let failed = try LocalRoutineDriver(declaration: signed, launch: launch, journal: failedJournal,
            consent: { try await driver.review() }, agent: { step, _, _, _, _, _ in RoutineResult(result: step.key) },
            post: { _, _, _, _ in throw RoutineError.unsupportedAuthority })
        let run = id()
        try await failed.begin(scope, occurrence: run, inputs: inputs, scheduledAt: nil)
        for step in plan.order {
            let start = try await failed.claim(.init(scope: scope, operation: .claim, occurrence: run), step: step.key)
            _ = try await failed.runAgentStep(scope: scope, startEvent: start, step: step, agent: scope.executor,
                                              inputs: inputs, upstreamSteps: [])
            if step.key == "choose" {
                try await failed.fail(scope, startEvent: start, step: step.key,
                    failure: .init(step: step.key, code: "agent", message: "Agent failed", fatalAuthority: false))
            }
        }
        let rows = try await failedJournal.entries.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? RoutineObject) }
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows.suffix(3).compactMap { $0["state"] as? String }, ["failed", "cancelled", "failed"])
        XCTAssertNil(rows.last?["error"])
        let engine = ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: scope, localDevice: device)
        let output = try await engine.run(edition: signed.edition, occurrence: id(), inputs: inputs)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? RoutineObject)
        XCTAssertEqual(fields["visible"] as? String, "choose")
        let entries = await journal.entries
        XCTAssertEqual(entries.count, 6)
        for entry in entries {
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: entry) as? RoutineObject)
            XCTAssertEqual(row["version_id"] as? String, plan.version)
            XCTAssertNil(row["inputs"])
            XCTAssertNil(row["outputs"])
        }
    }
}

extension RoutineEngineTests {
    func testLocalHistoryRestartAndReplay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("host.db").path
        let scope = try makeScope(RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true))
        let slot = Date()
        let run = id()
        let event = Data("{}".utf8)
        do {
            let db = try LocalAgentDatabase(path: path)
            try db.reserve(scope, occurrence: run, slot: slot, start: event)
        }
        let db = try LocalAgentDatabase(path: path)
        XCTAssertThrowsError(try db.reserve(scope, occurrence: run, slot: nil, start: event))
        XCTAssertThrowsError(try db.reserve(scope, occurrence: id(), slot: slot, start: event))
        let first = try XCTUnwrap(db.pendingRoutineHistory(scope).first)
        try db.confirmRoutineHistory(scope, id: first.id)
        let output = Data(try routineJSON(["result": String(repeating: "🥝", count: 32000)]).utf8)
        try db.append(scope, event: output)
        let chunks = try db.pendingRoutineHistory(scope)
        XCTAssertEqual(chunks.count, 3)
        var assembled = Data()
        for (index, item) in chunks.enumerated() {
            XCTAssertLessThanOrEqual(try routineJSON(item.payload).utf8.count, 65536)
            let chunk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(item.payload.utf8)) as? RoutineObject)
            XCTAssertEqual(chunk["index"] as? Int, index)
            XCTAssertEqual(chunk["sha256"] as? String, SHA256Hex.of(output))
            assembled.append(try XCTUnwrap(Data(base64Encoded: XCTUnwrap(chunk["data_base64"] as? String))))
        }
        XCTAssertEqual(assembled, output)
    }
}

extension RoutineEngineTests {
    func testLocalScheduleReadScope() throws {
        let origin = "https://fixture.invalid", app = npub(2)
        var policy = AgentSigningPolicy(allowedNStackOrigins: [origin], allowedWorkspaces: [workspace])
        policy.routineApp = app
        let base = origin + "/api/v5/workspaces/" + workspace + "/apps/" + app
        for table in ["routines", "routine_declarations"] {
            let row = try XCTUnwrap(URL(string: base + "/tables/" + table + "/rows/" + id()))
            try policy.verifyNStackRequest(url: row, method: "GET")
            XCTAssertThrowsError(try policy.verifyNStackRequest(url: row, method: "POST"))
            XCTAssertThrowsError(try policy.verifyNStackRequest(url: row.appendingPathComponent("other"), method: "GET"))
        }
        policy.routineApp = npub(3)
        let denied = try XCTUnwrap(URL(string: base + "/tables/routines/rows/" + id()))
        XCTAssertThrowsError(try policy.verifyNStackRequest(url: denied, method: "GET"))
    }

    func testLocalScheduleReloadPinsOnlyFutureRuns() async throws {
        let key = Data(repeating: 5, count: 32)
        let owner = try XCTUnwrap(NostrKeys.npub(publicKeyHex: NostrSerialization.sign(
            template: .init(kind: 27187, tags: [], content: ""), secretScalar: key).pubkey))
        let machine = try RoutineMachine(store: InMemorySecretStore())
        func spec(_ base: RoutineDraft.Base?, hour: Int, prompt: String = "Review") -> RoutineDraft {
            var draft = RoutineDraft(base: base, name: "Schedule", summary: "Test", device: device, inputs: [],
                outputs: ["final": "ask.result"], steps: [
                    .init(key: "ask", title: "Ask", prompt: prompt, dependencies: [], permissions: [], inputs: [:])
                ])
            draft.manualTriggerExtra = ["post_to_chat": .bool(true)]
            draft.schedule = RoutineSchedule(timezone: "UTC", weekdays: [1], hour: hour, minute: 1)
            return draft
        }
        let plan = try RoutinePlan(spec(nil, hour: 1), channel: channel, agent: npub(4), proposed: true)
        let launch = try RoutineLaunch(origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: owner, executor: npub(4), point: machine.publicKey,
            fingerprint: machine.fingerprint, routine: plan.routine, binding: device, decision: id(),
            version: plan.version, grant: plan.version, digest: plan.digest(), creator: id(), reviewer: id(),
            edition: Data(routineJSON(plan.payload()).utf8), inputs: Data("{}".utf8), source: id())
        let entry = HostSchedule(request: launch, cursor: Date(), localPreviousVersion: 0)
        let base = RoutineDraft.Base(routine: plan.routine, version: plan.version, number: plan.number)
        func signed(_ draft: RoutineDraft) throws -> Data {
            let next = try RoutinePlan(draft, channel: channel, agent: npub(4), proposed: true)
            var payload = try next.payload()
            let content = try routineJSON(["app_npub": npub(2), "channel_id": channel,
                "definition_sha256": next.digest(), "type": "ambulando.routine.v1", "workspace_id": workspace])
            let proof = try NostrSerialization.sign(template: .init(kind: 27187, tags: [], content: content), secretScalar: key)
            payload["owner_proof"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proof))
            return Data(try routineJSON(payload).utf8)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let store = InMemorySecretStore()
        let host = try LocalAgentRegistry(hostRoot: root, baseParent: root.appendingPathComponent("homes"), secretStore: store)
        var payload = try plan.payload()
        let content = try routineJSON(["app_npub": npub(2), "channel_id": channel,
            "definition_sha256": plan.digest(), "type": "ambulando.routine.v1", "workspace_id": workspace])
        let proof = try NostrSerialization.sign(template: .init(kind: 27187, tags: [], content: content), secretScalar: key)
        payload["owner_proof"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proof))
        let bytes = Data(try routineJSON(payload).utf8)
        let timer = try entry.key
        try await host.installFreshSchedule(launch, proposal: bytes)
        let first = try XCTUnwrap(HostSchedule.load(store)[timer])
        XCTAssertEqual(first.localPreviousVersion, 0)
        let stopped = try await host.updateSchedule(key: timer, enable: false, request: nil)
        XCTAssertEqual(stopped, Data([0]))
        XCTAssertTrue(try HostSchedule.load(store).isEmpty)
        XCTAssertTrue(try HostSchedule.fenced(launch.scope, store: store))
        await host.shutdownAll()
        let restarted = try LocalAgentRegistry(hostRoot: root, baseParent: root.appendingPathComponent("homes"), secretStore: store)
        let status = try await restarted.updateSchedule(key: timer, enable: nil, request: nil)
        XCTAssertEqual(status, Data([0]))
        try await restarted.installFreshSchedule(launch, proposal: bytes)
        XCTAssertGreaterThan(try XCTUnwrap(HostSchedule.load(store)[timer]).cursor, first.cursor)
        let journal = LocalHistoryFixture()
        let run = id(), message = id()
        var scheduled = launch
        scheduled.trigger = "schedule"
        scheduled.slot = Date()
        scheduled.postToChat = true
        let declaration = try LocalRoutineDeclaration(payload: bytes, approved: launch.scope, localDevice: device, previousVersion: 0)
        let driver = try LocalRoutineDriver(declaration: declaration, launch: scheduled, journal: journal,
            consent: { launch.review }, agent: { _, _, _, _, _, _ in RoutineResult(result: "Final reply") },
            post: { author, body, occurrence, _ in
                XCTAssertEqual(author, launch.scope.executor)
                XCTAssertEqual(body, "Final reply")
                XCTAssertEqual(occurrence, run)
                return message
            })
        let runner = ManualRoutine(pool: AgentCapacityPool(), driver: driver, scope: launch.scope, localDevice: device)
        _ = try await runner.run(edition: launch.edition, occurrence: run, inputs: launch.inputs, scheduledAt: scheduled.slot)
        let history = await journal.entries
        let receipt = try JSONSerialization.jsonObject(with: XCTUnwrap(history.last)) as? RoutineObject
        XCTAssertEqual(receipt?["message_id"] as? String, message)
        await restarted.shutdownAll()
        let edit = try signed(spec(base, hour: 2))
        let updated = try entry.replacingSchedule(with: edit, now: Date())
        XCTAssertEqual(try updated.request.validate().draft.schedule?.hour, 2)
        XCTAssertEqual(try entry.request.validate().draft.schedule?.hour, 1)
        XCTAssertThrowsError(try updated.replacingSchedule(with: edit, now: Date()))
        XCTAssertThrowsError(try entry.replacingSchedule(with: signed(spec(base, hour: 2, prompt: "Different")), now: Date()))
    }
}

extension RoutineEngineTests {
    func testLocalInterruptedAndUnacknowledgedRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id())
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("host.db").path
        let scope = try makeScope(RoutinePlan(draft(), channel: channel, agent: npub(4), proposed: true))
        let run = id(), pending = id()
        func event(_ id: String, _ state: String, _ key: String? = nil) throws -> Data {
            var row = ["run_id": id, "state": state]
            row["step_key"] = key
            return Data(try routineJSON(row).utf8)
        }
        let signed = Data("prepared signature and ciphertext".utf8)
        do {
            let db = try LocalAgentDatabase(path: path)
            try db.reserve(scope, occurrence: run, slot: nil, start: event(run, "started"))
            for key in ["a","b"] { try db.append(scope, event: event(run, "started", key)) }
            try db.reserve(scope, occurrence: pending, slot: nil, start: event(pending, "started"))
            try db.stagePost(.init(scope: scope, author: scope.executor, payload: signed,
                                   completion: event(pending, "succeeded")), run: pending)
        }
        let db = try LocalAgentDatabase(path: path)
        for _ in 0..<2 {
            let posts = try db.recoverRoutine(scope)
            XCTAssertEqual(posts.map(\.payload), [signed])
            XCTAssertEqual(try db.pendingRoutineHistory(scope).filter { $0.payload.contains("interrupted") }.count, 3)
        }
        try db.append(scope, event: event(pending, "succeeded"))
        XCTAssertTrue(try db.recoverRoutine(scope).isEmpty)
    }
}
