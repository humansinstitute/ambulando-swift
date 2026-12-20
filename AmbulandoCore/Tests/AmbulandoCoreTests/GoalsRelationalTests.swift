import Foundation
import Testing
@testable import AmbulandoCore

@Suite struct GoalsRelationalTests {
    static let workspace = GoalWireTests.workspace, channel = GoalWireTests.channel, id = GoalWireTests.file

    static func value() throws -> Goal {
        var value = try Goal.create(name: "Canonical purpose", description: "Keep the full plan")
        value.checkpoints = [GoalCheckpoint(id: "string_1", title: "First", extra: .object([("future_cp", .bool(true))])), GoalCheckpoint(id: "a-b", title: "Second", reached: true)]
        value.links = [GoalLink(type: .chat, recordId: Fixtures.scopeA, channelId: channel, extra: .object([("future_link", .int(9))]))]
        value.pinnedRefs = [GoalLink(type: .doc, recordId: Fixtures.scopeB)]
        value.defaultChannelId = channel
        value.extra = .object([("future", .object([("retained", .bool(true)), ("large", .number("9007199254740993")), ("decimal", .number("0.123456789012345678901"))])), ("focus_rank", .string("a1"))])
        return value
    }

    @Test func manualCompletionAndReopeningSurviveRelationalReload() throws {
        func saveAndReload(_ goal: Goal, _ edit: GoalEdit, revision: Int) throws -> Goal {
            let original = [Self.id: goal]
            let next = try GoalEdit.applyAll([edit], to: goal)
            let changes = try GoalGraph(original).guardedChanges([Self.id: next], original: original)
            let rows = GoalsRelationalRepository.rows(goal: try #require(changes[Self.id]), id: Self.id,
                workspace: Self.workspace, channel: Self.channel, owner: TestKeys.npub,
                revision: revision, createdAt: .string("2026-11-27"), timestamp: "2026-11-27", actor: TestKeys.npub)
            let docs = try GoalsRelationalRows(goals: rows["goals"]!, checkpoints: rows["goal_checkpoints"]!,
                associations: rows["goal_associations"]!).documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
            return try #require(docs.first).goal
        }

        var current = try Self.value()
        current.description = "Updated by another editor"
        current.links.append(GoalLink(type: .task, recordId: Fixtures.scopeB))
        let done = try saveAndReload(current, .setStatus(expected: .active, value: .completed), revision: 8)
        #expect(done.status == .completed)
        #expect(try GoalTree(done).phase == .done)
        let reopened = try saveAndReload(done, .setStatus(expected: .completed, value: .active), revision: 9)
        #expect(reopened == current)
    }

    @Test func normalizedFactsRoundtripAndRetainReferenceIdentity() throws {
        let value = try Self.value()
        let rows = GoalsRelationalRepository.rows(goal: value, id: Self.id, workspace: Self.workspace, channel: Self.channel, owner: TestKeys.npub,
            revision: 7, createdAt: .string("2026-11-27"), timestamp: "2026-11-27", actor: TestKeys.npub)
        let documents = try GoalsRelationalRows(goals: rows["goals"]!, checkpoints: rows["goal_checkpoints"]!.reversed(), associations: rows["goal_associations"]!)
            .documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
        #expect(documents.count == 1)
        #expect(documents[0].id == Self.id && documents[0].versionId == "7" && documents[0].storage == .relational)
        #expect(documents[0].goal == value)
        #expect(documents[0].file.storageObjectId == nil)
        #expect(GoalMentions.suggestions(documents, query: MentionQuery("goal:")).first?.mention.npub == Self.id)
        #expect(documents[0].goal.links.first?.recordId == Fixtures.scopeA) // Thread UUID, never channel#root.
    }

