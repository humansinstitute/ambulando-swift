import XCTest
@testable import AmbulandoCore

final class PersonalTaskNavigationTests: XCTestCase {
    private func personalHarness() async throws -> WorkHarness {
        let h = try await WorkHarness.make()
        var raw = Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, name: "Note to Self")
        raw["kind"] = "dm"; raw["participant_npubs"] = [TestKeys.npub]
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: Fixtures.scopeA,
            [try ChannelRecord(raw: Fixtures.json(raw))], complete: false)
        try await h.store.writer.replaceMembers(workspaceId: h.workspace.id,
            [try MemberRecord(workspaceId: h.workspace.id, raw: Fixtures.json(Fixtures.member(TestKeys.npub, name: "Human")))])
        h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel1, title: "Unassigned personal", state: "ready")
        h.work.seedTask(scope: Fixtures.scopeA, channel: Fixtures.channel2, title: "Unrelated", state: "ready", assignee: TestKeys.npub)
        return h
    }

    func testRepeatedEntryReadsOnlyPersonalChannelOnce() async throws {
        let h = try await personalHarness()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let sync = h.sync
        for _ in 0..<6 {
            await sync.refreshPersonalTasks(h.connection, h.workspace)
            await h.engine.waitUntilIdle()
        }
        let paths = h.transport.recorded.compactMap { $0.url?.path }
        print("PERSONAL_NAVIGATION visits=6 reads=\(paths.count) personal=\(paths.filter { $0.contains(Fixtures.channel1) }.count)")
        XCTAssertTrue(paths.allSatisfy { $0.hasSuffix("/channels/\(Fixtures.channel1)/tasks") }, "Reminders fetched unrelated channels or discovery")
        XCTAssertEqual(paths.count, 1, "Repeated entry must reuse the canonical task cache")
    }

    func testOverlappingEntriesRecheckFreshnessAndForceRefresh() async throws {
        let h = try await personalHarness()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let sync = h.sync
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<30 { group.addTask { await sync.refreshPersonalTasks(h.connection, h.workspace) } }
        }
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.transport.recorded.count, 1)
        // A new sync value/reopened screen shares only the same boundary's successful-read stamp.
        await h.sync.refreshPersonalTasks(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.transport.recorded.count, 1)
        let key = Reminders.personalRefreshKey(h.connection, h.workspace, channel: Fixtures.channel1)
        try await h.store.writer.setState(key, String(Date().addingTimeInterval(-61).timeIntervalSince1970))
        await sync.refreshPersonalTasks(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.transport.recorded.count, 2)
        await sync.refreshPersonalTasks(h.connection, h.workspace, force: true)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.transport.recorded.count, 3)
        let another = ConnectionRecord(id: h.connection.id, origin: h.connection.origin, signerNpub: "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5", towerNpub: h.connection.towerNpub, createdAt: h.connection.createdAt)
        XCTAssertNotEqual(key, Reminders.personalRefreshKey(another, h.workspace, channel: Fixtures.channel1))
        XCTAssertNotEqual(key, Reminders.personalRefreshKey(h.connection, WorkspaceRecord(id: Fixtures.workspaceId2, appNpub: h.workspace.appNpub, label: "Other", slug: nil, towerBaseURL: nil, role: nil, ownerNpub: nil, raw: Data()), channel: Fixtures.channel1))
    }

    func testPersonalQueryIncludesUnassignedBeyondLimitAndFailsClosed() async throws {
        let h = try await personalHarness()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let records = (0..<601).map { n in
            TaskRecord(workspaceId: h.workspace.id, id: UUID().uuidString.lowercased(), scopeId: Fixtures.scopeA,
                channelId: Fixtures.channel1, title: "Personal \(n)", description: nil, state: "blocked", priority: "sand",
                assignedToNpub: nil, rowVersion: 1, createdAt: "2026-12-02", updatedAt: "2026-12-02")
        }
        try await h.store.writer.upsertTasks(workspaceId: h.workspace.id, records)
        let rows = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: TestKeys.npub)
        XCTAssertEqual(rows.count, 601)
        XCTAssertTrue(rows.allSatisfy { $0.assignedToNpub == nil })
        let foreign = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5")
        XCTAssertTrue(foreign.isEmpty)
        var duplicate = Fixtures.channel(Fixtures.channel2, scope: Fixtures.scopeA, name: "Another name")
        duplicate["kind"] = "dm"; duplicate["participant_npubs"] = [TestKeys.npub]
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: Fixtures.scopeA,
            [try ChannelRecord(raw: Fixtures.json(duplicate))], complete: false)
        let ambiguous = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: TestKeys.npub)
        XCTAssertTrue(ambiguous.isEmpty)
        await h.sync.refreshPersonalTasks(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertTrue(h.transport.recorded.isEmpty)
        try await h.store.writer.upsertChannels(workspaceId: h.workspace.id, scopeId: Fixtures.scopeA, [], complete: true)
        let revoked = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: TestKeys.npub)
        XCTAssertTrue(revoked.isEmpty)
    }

    func testNormalStatesAndOvertakenResponse() async throws {
        for state in TaskState.allCases {
            XCTAssertEqual(Reminders.listsPersonalState(state.rawValue), !state.isTerminal)
            XCTAssertEqual(Reminders.listsPersonalState(state.rawValue, showCompleted: true), state != .archive && state != .archived)
        }
        let h = try await personalHarness()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        let row = TaskRecord(workspaceId: h.workspace.id, id: UUID().uuidString.lowercased(), scopeId: Fixtures.scopeA,
            channelId: Fixtures.channel1, title: "Overtaken", description: nil, state: "ready", priority: "sand",
            assignedToNpub: nil, rowVersion: 1, createdAt: "2026-12-02", updatedAt: "2026-12-02")
        try await h.store.writer.setState("local-content.epoch", "new-access")
        try await h.store.writer.savePersonalTasks(workspace: h.workspace.id, channel: Fixtures.channel1,
            rows: [row], freshness: "test-freshness", epoch: "old-access")
        let saved = try await h.store.reader.task(workspaceId: h.workspace.id, id: row.id)
        let stamp = try await h.store.reader.state("test-freshness")
        XCTAssertNil(saved); XCTAssertNil(stamp)
    }
    func testFailedReadKeepsCanonicalCacheAndDoesNotStampSuccess() async throws {
        let h = try await personalHarness()
        defer { try? FileManager.default.removeItem(at: h.chat.directory) }
        await h.sync.refreshPersonalTasks(h.connection, h.workspace)
        await h.engine.waitUntilIdle()
        let before = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: TestKeys.npub)
        let key = Reminders.personalRefreshKey(h.connection, h.workspace, channel: Fixtures.channel1)
        try await h.store.writer.setState(key, nil)
        let failed = WorkspaceSync(store: h.store, engine: h.engine, identity: h.chat.identity,
            transport: StubTransport { _ in (500, Fixtures.json(["code": "temporary_failure"])) })
        await failed.refreshPersonalTasks(h.connection, h.workspace, force: true)
        await h.engine.waitUntilIdle()
        let retained = try await h.store.reader.personalTasks(workspaceId: h.workspace.id, signer: TestKeys.npub)
        let stamp = try await h.store.reader.state(key)
        XCTAssertEqual(retained, before); XCTAssertNil(stamp)
        await h.sync.refreshPersonalTasks(h.connection, h.workspace, force: true)
        await h.engine.waitUntilIdle()
        let recovered = try await h.store.reader.state(key)
        XCTAssertNotNil(recovered)
    }

}
