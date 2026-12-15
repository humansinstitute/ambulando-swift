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
            if url.path.hasSuffix("/encryption/state") {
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

    private func makeScope(_ plan: RoutinePlan) throws -> RoutineAuthority {
        let point = P256.Signing.PrivateKey().publicKey.x963Representation
        return RoutineAuthority(
            origin: "https://fixture.invalid", service: npub(1), workspace: workspace,
            app: npub(2), channel: channel, owner: npub(3), executor: npub(4), installation: point.hexString,
            suite: InstallationChallenge.suite, fingerprint: SHA256Hex.of(point),
            routine: plan.routine, binding: id(), decision: id(), edition: plan.version, grant: id(),
            snapshot: try plan.digest())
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
        for expired in [false, true] {
            let revoked = Fixture(scope: authority)
            if expired { await revoked.expireLease() } else { await revoked.revokeAfterClaim() }
            do {
                try await record(revoked).evaluate(now: wake, device: device, installation: authority.installation, pool: pool)
                XCTFail()
            } catch RoutineError.unsupportedAuthority {}
            let stopped = await revoked.history
            XCTAssertEqual(stopped, ["begin", "claim read", "interrupted read"])
        }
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
    func read(scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
              object: String, member: String?, maximum: Int) throws -> Data {
        guard scope == self.scope, object == fxDirectory, member == "sample.txt" else {
            throw RoutineError.unsupportedAuthority
        }
        return Data("hello".utf8)
    }

    func stage(scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String,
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
    var lifetime: Int64 = 30
    func expireLease() { lifetime = -1 }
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
        return .leased(
            previous: id(), occurrence: consent.occurrence, expires: Int64(Date().timeIntervalSince1970) + lifetime)
    }
    func restrictedAgent(scope: RoutineAuthority, lease: RoutineAuthority.Head, prompt: String,
                         inputs: Data, permissions: [String]) throws -> RoutineResult {
        XCTAssertEqual(scope, self.scope)
        guard case .leased(_, let occurrence, _) = lease, occurrences.contains(occurrence), !revoked else {
            throw RoutineError.unsupportedAuthority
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
        _ scope: RoutineAuthority, lease: RoutineAuthority.Head, step: String, result: RoutineResult,
        finalOutputs: Data?
    ) {
        XCTAssertEqual(finalOutputs != nil, step == "choose")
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
        return FxWorker(executable: URL(fileURLWithPath: path))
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
                lease: .leased(previous: id(), occurrence: id(), expires: Int64.max), step: "choose", verify: {})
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
        XCTAssertThrowsError(try FxRequest(source: source, digest: "", arguments: Data(count: 65537), content: nil))
        let oversized = try JSONEncoder().encode(["text": String(repeating: "a", count: 32769)])
        do {
            _ = try await worker.invoke(FxRequest(source: source, digest: FxProgram.digest(source),
                arguments: oversized, content: nil))
            XCTFail("Accepted oversized output")
        } catch FxError.invalid {}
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