    @Test func independentSharedMapperFixturePreservesDatesOrderPinsAndExactNumbers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("shared/goals-relational")
        let fixture = try JSONValue.parse(Data(contentsOf: root.appendingPathComponent("current-rows-v1.json")))
        let source = try Goal.parse(Data(contentsOf: root.appendingPathComponent("current-goal-v1.json")))
        let tables = fixture["tables"]!
        let id = "11111111-1111-4111-8111-111111111111"
        let document = try #require(GoalsRelationalRows(goals: tables["goals"]!.arrayValue!, checkpoints: tables["goal_checkpoints"]!.arrayValue!, associations: tables["goal_associations"]!.arrayValue!)
            .documents(workspaceId: id, channelId: id, owner: "npub1fixture").first)
        #expect(document.id == id && document.versionId == "7" && document.storage == .relational)
        #expect(document.goal.name == source.name && document.goal.startDate == source.startDate && document.goal.targetDate == source.targetDate)
        #expect(document.goal.checkpoints == source.checkpoints && document.goal.links == source.links && document.goal.pinnedRefs == source.pinnedRefs)
        #expect(document.goal.defaultChannelId == source.defaultChannelId && GoalFocus.rank(document.goal) == GoalFocus.rank(source))
        #expect(document.goal.extra["future"]?["integer"] == .number("9007199254740993"))
        #expect(document.goal.extra["future"]?["decimal"] == .number("0.123456789012345678901"))
    }

    @Test func malformedAndForeignChildrenFailClosed() throws {
        let original = GoalsRelationalRepository.rows(goal: try Self.value(), id: Self.id, workspace: Self.workspace, channel: Self.channel, owner: TestKeys.npub,
            revision: 7, createdAt: .string(""), timestamp: "", actor: TestKeys.npub)
        for field in ["workspace_id", "channel_id", "owner_npub", "goal_id", "position", "revision"] {
            var rows = original
            rows["goal_checkpoints"]![0] = rows["goal_checkpoints"]![0].setting(field, .string("foreign"))
            #expect(throws: (any Error).self) {
                try GoalsRelationalRows(goals: rows["goals"]!, checkpoints: rows["goal_checkpoints"]!, associations: rows["goal_associations"]!)
                    .documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
            }
        }
    }

    @Test func nativeReadCreateEditConflictAndRetryNeverWriteFiles() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let before = try #require(try await repository.snapshot())
        #expect(try before.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub).first?.goal == (try Self.value()))
        let next = try GoalEdit.setReached(id: "string_1", expected: false, reached: true).apply(to: Self.value())
        fixture.loseResponse()
        let saved = try await repository.save(goal: next, id: Self.id, before: before, actor: TestKeys.npub)
        #expect(saved.goal == next && saved.versionId == "2")
        #expect(fixture.batchAttempts == 2 && fixture.commits == 1)
        await #expect(throws: GoalError.self) { try await repository.save(goal: next, id: Self.id, before: before, actor: TestKeys.npub) }
        let fresh = try #require(try await repository.snapshot())
        let created = try await repository.save(goal: Goal.create(name: "New SQL goal", description: "No File body"), id: Fixtures.scopeB, before: fresh, actor: TestKeys.npub)
        #expect(created.id == Fixtures.scopeB && created.storage == .relational && created.versionId == "1")
        #expect(fixture.fileWrites == 0)
        #expect(fixture.tables["goal_history"]?.count == 2)
        #expect(fixture.tables["goal_checkpoint_history"]?.count == 2)
    }

    @Test func oversizedExtensionsAreRefusedBeforeAnyMutation() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let before = try #require(try await repository.snapshot())
        var value = try Self.value()
        value.extra = .object([("future", .string(String(repeating: "x", count: Goal.maxBytes)))])
        await #expect(throws: GoalError.invalid("This goal is too large to save.")) {
            try await repository.save(goal: value, id: Self.id, before: before, actor: TestKeys.npub)
        }
        #expect(fixture.batchAttempts == 0 && fixture.commits == 0)
    }

    @Test func generationMismatchAndRepeatedPageNeverPublishPartialRows() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        fixture.changeGenerationOnce()
        #expect(try await Self.repository(api).snapshot() != nil)
        await #expect(throws: (any Error).self) {
            try await GoalsRelationalSnapshot.load(query: { _, _, _ in
                .object([("version", .int(1)), ("generation", .string("1")), ("rows", .array([.object([("id", .string("a"))])])),
                    ("has_more", .bool(true)), ("next_after", .string("a"))])
            })
        }
    }

    @Test func stagingWithoutFenceUsesLegacyAndFencedStagingPauses() async throws {
        let identity = try await makeIdentity()
        for fenced in [false, true] {
            let transport = StubTransport { _ in
                (200, JSONValue.object([("version", .int(1)), ("authority", .object([("mode", .string("staging"))])),
                    ("fence", .object([("active", .bool(fenced))]))]).serialized())
            }
            let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: identity))
            if fenced { await #expect(throws: GoalSaveFailed.self) { try await Self.repository(api).snapshot() } }
            else { #expect(try await Self.repository(api).snapshot() == nil) }
            #expect(transport.recorded.allSatisfy { $0.url!.path.hasSuffix("/status") })
        }
    }

    @Test func uuidOnlyRelationalReferenceNeedsNoFileAndDenialStays403() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        var service = GoalsService(api: api, workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        service.workspaceOwner = TestKeys.npub
        #expect(try await service.resolveReference(Self.id).goal == (try Self.value()))
        let denied = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { _ in (403, ["code": "permission_denied"]) }, signer: identity))
        await #expect(throws: TowerError.http(status: 403, code: "permission_denied", stage: nil)) {
            try await GoalsRelationalRepository.resolve(api: denied, workspaceId: Self.workspace, workspaceOwner: TestKeys.npub, appNpub: Fixtures.appNpub, id: Self.id)
        }
    }

    @Test func missingActiveRowNeverReadsRetainedFileBytes() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let legacy = GoalWireTests.Tower(try Self.value())
        let transport = StubTransport { request in
            let path = request.url!.path
            if path.hasSuffix("/read") { return (404, ["code": "row_not_found"]) }
            if path.hasSuffix("/files/" + Self.id) { return (200, ["file": legacy.fileRow()]) }
            return try fixture.handle(request)
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: identity))
        var service = GoalsService(api: api, workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        service.workspaceOwner = TestKeys.npub
        await #expect(throws: (any Error).self) { try await service.resolveReference(Self.id) }
        #expect(!transport.recorded.contains { $0.url!.path.hasSuffix("/object") })
    }

    @Test func stagedImportedReferenceStillReadsLegacyUntilFenced() async throws {
        let identity = try await makeIdentity(), original = try Self.value()
        let legacy = GoalWireTests.Tower(original)
        let transport = StubTransport { request in
            if request.url!.path.hasSuffix("/read") { return (409, ["code": "authority_unavailable"]) }
            if request.url!.path.hasSuffix("/status") {
                return (200, JSONValue.object([("version", .int(1)), ("authority", .object([("mode", .string("staging"))])), ("fence", .null)]).serialized())
            }
            return try legacy.handle(request)
        }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: transport, signer: identity))
        var service = GoalsService(api: api, workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        service.workspaceOwner = TestKeys.npub
        #expect(try await service.resolveReference(Self.id).goal == original)
    }

    @Test func sealedSnapshotRelaunchOfflineAndAuthorityStampPreventLegacyFallback() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity(), dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Self.workspace, appNpub: Fixtures.appNpub, label: "Goals", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        func service(_ transport: any HTTPTransport) throws -> GoalsService {
            try WorkspaceSync(store: LocalStore(directory: dir), engine: SyncEngine(), identity: identity, transport: transport).goals(connection, workspace)
        }
        let live = try service(StubTransport { try fixture.handle($0) })
        let loaded = try await live.load()
        #expect(loaded.goals.first?.storage == .relational)
        let canonical = try #require(loaded.goals.first)
        var old = canonical.goal; old.name = "Delayed legacy content"
        await live.remember(GoalsSnapshot(space: loaded.space, goals: [GoalDocument(file: canonical.file, versionId: UUID().uuidString.lowercased(), goal: old)], unreadable: []))
        #expect(await live.cached()?.goals.first?.goal.name == canonical.goal.name)
        let offline = try service(StubTransport { _ in throw URLError(.notConnectedToInternet) })
        #expect(await offline.cached()?.goals.first?.goal == (try Self.value()))
        await #expect(throws: (any Error).self) { try await offline.edit(Self.id, [.setReached(id: "string_1", expected: false, reached: true)]) }
        #expect(await offline.cached()?.goals.first?.versionId == "1")
        let vanished = try service(StubTransport { request in
            if request.url!.path.contains("/native-v1/") { return (404, ["code": "namespace_not_available"]) }
            return try fixture.handle(request)
        })
        await #expect(throws: (any Error).self) { try await vanished.load() }
        #expect(await vanished.cached()?.goals.count == 1)
        #expect(fixture.fileWrites == 0)
        fixture.freeze()
        await #expect(throws: (any Error).self) { try await live.create(Goal.create(name: "Blocked", description: "Frozen"), channelId: Self.channel) }
        #expect(await live.cached()?.goals.count == 1)
        let revoked = try service(StubTransport { request in
            if request.url!.path.contains("/native-v1/") { return (403, ["code": "permission_denied"]) }
            return try fixture.handle(request)
        })
        await #expect(throws: (any Error).self) { try await revoked.load() }
        #expect(await revoked.cached() == nil)
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        let cache = LocalContentSnapshot(store: try LocalStore(directory: dir), identity: identity, boundary: boundary)
        try await cache.store.writer.invalidateLocalContent(workspace: workspace.id, record: Self.channel)
        #expect(await live.cached() == nil)
    }

    static func repository(_ api: TowerAPI) -> GoalsRelationalRepository {
        GoalsRelationalRepository(api: api, workspaceId: workspace, workspaceOwner: TestKeys.npub, appNpub: Fixtures.appNpub, channelId: channel, owner: TestKeys.npub)
    }

    @Test func committedCreateLostAcrossRelaunchRecoversExactRequestOnce() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity(), dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Self.workspace, appNpub: Fixtures.appNpub, label: "Goals", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let boundary = try WorkspaceBoundary(connection: connection, workspace: workspace)
        var first = Self.repository(api)
        first.cache = LocalContentSnapshot(store: try LocalStore(directory: dir), identity: identity, boundary: boundary)
        let before = try #require(try await first.snapshot())
        fixture.dropResponses(2)
        await #expect(throws: (any Error).self) {
            try await first.save(goal: Goal.create(name: "Created once", description: "Keep this draft"), id: Fixtures.scopeB, before: before, actor: TestKeys.npub)
        }
        #expect(fixture.commits == 1)
        var reopened = Self.repository(api)
        reopened.cache = LocalContentSnapshot(store: try LocalStore(directory: dir), identity: identity, boundary: boundary)
        let retry = try await reopened.save(goal: Goal.create(name: "Created once", description: "Keep this draft"), id: Fixtures.scopeA, before: before, actor: TestKeys.npub)
        #expect(retry.id == Fixtures.scopeB)
        #expect(try await !reopened.recoverPending())
        let recovered = try #require(try await reopened.snapshot())
        #expect(try recovered.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub).filter { $0.id == Fixtures.scopeB }.count == 1)
        #expect(fixture.commits == 1 && fixture.tables["goal_history"]?.count == 1)
    }

    final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        var tables: [String: [JSONValue]]
        var generation = 1, batchAttempts = 0, commits = 0, fileWrites = 0
        private var receipts: [String: JSONValue] = [:]
        private var lose = false, change = false, frozen = false, drops = 0
        init() throws {
            tables = GoalsRelationalRepository.rows(goal: try GoalsRelationalTests.value(), id: id, workspace: workspace, channel: channel, owner: TestKeys.npub,
                revision: 1, createdAt: .string("2026-11-27"), timestamp: "2026-11-27", actor: TestKeys.npub)
            tables["goals_authority"] = [.object([("id", .string(channel)), ("workspace_id", .string(workspace)), ("channel_id", .string(channel)), ("owner_npub", .string(TestKeys.npub)),
                ("revision", .int(1)), ("mode", .string("relational")), ("epoch", .int(1)), ("contract_version", .int(1)), ("schema_version", .string("ambulando-goals-relational-1"))])]
        }
        func loseResponse() { lock.withLock { lose = true } }
        func dropResponses(_ count: Int) { lock.withLock { drops = count } }
        func changeGenerationOnce() { lock.withLock { change = true } }
        func freeze() { lock.withLock { frozen = true } }
        func handle(_ request: URLRequest) throws -> (Int, Any) {
            try lock.withLock {
                let path = request.url!.path
                if path.contains("/native-v1/") {
                    #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") != nil)
                    let body = try JSONValue.parse(request.httpBody!)
                    if path.hasSuffix("/read") {
                        guard let row = tables["goals"]?.first(where: { $0["id"] == body["id"] }) else { return (404, ["code": "row_not_found"]) }
                        return (200, JSONValue.object([("version", .int(1)), ("generation", .string(String(generation))), ("channel_id", .string(channel)), ("row", row)]).serialized())
                    }
                    if path.hasSuffix("/status") { return (200, JSONValue.object([("version", .int(1)), ("authority", .object([("mode", .string(frozen ? "frozen" : "active")), ("revision", .string("1")), ("content_type", .string(Goal.mime))]))]).serialized()) }
                    if path.hasSuffix("/query") {
                        if change && body["table"] == .string("goal_checkpoints") { change = false; generation += 1 }
                        if let requested = body["generation"]?.stringValue, requested != String(generation) { return (409, ["code": "snapshot_changed"]) }
                        let table = body["table"]!.stringValue!
                        let rows = (tables[table] ?? []).sorted { $0["id"]!.stringValue! < $1["id"]!.stringValue! }
                        return (200, JSONValue.object([("version", .int(1)), ("generation", .string(String(generation))), ("rows", .array(rows)), ("has_more", .bool(false)), ("next_after", .null)]).serialized())
                    }
                    if path.hasSuffix("/batch") {
                        batchAttempts += 1
                        let operation = body["operation_id"]!.stringValue!
                        if let receipt = receipts[operation] {
                            if drops > 0 { drops -= 1; throw URLError(.networkConnectionLost) }
                            return (200, receipt.serialized())
                        }
                        var next = tables, results: [JSONValue] = []
                        for op in body["operations"]!.arrayValue! {
                            let table = op["table"]!.stringValue!, rowId = op["id"]!.stringValue!, kind = op["kind"]!.stringValue!
                            var rows = next[table] ?? []
                            let prior = rows.first { $0["id"] == .string(rowId) }
                            let revision = prior?["revision"]?.intValue ?? 0
                            if kind == "insert" ? prior != nil : revision != op["expected_revision"]?.intValue { return (409, ["code": "row_conflict"]) }
                            var row = prior ?? .object([])
                            for (key, value) in op["data"]?.objectValue ?? [] { row = row.setting(key, value) }
                            row = row.setting("id", .string(rowId)).setting("workspace_id", .string(workspace)).setting("channel_id", .string(channel)).setting("revision", .int(revision + 1))
                            rows.removeAll { $0["id"] == .string(rowId) }
                            if kind != "delete" { rows.append(row) }
                            next[table] = rows
                            results.append(.object([("table", .string(table)), ("kind", .string(kind)), ("row", row)]))
                        }
                        tables = next; generation += 1; commits += 1
                        let result = JSONValue.object([("version", .int(1)), ("operation_id", .string(operation)), ("generation", .string(String(generation))), ("results", .array(results))])
                        receipts[operation] = result
                        if drops > 0 { drops -= 1; throw URLError(.networkConnectionLost) }
                        if lose { lose = false; throw URLError(.networkConnectionLost) }
                        return (200, result.serialized())
                    }
                }
                if request.httpMethod == "POST" { fileWrites += 1 }
                if path.hasSuffix("/scopes") { return (200, ["scopes": [Fixtures.scope(Fixtures.scopeA, workspace: workspace, name: "Home")]]) }
                if path.hasSuffix("/channels") {
                    var row = Fixtures.channel(channel, scope: Fixtures.scopeA, workspace: workspace, name: "Goals")
                    row["metadata"] = GoalsSpace.metadata(owner: TestKeys.npub)
                    return (200, ["channels": [row]])
                }
                if path.hasSuffix("/members") { return (200, ["members": [Fixtures.member(TestKeys.npub, name: "Owner")]]) }
                if path.hasSuffix("/grants") { return (200, ["grants": [["principal": ["npub": TestKeys.npub], "access_level": "manage"]]]) }
                return (404, ["code": "unexpected_route"])
            }
        }
    }
}

extension GoalsRelationalTests {
    @Test func partialImportGuardsExistingEndpointWithoutChangingItsContent() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let before = try #require(try await repository.snapshot())
        let data = GoalPlanImportTests().plan()
        let plan = try GoalPlanImport.preview(data: data, baseline: [], workspaceId: Self.workspace, channelId: Self.channel)
        let first = plan.edits.filter { $0.value.name == "Build" }
        _ = try await repository.saveBatch(first, before: before, actor: TestKeys.npub, importOnly: true)
        let fresh = try #require(try await repository.snapshot())
        let docs = try fresh.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
        let partial = try GoalPlanImport.preview(data: data, baseline: docs, workspaceId: Self.workspace, channelId: Self.channel)
        let saved = try await repository.saveBatch(partial.edits, before: fresh, actor: TestKeys.npub, importOnly: true)
        let endpoint = try #require(docs.first { $0.goal.name == "Build" })
        let touched = try #require(saved.first { $0.id == endpoint.id })
        #expect(touched.goal == endpoint.goal && touched.versionId == "2")
        #expect(saved.count == 2 && fixture.tables["goal_history"]?.count == 3)
        #expect(fixture.commits == 2)
    }

    @Test func retiredGoalIdentityCannotBeReused() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let before = try #require(try await repository.snapshot())
        var tables = before.tables
        let row = try #require(tables["goals"]?.first)
        tables["goals"] = [row.setting("tombstoned_at", .string("2026-01-01T00:00:00Z"))]
        let retired = GoalsRelationalRepository.Snapshot(generation: before.generation, authority: before.authority, tables: tables)
        await #expect(throws: GoalError.self) {
            try await repository.saveBatch([Self.id: Goal(name: "Replacement", description: "No")], before: retired, actor: TestKeys.npub)
        }
        let plan = try GoalPlanImport.preview(data: GoalPlanImportTests().plan(), baseline: [],
                                              workspaceId: Self.workspace, channelId: Self.channel)
        let reserved = try #require(plan.edits.keys.sorted().last)
        tables["goals"] = [row.setting("id", .string(reserved)).setting("tombstoned_at", .string("2026-01-01T00:00:00Z"))]
        tables["goal_checkpoints"] = []
        tables["goal_associations"] = []
        let hidden = GoalsRelationalRepository.Snapshot(generation: before.generation, authority: before.authority, tables: tables)
        await #expect(throws: GoalError.self) {
            try await repository.saveBatch(plan.edits, before: hidden, actor: TestKeys.npub, importOnly: true)
        }
        #expect(fixture.batchAttempts == 0)
    }

    @Test func launchVideosBranchJoinAndReopen() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let before = try #require(try await repository.snapshot())
        let approach = UUID().uuidString.lowercased(), sets = UUID().uuidString.lowercased()
        let rigs = UUID().uuidString.lowercased(), boards = UUID().uuidString.lowercased(), launch = Self.id
        func plan(_ name: String, _ predecessors: Set<String>, _ phase: GoalTree.Phase = .waiting) throws -> Goal {
            var goal = Goal(name: name, description: "")
            goal.setPlanningText(name: name, description: "")
            var tree = try GoalTree(goal)
            tree.phase = phase
            tree.predecessors = predecessors
            if name != "Launch Videos" { tree.parents = [launch] }
            return try tree.applying(to: goal)
        }
        var values = try [launch: plan("Launch Videos", [boards, rigs]), boards: plan("Storyboards", [sets]),
                          sets: plan("Sets and Assets", [approach]), rigs: plan("People and Agent Rigs", [approach]),
                          approach: plan("Marketing Video Approach", [], .done)]
        let graph = try GoalGraph(values)
        #expect(graph.ready(sets) && graph.ready(rigs) && !graph.ready(boards) && !graph.ready(launch))
        #expect(try graph.levels()[launch] == 3)
        #expect(graph.component(launch).count == 5)
        fixture.loseResponse()
        _ = try await repository.saveBatch(values, before: before, actor: TestKeys.npub)
        #expect(fixture.batchAttempts == 2 && fixture.commits == 1 && fixture.tables["goal_history"]?.count == 5)
        let fresh = try #require(try await repository.snapshot())
        let docs = try fresh.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
        #expect(docs.count == 5 && docs.allSatisfy { $0.goal.planningDescription.isEmpty })
        let early = try plan("Launch Videos", [boards, rigs], .underway)
        let running = try graph.guardedChanges([launch: early], original: values)
        #expect(running[launch] == early)
        let premature = try plan("Launch Videos", [boards, rigs], .done)
        await #expect(throws: GoalError.self) { try await repository.saveBatch([launch: premature], before: fresh, actor: TestKeys.npub) }
        let cycle = try plan("Marketing Video Approach", [launch])
        await #expect(throws: GoalError.self) { try await repository.saveBatch([approach: cycle], before: fresh, actor: TestKeys.npub) }
        var child = values[sets]!
        child.targetDate = "2027-01-14"
        child.description = "Updated inline"
        var tree = try GoalTree(child)
        tree.phase = .done
        let updated = try tree.applying(to: child)
        let saved = try await repository.saveBatch([sets: updated], before: fresh, actor: TestKeys.npub)
        #expect(Set(saved.map(\.id)) == [sets, approach])
        #expect(saved.first { $0.id == sets }?.goal.targetDate == "2027-01-14")
        let extra = UUID().uuidString.lowercased()
        await #expect(throws: GoalError.self) {
            try await repository.saveBatch([sets: updated, extra: child], before: fresh, actor: TestKeys.npub)
        }
        #expect(fixture.tables["goals"]?.count == 5 && fixture.fileWrites == 0)
        values[sets] = updated
        values[boards] = try plan("Storyboards", [sets], .done)
        values[rigs] = try plan("People and Agent Rigs", [approach], .done)
        let ready = try GoalGraph(values)
        #expect(ready.ready(launch))
        #expect(try ready.guardedChanges([launch: early], original: values).count == 5)
        values[launch] = early
        values[rigs] = try plan("People and Agent Rigs", [approach], .blocked)
        let reset = try GoalGraph(values).guardedChanges([approach: plan("Marketing Video Approach", [])], original: values)
        #expect(reset[rigs] == nil)
        #expect(reset[launch] == nil)
        for id in [sets, boards] { #expect(try GoalTree(reset[id]!).phase == .waiting) }
    }

    @Test func malformedCoordinatesKeepLinkedGoalsEditable() throws {
        var valid = try Self.value()
        valid.extra = valid.extra.setting(GoalTree.key, .object([("x", .int(12)), ("y", .int(-8))]))
        for raw in [#""NaN""#, #""Infinity""#, #""12""#, "null", "1e999", "-1e999", "{}", "[]", "true"] {
            var child = try Self.value()
            let data = try JSONValue.parse(Data(#"{"x":\#(raw),"y":-1e40,"parent_ids":["\#(Self.id)"]}"#.utf8))
            child.extra = child.extra.setting(GoalTree.key, data)
            let original = [Self.id: valid, Fixtures.scopeB: child]
            let graph = try GoalGraph(original)
            #expect(graph.component(Self.id).count == 2)
            #expect(graph.nodes[Self.id]?.x == 12 && graph.nodes[Self.id]?.y == -8)
            var draft = try #require(graph.nodes[Fixtures.scopeB])
            #expect(draft.x == nil && draft.y == -100000)
            draft.blocker = "Waiting for cast"
            let edit = try draft.applying(to: child)
            let changes = try graph.guardedChanges([Fixtures.scopeB: edit], original: original)
            let saved = try #require(changes[Fixtures.scopeB])
            #expect(saved.extra[GoalTree.key]?["x"] == nil)
            #expect(try GoalTree(saved) == draft)
        }
    }

    @Test func nativeStatusControlsWritesDespiteMigrationMarker() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        let marker = try #require(fixture.tables["goals_authority"]?.first)
        fixture.tables["goals_authority"] = [marker.setting("mode", .string("frozen"))]
        let before = try #require(try await repository.snapshot())
        var edit = try Self.value()
        edit.name = "Active native authority"
        _ = try await repository.save(goal: edit, id: Self.id, before: before, actor: TestKeys.npub)
        #expect(fixture.commits == 1 && fixture.fileWrites == 0)
        fixture.tables["goals_authority"] = [marker]
        fixture.freeze()
        await #expect(throws: GoalSaveFailed.self) { try await repository.snapshot() }
    }

    @Test func treeWireBoundsAndExtensions() throws {
        var goal = try Self.value()
        goal.extra = goal.extra.setting(GoalTree.key, .object([("future", .int(42)), ("x", .int(100001))]))
        var tree = try GoalTree(goal)
        #expect(tree.x == 100000)
        let saved = try tree.applying(to: goal)
        #expect(saved.extra[GoalTree.key]?["future"] == .int(42))
        tree.y = .nan
        #expect(throws: GoalError.self) { try tree.applying(to: goal) }
        tree.y = -100001
        #expect(throws: GoalError.self) { try tree.applying(to: goal) }
        goal.extra = goal.extra.setting(GoalTree.key, .object([("successor_ids", .array([]))]))
        #expect(throws: GoalError.self) { try GoalTree(goal) }
    }
}

extension GoalsRelationalTests {
    @Test func editorRefusesStaleDraftAndDeniedLinkedCreation() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"), transport: StubTransport { try fixture.handle($0) }, signer: identity))
        var service = GoalsService(api: api, workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        service.workspaceOwner = TestKeys.npub
        let original = try await service.resolveReference(Self.id)
        var draft = try GoalTree(original.goal)
        draft.phase = .blocked
        draft.blocker = "Waiting for cast"
        let edit = try draft.applying(to: original.goal)
        let saved = try await service.saveTree([Self.id: edit], baseline: [original], channelId: Self.channel)
        #expect(try GoalTree(saved[0].goal).blocker == draft.blocker)
        await #expect(throws: GoalError.self) {
            try await service.saveTree([Self.id: original.goal], baseline: [original], channelId: Self.channel)
        }

        await #expect(throws: GoalError.self) {
            try await service.saveTree([Fixtures.scopeB: Goal(name: "New", description: "New")],
                                       baseline: [original], channelId: Self.channel, requireFullBaseline: true)
        }
        let denied = StubTransport { request in
            if request.url!.path.hasSuffix("/batch") { return (403, ["code": "permission_denied"]) }
            return try fixture.handle(request)
        }
        let client = TowerClient(origin: try TowerOrigin("https://tower.example"), transport: denied, signer: identity)
        var restricted = GoalsService(api: TowerAPI(client: client), workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        restricted.workspaceOwner = TestKeys.npub
        draft.predecessors.insert(Fixtures.scopeB)
        let linked = try draft.applying(to: original.goal)
        await #expect(throws: TowerError.self) {
            try await restricted.saveTree([Self.id: linked, Fixtures.scopeB: Goal(name: "New", description: "New")],
                                          baseline: saved, channelId: Self.channel)
        }
        #expect(denied.recorded.filter { $0.url!.path.hasSuffix("/batch") }.count == 1)
        #expect(fixture.commits == 1 && fixture.fileWrites == 0)
    }
}

extension GoalsRelationalTests {
    @Test func deleteRetriesWithHistoryAndBlocksStaleLinkedCreation() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repo = Self.repository(api)
        let before = try #require(try await repo.snapshot())
        let doc = try #require(try before.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub).first)
        fixture.loseResponse()
        let retired = try await repo.saveBatch([doc.id: doc.goal], before: before, actor: TestKeys.npub, deleting: doc)
        #expect(retired.isEmpty && fixture.commits == 1 && fixture.batchAttempts == 2)
        let stamp = fixture.tables["goals"]?.first?["tombstoned_at"]
        #expect(stamp?.stringValue != nil && fixture.tables["goal_history"]?.first?["tombstoned_at"] == stamp)
        #expect(fixture.tables["goal_associations"]?.count == 2 && fixture.tables["goal_checkpoint_history"]?.count == 2)
        await #expect(throws: TowerError.self) {
            try await GoalsRelationalRepository.resolve(api: api, workspaceId: Self.workspace,
                workspaceOwner: repo.workspaceOwner, appNpub: repo.appNpub, id: doc.id)
        }
        let child = Goal(name: "Late", description: "Child")
        var tree = try GoalTree(child)
        tree.parents = [doc.id]
        let late = try tree.applying(to: child)
        await #expect(throws: GoalError.self) {
            try await repo.saveBatch([UUID().uuidString.lowercased(): late], before: before, actor: TestKeys.npub)
        }
        #expect(fixture.commits == 1 && fixture.tables["goals"]?.count == 1)
    }

    @Test func moveEitherEndpointAndProtectArchivedAndPromotedReferences() throws {
        let ids = (0..<4).map { _ in UUID().uuidString.lowercased() }
        func doc(_ i: Int, _ goal: Goal) throws -> GoalDocument {
            let file = try FileRecord(raw: JSONSerialization.data(withJSONObject: ["workspace_id": Self.workspace,
                "channel_id": Self.channel, "id": ids[i]]))
            return GoalDocument(file: file, versionId: "1", goal: goal, storage: .relational)
        }
        let base = Goal(name: "Swarming", description: "Stage")
        for parent in [true, false] {
            let key = parent ? \GoalTree.parents : \GoalTree.predecessors
            var tree = try GoalTree(base)
            tree[keyPath: key] = [ids[0], ids[2]]
            var rows = try [doc(0, base), doc(1, tree.applying(to: base)), doc(2, base), doc(3, base)]
            func edge(_ a: Int, _ b: Int) -> GoalBoardLink { .init(source: ids[a], target: ids[b], parent: parent) }
            let link = edge(0, 1)
            let moved = try link.edits(in: rows, replacingWith: edge(0, 3))
            #expect(try GoalTree(moved[ids[1]]!)[keyPath: key] == [ids[2]])
            #expect(try GoalTree(moved[ids[3]]!)[keyPath: key] == [ids[0]])
            let changed = try link.edits(in: rows, replacingWith: edge(3, 1))
            #expect(try GoalTree(changed[ids[1]]!)[keyPath: key] == [ids[2], ids[3]])
            #expect(throws: GoalError.self) { try link.edits(in: rows, replacingWith: edge(2, 1)) }
            #expect(throws: GoalError.self) { try link.edits(in: rows, replacingWith: edge(1, 1)) }
            #expect(throws: GoalError.self) { try link.edits(in: rows, replacingWith: edge(1, 2)) }
            var archived = rows[1].goal
            archived.status = .archived
            rows[1] = try doc(1, archived)
            #expect(throws: GoalError.self) { try rows[0].validateDeletion(in: rows) }
            #expect(throws: GoalError.self) { try link.edits(in: rows, replacingWith: nil) }
            archived.extra = .object([(GoalTree.key, .object([("checkpoint_goal_ids", .object([("old", .string(ids[0]))]))]))])
            rows[1] = try doc(1, archived)
            #expect(throws: GoalError.self) { try rows[0].validateDeletion(in: rows) }
        }
    }
}

extension GoalsRelationalTests {
    private struct LateRead: HTTPTransport {
        let stale: StubTransport
        let retire: @Sendable () async throws -> Void
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let response = try await stale.send(request)
            if request.url?.path.hasSuffix("/read") == true { try await retire() }
            return response
        }
    }

    @Test(arguments: [true, false]) func deletionOvertakesDirectReadAndSurvivesRestart(reference: Bool) async throws {
        let current = try Fixture(), old = try Fixture(), identity = try await makeIdentity()
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Self.workspace, appNpub: Fixtures.appNpub, label: "Goals", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        func service(_ transport: any HTTPTransport) throws -> GoalsService {
            try WorkspaceSync(store: LocalStore(directory: dir), engine: SyncEngine(), identity: identity, transport: transport).goals(connection, workspace)
        }
        let live = try service(StubTransport { try current.handle($0) })
        let loaded = try await live.load()
        let document = try #require(loaded.goals.first)
        let epoch = try await live.cache?.epoch()
        let delayed = try service(LateRead(stale: StubTransport { try old.handle($0) }, retire: {
            try await live.deleteGoal(document)
        }))
        await #expect(throws: CancellationError.self) {
            if reference { _ = try await delayed.resolveReference(Self.id) }
            else { _ = try await delayed.read(Self.id) }
        }
        await delayed.remember(document, epoch: epoch)
        let reopened = try service(StubTransport { _ in throw URLError(.notConnectedToInternet) })
        #expect(await reopened.cached()?.goals.isEmpty == true)
        #expect(current.commits == 1)
    }
}

extension GoalsRelationalTests {
    @Test func linkCreationBeatsStaleDeleteAndDeniedMoveIsAtomic() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repo = Self.repository(api)
        let before = try #require(try await repo.snapshot())
        let old = try #require(try before.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub).first)
        let left = UUID().uuidString.lowercased(), right = UUID().uuidString.lowercased()
        let goal = Goal(name: "Swarming", description: "Test")
        var tree = try GoalTree(goal)
        tree.predecessors = [old.id]
        let rows = try await repo.saveBatch([left: tree.applying(to: goal), right: goal], before: before, actor: TestKeys.npub)
        await #expect(throws: GoalError.self) {
            try await repo.saveBatch([old.id: old.goal], before: before, actor: TestKeys.npub, deleting: old)
        }
        let link = GoalBoardLink(source: old.id, target: left, parent: false)
        let edits = try link.edits(in: rows, replacingWith: GoalBoardLink(source: old.id, target: right, parent: false))
        let head = try #require(try await repo.snapshot())
        let denied = Self.repository(TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { _ in (403, ["code": "permission_denied"]) }, signer: identity)))
        await #expect(throws: TowerError.self) { try await denied.saveBatch(edits, before: head, actor: TestKeys.npub) }
        #expect(fixture.commits == 1)
        let moved = try await repo.saveBatch(edits, before: head, actor: TestKeys.npub)
        let byID = Dictionary(uniqueKeysWithValues: moved.map { ($0.id, $0.goal) })
        #expect(try GoalTree(byID[left]!).predecessors.isEmpty)
        #expect(try GoalTree(byID[right]!).predecessors == [old.id])
        #expect(fixture.commits == 2)
    }
}

extension GoalsRelationalTests {
    @Test func lostDeleteReceiptRetiresCachedCopiesOnReplay() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity(), dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let connection = ConnectionRecord(origin: try TowerOrigin("https://tower.example"), signerNpub: TestKeys.npub, towerNpub: TestKeys.npub)
        let workspace = WorkspaceRecord(id: Self.workspace, appNpub: Fixtures.appNpub, label: "Goals", slug: nil, towerBaseURL: nil, role: "owner", ownerNpub: TestKeys.npub, raw: Data())
        let transport = StubTransport { try fixture.handle($0) }
        func service() throws -> GoalsService {
            try WorkspaceSync(store: LocalStore(directory: dir), engine: SyncEngine(), identity: identity, transport: transport).goals(connection, workspace)
        }
        let first = try service()
        let loaded = try await first.load()
        let document = try #require(loaded.goals.first)
        await first.rememberWorkspace(loaded, epoch: try await first.cache?.epoch(), scopeByChannel: [:])
        fixture.dropResponses(2)
        await #expect(throws: (any Error).self) { try await first.deleteGoal(document) }
        #expect(fixture.commits == 1 && fixture.batchAttempts == 2)
        let reopened = try service()
        #expect(await reopened.cached()?.goals.count == 1)
        #expect(await reopened.cachedWorkspace()?.goals.count == 1)
        var repo = Self.repository(reopened.api)
        repo.cache = reopened.cache
        #expect(try await repo.recoverPending())
        #expect(try await !repo.recoverPending())
        let offline = try service()
        #expect(await offline.cached()?.goals.isEmpty == true)
        #expect(await offline.cachedWorkspace()?.goals.isEmpty == true)
        #expect(fixture.commits == 1 && fixture.batchAttempts == 3)
    }
}

extension GoalsRelationalTests {
    @Test func reviewedEditsRequireExactSnapshotAndOneBatch() async throws {
        let fixture = try Fixture(), identity = try await makeIdentity()
        let api = TowerAPI(client: TowerClient(origin: try TowerOrigin("https://tower.example"),
            transport: StubTransport { try fixture.handle($0) }, signer: identity))
        let repository = Self.repository(api)
        var service = GoalsService(api: api, workspaceId: Self.workspace, appNpub: Fixtures.appNpub, viewer: TestKeys.npub, identity: identity)
        service.workspaceOwner = TestKeys.npub
        let source = """
        "file":"\(Self.id)","version":"\(Self.workspace)","sha256":"\(String(repeating: "b", count: 64))"
        """
        let plan = Data("""
        {"schema":"ambulando.goal-plan.v1",\(source),"nodes":[
        {"id":"a","name":"Build","aliases":[],"status":"completed","x":10,"y":20,"deliverable":false,"predecessors":[]},
        {"id":"b","name":"Ship","aliases":[],"status":"not_started","x":50,"y":20,"deliverable":true,"predecessors":[]}]}
        """.utf8)
        let manifest = Data("""
        {"schema":"ambulando.goal-edits.v1","summary":"Group work","workspace":"\(Self.workspace)",
        "channel":"\(Self.channel)","source":{"schema":"ambulando.goal-plan.v1",\(source)},
        "parent":{"sourceId":"b","oldName":"Ship","predecessors":[],"successors":[]},
        "edits":[{"sourceId":"a","oldName":"Build","predecessors":[],"successors":[],"addParent":"b"}]}
        """.utf8)
        let before = try #require(try await repository.snapshot())
        let inserts = try GoalPlanImport.preview(data: plan, baseline: [], workspaceId: Self.workspace, channelId: Self.channel)
        _ = try await repository.saveBatch(inserts.edits, before: before, actor: TestKeys.npub, importOnly: true)
        let snapshot = try #require(try await repository.snapshot())
        let docs = try snapshot.documents(workspaceId: Self.workspace, channelId: Self.channel, owner: TestKeys.npub)
        let review = try GoalPlanChanges.preview(data: manifest, baseline: docs, workspaceId: Self.workspace, channelId: Self.channel)
        await #expect(throws: GoalError.self) {
            try await service.saveTree(inserts.edits, baseline: docs, channelId: Self.channel, reviewedChanges: manifest)
        }
        let saved = try await service.saveTree(review.edits, baseline: docs, channelId: Self.channel, reviewedChanges: manifest)
        let child = try #require(saved.first { $0.goal.name == "Build" })
        #expect(child.goal.status == .completed)
        #expect(try GoalTree(child.goal).parents.count == 1)
        await #expect(throws: GoalError.self) {
            try await service.saveTree(review.edits, baseline: docs, channelId: Self.channel, reviewedChanges: manifest)
        }
        #expect(fixture.commits == 2 && fixture.fileWrites == 0)
    }
}
