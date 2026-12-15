import Foundation
import XCTest
@testable import AmbulandoCore

/// Release 2 of the App Data manifest (version 2, additive: personal inbox columns and the app-owned file partition) negotiated by exact
/// identity. The personal inbox of an activated workspace is app-owned: commands planned by the client over the actor-private generic row
/// (CAS + receipts), joined onto the pre-existing typed source activity counters, with no typed inbox call and no typed fallback.
final class AppDataProfileTests: XCTestCase {
    typealias H = AppDataHarness
    let table = "resource_view_states", files = "file_resource_view_states"

    private func world(storage: Int, predates: Bool = false) async throws -> AppDataWorld {
        let w = try await AppDataWorld.make()
        w.winns.storageVersion = storage
        w.winns.predatesNegotiation = predates
        if storage >= 2 { w.winns.served = [table, files] }
        return w
    }

    private func access(_ w: AppDataWorld, _ family: AppDataFamily = .resourceViewState) async throws -> AppDataAccess {
        await (try w.api(w.winnsConnection)).appDataAccess(family, workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
    }

    // MARK: Identity

    func testExactVersionAndDigestPairsOfBothReleasesAreKnownAndNothingElse() {
        XCTAssertEqual(AppDataRelease.profile(version: "1", sha256: "2aa33c758776e0cbf3c77a102ea17495b07646085f37901ce30e0a67aec9fe91"), .v52)
        XCTAssertEqual(AppDataRelease.profile(version: "2", sha256: "a1372dc90a9ed00d504ca2f10c523891851beab08f3e412bf9bdfad08464c2bf"), .v53)
        XCTAssertNil(AppDataRelease.profile(version: "1", sha256: AppDataProfile.v53.manifestSha256), "a digest never names another version")
        XCTAssertNil(AppDataRelease.profile(version: "2", sha256: AppDataProfile.v52.manifestSha256))
        XCTAssertNil(AppDataRelease.profile(version: "3", sha256: AppDataProfile.v53.manifestSha256))
        XCTAssertNil(AppDataRelease.profile(version: "2", sha256: "1e9573d3adceae30687be06bccba850300b9bb241078cb1c2a680413b15d5040"), "the superseded candidate digest is not accepted")
        XCTAssertNil(AppDataRelease.profile(version: "2", sha256: AppDataProfile.v53.manifestSha256.uppercased()))
    }

    private func status(version: String, sha: String, verified: Bool? = true, tables: [String]? = nil, ready: Bool = true) -> AppDataCapabilityStatus {
        let names = tables ?? ["resource_view_states", "file_resource_view_states"]
        return .status(appSlug: "ambulando", manifestVersion: version, manifestSha256: sha, ready: ready,
                       tables: Dictionary(uniqueKeysWithValues: names.map { ($0, .init(bindingState: "active", verified: true)) }),
                       limits: .init(snapshotMaxRows: 2000, snapshotMaxBytes: 8_000_000, batchMaxOps: 100), readProfileVerified: verified,
                       storageManifestVersion: version == "2" ? "2" : nil)   // the pair a workspace on release 2 reports: storage 2 behind read profile 2
    }

    func testDecisionsAcceptEachReleaseOnlyWithItsOwnProofAndSuspendEverythingElse() {
        let two = AppDataProfile.v53, one = AppDataProfile.v52
        let accepted = AppDataDecision.decide(status(version: "2", sha: two.manifestSha256), family: .resourceViewState, everGeneric: false)
        XCTAssertEqual(accepted.route, .generic); XCTAssertEqual(accepted.profile, .v53)
        XCTAssertEqual(AppDataDecision.decide(status(version: "2", sha: two.manifestSha256), family: .fileResourceViewState, everGeneric: false).route, .generic)
        let legacy = AppDataDecision.decide(status(version: "1", sha: one.manifestSha256, tables: ["resource_view_states"]), family: .resourceViewState, everGeneric: false)
        XCTAssertEqual(legacy.route, .generic); XCTAssertEqual(legacy.profile, .v52)
        XCTAssertEqual(AppDataDecision.decide(status(version: "1", sha: one.manifestSha256, tables: ["resource_view_states"]), family: .fileResourceViewState, everGeneric: false).route, .typed,
                       "release 1 has no file partition: nothing generic to move")
        for (name, bad) in [("wrong pair", status(version: "2", sha: one.manifestSha256)), ("unknown digest", status(version: "2", sha: String(repeating: "a", count: 64))),
                            ("unknown version", status(version: "3", sha: two.manifestSha256)), ("superseded candidate", status(version: "2", sha: "1e9573d3adceae30687be06bccba850300b9bb241078cb1c2a680413b15d5040"))] {
            let d = AppDataDecision.decide(bad, family: .resourceViewState, everGeneric: true)
            XCTAssertEqual(d.route, .suspended, name); XCTAssertEqual(d.reason, "manifest_mismatch", name)
        }
        XCTAssertEqual(AppDataDecision.decide(status(version: "2", sha: two.manifestSha256, verified: false), family: .resourceViewState, everGeneric: true).route, .suspended)
        XCTAssertEqual(AppDataDecision.decide(status(version: "2", sha: two.manifestSha256, verified: nil), family: .resourceViewState, everGeneric: true).reason, "profile_unverified",
                       "release 2 is never trusted without the server calling its read profile verified")
        XCTAssertEqual(AppDataDecision.decide(status(version: "2", sha: two.manifestSha256, tables: ["resource_view_states"]), family: .resourceViewState, everGeneric: true).reason, "not_ready",
                       "a missing file partition makes release 2 not ready, whichever family asks")
        XCTAssertEqual(AppDataDecision.decide(status(version: "2", sha: two.manifestSha256, ready: false), family: .resourceViewState, everGeneric: true).reason, "not_ready")
    }

    // MARK: Negotiation

    func testAnUpgradedWorkspaceIsAskedLegacyFirstThenOptsIntoReleaseTwoOnlyWhenItProvesItIsReady() async throws {
        let w = try await world(storage: 2)
        let access = try await access(w)
        XCTAssertEqual(access.route, .generic); XCTAssertEqual(access.profile, .v53)
        XCTAssertEqual(w.winns.profileHeaders, [nil, "2"], "the unversioned statement first, then the explicit opt-in")
        XCTAssertEqual(access.client?.context.profile, .v53)
        _ = try await access.client!.readAll(.resourceViewState)
        _ = try await access.client!.sync(cursor: nil)
        XCTAssertEqual(w.winns.profileHeaders.dropFirst().filter { $0 != "2" }.count, 0, "every later v5 request of a release 2 workspace selects release 2: \(w.winns.profileHeaders)")
    }

    func testAWorkspaceStillOnManifestOneIsAskedOnceExactlyAsTheInstalledBuildAsks() async throws {
        let w = try await world(storage: 1)
        let access = try await access(w)
        XCTAssertEqual(access.route, .generic); XCTAssertEqual(access.profile, .v52)
        XCTAssertEqual(w.winns.profileHeaders, [nil])
        _ = try await access.client!.readAll(.resourceViewState)
        XCTAssertEqual(w.winns.profileHeaders, [nil, nil], "release 1 sends no header")
    }

    func testAServerThatPredatesNegotiationStaysOnItsExactManifestOne() async throws {
        let w = try await world(storage: 2, predates: true)
        let access = try await access(w)
        XCTAssertEqual(access.profile, .v52)
        XCTAssertEqual(w.winns.profileHeaders, [nil], "no storage identity or negotiation feature: no opt-in is attempted")
    }

    func testAnExplicitConflictOnTheOptInKeepsTheLegacyAnswerButAnythingElseSuspendsWithoutDowngrading() async throws {
        let refused = try await world(storage: 2)
        refused.winns.rejectsProfileTwo = true
        let kept = try await access(refused)
        XCTAssertEqual(kept.profile, .v52, "409 unsupported_read_profile is the one answer that keeps the legacy profile")
        XCTAssertEqual(refused.winns.profileHeaders, [nil, "2"])

        let unverified = try await world(storage: 2)
        unverified.winns.readProfileVerified = false
        let held = try await access(unverified)
        XCTAssertEqual(held.route, .suspended, "an unverified release 2 answer is not trusted and not downgraded")
        XCTAssertNil(held.client)

        let broken = try await world(storage: 2)
        broken.winns.inject(.status(503, "app_data_unavailable"), matching: "capabilities")   // the legacy answer
        let transient = try await access(broken)
        XCTAssertEqual(transient.route, .suspended)
    }

    func testTheLegacyProfileOfAnUpgradedWorkspaceHidesTheFilePartition() async throws {
        let w = try await world(storage: 2)
        w.winns.external(files, id: H.uuid(910), data: H.viewData(H.uuid(911), viewed: "3", type: "file"))
        w.winns.external(table, id: H.uuid(912), data: H.viewData(H.uuid(913), viewed: "3"))
        let (client, _) = try await H.client(w.winns)
        let sync = try await client.sync(cursor: nil)
        XCTAssertEqual(sync.upserts.map(\.id), [H.uuid(912)], "a file row is never visible to the legacy profile")
        let snapshot = try await client.readAll(.resourceViewState)
        XCTAssertEqual(snapshot.upserts.map(\.id), [H.uuid(912)])
    }

    /// The two capability answers a live NStack (image ef97141, manifest 2 approved) gave on 2026-12-02, byte for byte as the server wrote them.
    func testTheLiveCapabilityAnswersNegotiateReleaseTwoAndTheLegacyProfileStaysReleaseOne() async throws {
        func fixture(_ name: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")) }
        let legacy = try fixture("live-capabilities-headerless.json"), release2 = try fixture("live-capabilities-v2.json")
        XCTAssertEqual(AppDataDecision.decide(AppDataCapabilityStatus.parse(status: 200, body: legacy), family: .resourceViewState, everGeneric: false).profile, .v52)
        XCTAssertEqual(AppDataDecision.decide(AppDataCapabilityStatus.parse(status: 200, body: release2), family: .resourceViewState, everGeneric: false).profile, .v53)
        XCTAssertEqual(AppDataDecision.decide(AppDataCapabilityStatus.parse(status: 200, body: release2), family: .fileResourceViewState, everGeneric: false).route, .generic)
        let transport = StubTransport { request in
            let wantsTwo = request.value(forHTTPHeaderField: AppDataTransport.profileHeader) == "2"
            return (200, try JSONSerialization.jsonObject(with: wantsTwo ? release2 : legacy))
        }
        let client = TowerClient(origin: try TowerOrigin("https://sb4.example"), transport: transport, signer: try await makeIdentity())
        let answer = await AppDataClient(client: client, context: try AppDataContext(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)).capabilities()
        XCTAssertEqual(AppDataDecision.decide(answer, family: .resourceViewState, everGeneric: false).profile, .v53)
        XCTAssertEqual(transport.recorded.map { $0.value(forHTTPHeaderField: AppDataTransport.profileHeader) }, [nil, "2"])
    }

    // MARK: Reads

    private func raw(_ type: String, _ id: String, activity: Int, viewed: Int, inbox: Bool = true) -> [String: Any] {
        var state: [String: Any] = ["workspace_id": Fixtures.workspaceId2, "resource_type": type, "resource_id": id, "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1,
                                    "activity_version": activity, "viewed_activity_version": viewed, "attention_activity_version": activity, "row_version": 1, "updated_at": "2026-11-02T10:00:00.000Z"]
        // What a server that still runs the typed inbox would add; the client must never use it.
        if inbox { state["inbox_version"] = 9; state["inbox_dismissed_activity_version"] = 99; state["inbox_dismissed"] = true; state["inbox_unread"] = false }
        return state
    }

    func testReleaseTwoJoinsTheStoredInboxRowOntoTypedActivityAndIgnoresTypedInboxFieldsAndFiles() async throws {
        let w = try await world(storage: 2)
        let task = H.uuid(920), doc = H.uuid(921), file = H.uuid(922)
        var data = H.viewData(task, viewed: "5"); data["inbox_version"] = 3; data["inbox_dismissed_activity_version"] = "7"; data["inbox_unread_activity_version"] = NSNull()
        w.winns.external(table, id: H.uuid(930), data: data)
        w.winnsTyped.states = [raw("task", task, activity: 7, viewed: 1), raw("document", doc, activity: 4, viewed: 4), raw("file", file, activity: 8, viewed: 3)]
        let states = try await (try w.api(w.winnsConnection)).viewStates(workspaceId: Fixtures.workspaceId2, appNpub: TestKeys.npub)
        XCTAssertEqual(Set(states.map(\.id)), ["task:\(task)", "document:\(doc)"], "file state is held")
        let t = try XCTUnwrap(states.first { $0.resourceType == .task }), d = try XCTUnwrap(states.first { $0.resourceType == .document })
        XCTAssertEqual(t.inboxVersion, 3); XCTAssertEqual(t.inboxDismissedActivityVersion, 7); XCTAssertTrue(t.isInboxDismissed, "dismissed through the version the card showed")
        XCTAssertEqual(t.activityVersion, 7, "the source activity is the pre-existing typed counter")
        XCTAssertEqual(t.viewedActivityVersion, 5, "the stored watermark wins over a smaller typed one")
        XCTAssertEqual(d.inboxVersion, 0, "no row yet: token 0, the typed server's inbox fields are ignored")
        XCTAssertNil(d.inboxDismissedActivityVersion); XCTAssertFalse(d.isInboxDismissed)
        let newer = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: task, scopeId: nil, channelId: nil, activityVersion: 8, viewedActivityVersion: 5, updatedAt: "")
        XCTAssertFalse(TowerAPI.overlay([newer], views: ["task:\(task)": .init(viewed: 5, inboxVersion: 3, dismissedThrough: 7, unreadOverride: nil)], profile: .v53)[0].isInboxDismissed,
                       "newer activity resurfaces a dismissed card")
        XCTAssertNil(TowerAPI.overlay([newer], views: [:], profile: .v52)[0].inboxVersion, "manifest one stores no inbox state, so no control is offered")
    }

    // MARK: Commands over the generic row

    private func seed(_ w: AppDataWorld, activity: Int = 20, viewed: Int = 3, resource: String = H.task) async throws {
        var state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: resource, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: activity, viewedActivityVersion: viewed, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        state.inboxVersion = 0
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: false)
    }

    @discardableResult
    private func inbox(_ w: AppDataWorld, _ payload: [String: any Sendable], id: String, resource: String = H.task) async throws -> WriteItem? {
        var full = payload; full["resource_type"] = "task"; full["resource_id"] = resource
        _ = try await w.winnsStore.writer.enqueueWrite(id: id, connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: resource, payload: full))
        try await w.winnsSender.drain(w.winnsConnection)
        return try await w.winnsStore.reader.writeItem(id: id)
    }

    private func delivered(_ w: AppDataWorld, _ payload: [String: any Sendable], id: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let left = try await inbox(w, payload, id: id)
        XCTAssertNil(left, "the queued change was delivered", file: file, line: line)
    }

    private func state(_ w: AppDataWorld, _ id: String) async throws -> WriteState? { try await w.winnsStore.reader.writeItem(id: id)?.state }

    private func stored(_ w: AppDataWorld) -> [String: Any]? { w.winns.rowsOf(table).first }

    func testChatDoneFreezesOneReadAndDismissWriteAcrossLostResponse() async throws {
        let w = try await world(storage: 2)
        let id = UUID().uuidString.lowercased()
        var chat = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .thread, resourceId: id,
                                   scopeId: Fixtures.scopeA, channelId: Fixtures.channel1, activityVersion: 21,
                                   viewedActivityVersion: 3, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        chat.inboxVersion = 0
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: chat.workspaceId, [chat])
        let intent = WriteIntent(kind: .inboxState, targetId: id, payload: [
            "resource_type": "thread", "resource_id": id, "expected_inbox_version": 0,
            "observed_activity_version": 20, "dismissed_activity_version": 20, "viewed_activity_version": 20, "unread": false])
        _ = try await w.winnsStore.writer.enqueueWrite(id: "chat-done", connection: w.winnsConnection,
                                                       workspace: w.winnsWorkspace, intent: intent)
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await w.winnsSender.drain(w.winnsConnection)
        let first = try await state(w, "chat-done")
        XCTAssertEqual(first, .retrying)
        try await w.winnsStore.writer.retryWrite(id: "chat-done", force: true)
        try await w.winnsSender.drain(w.winnsConnection)
        let attempts = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(AppDataCodec.canonicalJSON(attempts.first?.body as Any), AppDataCodec.canonicalJSON(attempts.last?.body as Any))
        let row = try XCTUnwrap(stored(w))
        XCTAssertEqual(row["viewed_activity_version"] as? String, "20")
        XCTAssertEqual(row["inbox_dismissed_activity_version"] as? String, "20")
        XCTAssertEqual(row["inbox_version"] as? Int, 1)
        let local = try await w.winnsStore.reader.viewState(workspaceId: chat.workspaceId, type: .thread, id: id)
        XCTAssertEqual(local?.viewedActivityVersion, 20)
        XCTAssertEqual(local?.isInboxDismissed, false)
        XCTAssertEqual(local?.underlyingUnread, true)
    }

    func testCombinedDoneOnlyClearsCoveredOverridesAndMovesTokenOnce() throws {
        for version: Int64 in [20, 21] {
            let before = AppDataInbox.Row(id: H.task, rowVersion: 3, viewed: 22, inboxVersion: 4, unreadOverride: version)
            let after = try XCTUnwrap(AppDataInbox.apply(.readAndDismiss(observed: 20), to: before))
            XCTAssertEqual(after.viewed, 22)
            XCTAssertEqual(after.unreadOverride, version == 20 ? nil : version)
            XCTAssertEqual(after.dismissedThrough, 20)
            XCTAssertEqual(after.inboxVersion, 5)
        }
    }

    func testDoneUndoAndMarkUnreadAreAppOwnedCASWritesOnTheGenericRowAndNeverTypedCalls() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        let beforeTyped = w.winnsTypedPaths().count
        try await delivered(w, ["expected_inbox_version": 0, "dismissed_activity_version": 20], id: "done-1")
        var row = try XCTUnwrap(stored(w))
        XCTAssertEqual(row["inbox_dismissed_activity_version"] as? String, "20"); XCTAssertEqual(row["inbox_version"] as? Int, 1)
        XCTAssertEqual(row["viewed_activity_version"] as? String, "0", "Done never marks anything read; the first row starts at 0 and the typed counter supplies the cursor")
        XCTAssertEqual(row["row_version"] as? String, "1", "the first row is an insert at expected version 0")
        XCTAssertEqual(w.winns.profileHeaders.dropFirst().compactMap { $0 }.last, "2")

        try await delivered(w, ["expected_inbox_version": 1, "dismissed_activity_version": NSNull()], id: "undo-1")
        row = try XCTUnwrap(stored(w))
        XCTAssertTrue(row["inbox_dismissed_activity_version"] is NSNull); XCTAssertEqual(row["inbox_version"] as? Int, 2); XCTAssertEqual(row["row_version"] as? String, "2")

        try await delivered(w, ["expected_inbox_version": 2, "unread": true, "observed_activity_version": 20], id: "unread-1")
        row = try XCTUnwrap(stored(w))
        XCTAssertEqual(row["inbox_unread_activity_version"] as? String, "20"); XCTAssertEqual(row["inbox_version"] as? Int, 3)
        XCTAssertEqual(w.winnsTypedPaths().count, beforeTyped, "no typed inbox or read call was made")
        let local = try await w.winnsStore.reader.viewState(workspaceId: Fixtures.workspaceId2, type: .task, id: H.task)
        XCTAssertEqual(local?.inboxVersion, 3); XCTAssertTrue(local?.inboxMarkedUnread ?? false)
    }

    func testScopedViewStateUsesGenericAuthorityWithoutQueryingOtherResources() async throws {
        let w = try await world(storage: 2)
        let other = UUID().uuidString.lowercased()
        let workspace = w.winnsWorkspace.id
        w.winnsTyped.states = [H.task, other].map { id in
            ["workspace_id": workspace, "resource_id": id, "resource_type": "task",
             "channel_id": Fixtures.channel1, "activity_version": 20, "viewed_activity_version": 3, "inbox_version": 0]
        }
        w.winns.external(table, id: UUID().uuidString.lowercased(), data: [
            "resource_type": "task", "resource_id": H.task, "viewed_activity_version": "20",
            "scope_id": Fixtures.scopeA, "channel_id": Fixtures.channel1, "inbox_version": 3, "inbox_unread_activity_version": "20"
        ])
        let api = try w.api(w.winnsConnection)
        let access = try await access(w)
        let scoped = try await api.eventViewStates(workspaceId: workspace, appNpub: TestKeys.npub,
            scope: .init(channel: Fixtures.channel1, type: .task), ids: [H.task], access: access)
        let states = try XCTUnwrap(scoped)
        XCTAssertEqual(states.map(\.resourceId), [H.task])
        XCTAssertEqual(states.first?.viewedActivityVersion, 20)
        XCTAssertEqual(states.first?.inboxVersion, 3)
        XCTAssertEqual(states.first?.inboxMarkedUnread, true)
        let queries = w.winns.recorded.filter { $0.path.hasSuffix("/query") }
        XCTAssertEqual(queries.count, 1)
        let filters = queries.first?.body?["where"] as? [[String: String]]
        XCTAssertEqual(filters?.first { $0["column"] == "resource_id" }?["value"], H.task)
    }

    func testAnActualReadAtTheSameCursorEndsTheOverrideAndMovesTheTokenInOneWrite() async throws {
        let w = try await world(storage: 2)
        try await seed(w, activity: 20, viewed: 20)
        try await delivered(w, ["expected_inbox_version": 0, "unread": true, "observed_activity_version": 20], id: "unread-2")
        XCTAssertEqual(stored(w)?["inbox_unread_activity_version"] as? String, "20")
        XCTAssertEqual(stored(w)?["viewed_activity_version"] as? String, "0")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "read-2", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
            "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": 20] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        let row = try XCTUnwrap(stored(w))
        XCTAssertTrue(row["inbox_unread_activity_version"] is NSNull, "the same cursor still ends the override")
        XCTAssertEqual(row["viewed_activity_version"] as? String, "20")
        XCTAssertEqual(row["inbox_version"] as? Int, 2); XCTAssertEqual(row["row_version"] as? String, "2")
        XCTAssertEqual(w.winnsTypedPaths().filter { $0.contains("/resource-view-states/") }.count, 0, "no typed read call")
    }

    func testADismissalSurvivesAReadAndTheTokenOfAnotherDeviceMakesTheCardAdoptItsState() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        try await delivered(w, ["expected_inbox_version": 0, "dismissed_activity_version": 20], id: "done-3")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "read-3", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
            "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": 25] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(stored(w)?["inbox_dismissed_activity_version"] as? String, "20", "a read never lifts a dismissal")
        XCTAssertEqual(stored(w)?["inbox_version"] as? Int, 1, "a read that changes no inbox field leaves the token alone")
        // Another device restored the card first: this card's decision (token 1) is stale, so it adopts the stored state and writes nothing.
        w.winns.external(table, id: stored(w)!["id"] as! String, data: ["inbox_dismissed_activity_version": NSNull(), "inbox_version": 2])
        let writes = w.winnsWrites()
        try await delivered(w, ["expected_inbox_version": 1, "dismissed_activity_version": 21], id: "done-stale")
        XCTAssertEqual(w.winnsWrites(), writes, "a stale token is a domain conflict, never a replay")
        let local = try await w.winnsStore.reader.viewState(workspaceId: Fixtures.workspaceId2, type: .task, id: H.task)
        XCTAssertEqual(local?.inboxVersion, 2); XCTAssertFalse(local?.isInboxDismissed ?? true)
    }

    func testANoOpCommandWritesNothingAndARowVersionRaceReplansWithANewMutationId() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        try await delivered(w, ["expected_inbox_version": 0, "dismissed_activity_version": NSNull()], id: "undo-noop")
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty, "restoring what was never dismissed creates no row")
        try await delivered(w, ["expected_inbox_version": 0, "dismissed_activity_version": 20], id: "done-4")
        let writes = w.winnsWrites()
        try await delivered(w, ["expected_inbox_version": 1, "dismissed_activity_version": 20], id: "done-again")
        XCTAssertEqual(w.winnsWrites(), writes, "dismissing through the same version again is a no-op")
        // A watermark-only native write moved the row version but not the token: the same intent replans against the newer row.
        w.winns.external(table, id: stored(w)!["id"] as! String, data: ["viewed_activity_version": "9"])
        try await delivered(w, ["expected_inbox_version": 1, "unread": true, "observed_activity_version": 20], id: "unread-race")
        XCTAssertEqual(stored(w)?["viewed_activity_version"] as? String, "9", "the newer watermark is preserved")
        XCTAssertEqual(stored(w)?["inbox_unread_activity_version"] as? String, "20")
        XCTAssertEqual(stored(w)?["inbox_version"] as? Int, 2)
    }

    func testAFileReadWritesItsOwnPartitionWithNoTypedFallback() async throws {
        let w = try await world(storage: 2)
        let file = H.uuid(951)
        let state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .file, resourceId: file, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 6, viewedActivityVersion: 0, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: false)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "file-read-2", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: file, payload: [
            "resources": [["resource_type": "file", "resource_id": file, "viewed_activity_version": 6] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winnsWrites(), 1); XCTAssertEqual(w.winns.rowsOf(files).first?["viewed_activity_version"] as? String, "6")
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty, "a file row never enters the legacy table")
        XCTAssertTrue(w.winnsTypedPaths().isEmpty, "nothing falls back to a typed call")
    }

    func testReleaseOneKeepsItsWatermarkOnlyWriteAndOffersNoInbox() async throws {
        let w = try await world(storage: 1)
        try await seed(w)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "inbox-v52", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winnsWrites(), 0); XCTAssertTrue(w.winnsTypedPaths().isEmpty, "no typed fallback for an activated workspace")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "read-v52", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
            "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": 12] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(stored(w)?["viewed_activity_version"] as? String, "12"); XCTAssertNil(stored(w)?["inbox_version"])
    }

    /// The shared planner vectors (also replayed by the web planner): the same input must give the same outcome and the same data.
    func testTheInboxPlannerReplaysTheSharedVectors() throws {
        let vectors = AppDataParityTests.load("app-data-inbox-vectors-v1.json")
        for c in vectors["cases"] as! [[String: Any]] {
            let name = c["name"] as! String
            let existing = (c["existing"] as? [String: Any]).map { e in
                AppDataInbox.Row(id: e["id"] as! String, rowVersion: Int(e["row_version"] as! String)!, viewed: Int64(e["viewed"] as! String)!, inboxVersion: e["inbox_version"] as! Int,
                                 dismissedThrough: (e["dismissed"] as? String).flatMap(Int64.init), unreadOverride: (e["unread"] as? String).flatMap(Int64.init))
            }
            let cmd = c["command"] as! [String: Any]
            let observed = (cmd["observed"] as? String).flatMap(Int64.init) ?? 0
            let command: AppDataInbox.Command = switch cmd["kind"] as! String {
            case "dismiss": .dismiss(observed: observed); case "restore": .restore; case "markUnread": .markUnread(observed: observed); default: .view(observed: observed) }
            let r = c["resource"] as! [String: String]
            let outcome = try AppDataInbox.plan(command, existing: existing, expectedInboxVersion: c["expected_inbox_version"] as! Int,
                                                resource: .init(type: r["type"]!, id: r["id"]!, scopeId: r["scope_id"]!, channelId: r["channel_id"]!),
                                                mutationId: c["mutation_id"] as! String)
            let expect = c["expect"] as! [String: Any]
            switch (outcome, expect["outcome"] as! String) {
            case (.noop, "noop"), (.conflict, "conflict"): break
            case (.write(let plan), "write"):
                XCTAssertEqual(plan.opName, expect["op"] as? String, name)
                XCTAssertEqual(plan.expectedRowVersion, expect["expected_row_version"] as? String, name)
                XCTAssertEqual(plan.mutationId, c["mutation_id"] as? String, name)
                XCTAssertEqual(AppDataCodec.canonicalJSON(plan.data ?? [:]), AppDataCodec.canonicalJSON(expect["data"] as Any), name)
            default: XCTFail("\(name): got \(outcome)")
            }
        }
    }

    /// The language-neutral vectors of the web planner (`sol/tests/fixtures/app-data/inbox-commands.v1.json`, contract
    /// ambulando-inbox-commands v1, SHA256 f4046bd9…): the same input must give the same operation, key, version and data.
    func testTheInboxPlannerReplaysTheWebPlannersVectors() throws {
        let fixture = AppDataParityTests.load("inbox-commands.v1.json")
        XCTAssertEqual(fixture["contract"] as? String, "ambulando-inbox-commands")
        for v in fixture["vectors"] as! [[String: Any]] {
            let name = v["name"] as! String, input = v["input"] as! [String: Any], expect = v["expected"] as! [String: Any]
            let existing = (input["existing"] as? [String: Any]).map { e in
                AppDataInbox.Row(id: e["id"] as! String, rowVersion: Int(e["row_version"] as! String)!, viewed: Int64(e["viewed_activity_version"] as! String)!,
                                 inboxVersion: e["inbox_version"] as! Int, dismissedThrough: (e["inbox_dismissed_activity_version"] as? String).flatMap(Int64.init),
                                 unreadOverride: (e["inbox_unread_activity_version"] as? String).flatMap(Int64.init))
            }
            let activity = Int64(input["activityVersion"] as! String)!
            let command: AppDataInbox.Command = switch input["intent"] as! String {
            case "dismiss": .dismiss(observed: activity); case "restore": .restore; case "unread": .markUnread(observed: activity); default: .view(observed: activity) }
            let outcome = try AppDataInbox.plan(command, existing: existing, expectedInboxVersion: Int(input["observedInboxVersion"] as! String)!,
                                                resource: .init(type: input["resourceType"] as! String, id: input["resourceId"] as! String, scopeId: input["scopeId"] as! String, channelId: input["channelId"] as! String),
                                                mutationId: input["mutationId"] as! String)
            switch (outcome, expect["op"] as! String) {
            case (.noop, "noop"), (.conflict, "conflict"): break
            case (.write(let plan), "insert"), (.write(let plan), "update"):
                XCTAssertEqual(plan.opName, expect["op"] as? String, name)
                XCTAssertEqual(plan.family.table, expect["table"] as? String, name)
                XCTAssertEqual(plan.key, expect["key"] as? String, name)
                XCTAssertEqual(plan.mutationId, expect["mutationId"] as? String, name)
                XCTAssertEqual(plan.expectedRowVersion, expect["expectedRowVersion"] as? String, name)
                XCTAssertEqual(AppDataCodec.canonicalJSON(plan.data ?? [:]), AppDataCodec.canonicalJSON(expect["data"] as Any), name)
            default: XCTFail("\(name): got \(outcome), expected \(expect["op"] ?? "")")
            }
        }
    }

    func testTheInboxTokenNeverWrapsAndCountersStayExactInt64() throws {
        let res = AppDataInbox.Resource(type: "task", id: H.uuid(960), scopeId: Fixtures.scopeA, channelId: Fixtures.channel1)
        let full = AppDataInbox.Row(id: H.uuid(961), rowVersion: 2, viewed: 0, inboxVersion: Int(Int32.max))
        XCTAssertThrowsError(try AppDataInbox.plan(.dismiss(observed: 5), existing: full, expectedInboxVersion: Int(Int32.max), resource: res, mutationId: "m"))
        let big = AppDataInbox.Row(id: H.uuid(961), rowVersion: 2, viewed: Int64.max - 1, inboxVersion: 1)
        guard case .write(let plan) = try AppDataInbox.plan(.view(observed: Int64.max), existing: big, expectedInboxVersion: 0, resource: res, mutationId: "m") else { return XCTFail("a read at the top of the range writes") }
        XCTAssertEqual(plan.data?["viewed_activity_version"] as? String, "9223372036854775807")
        XCTAssertNil(AppDataInbox.counter("9223372036854775808"), "beyond signed 64-bit is not a counter")
        XCTAssertNil(AppDataInbox.counter("007")); XCTAssertNil(AppDataInbox.counter(1.5)); XCTAssertEqual(AppDataInbox.counter("0"), 0)
    }

    func testAnOldQueuedMarkUnreadWithoutItsRenderedActivityAsksForARefreshedActionAndInventsNothing() async throws {
        let w = try await world(storage: 2)
        try await seed(w, activity: 20)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "unread-old", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "unread": true]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winnsWrites(), 0, "the current state's activity is never substituted for the rendered one")
        let left = try await w.winnsStore.reader.writeItem(id: "unread-old")
        XCTAssertNotNil(left, "the item stops as a conflict for a refreshed action; it is not silently completed")
    }

    func testMutationIdReusedStopsTheItemAndKeepsTheStoredRequestInsteadOfRebasing() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        w.winns.inject(.status(409, "mutation_id_reused"), matching: "/rows/")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-reused", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertTrue(w.winns.rowsOf(table).isEmpty, "no blind rebase wrote anything")
        let item = try await w.winnsStore.reader.writeItem(id: "done-reused")
        XCTAssertNotNil(item?.request, "the exact request that was sent is kept")
    }

    /// An attempt keeps the profile header it was first sent under. While the workspace answers a different pair the item is HELD with its stored
    /// request, mutation id and profile untouched; once the same profile is back the exact bytes go out again and the server applies it once.
    func testAFrozenAttemptIsHeldWhileTheProfileDiffersAndResentByteForByteWhenItIsBack() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        let clock = LockedClock()
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, freshFor: 10, retryAfterBlocked: 1, now: { clock.value })
        let sender = w.sender(w.winnsStore, capabilities: caps)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-profile", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await sender.drain(w.winnsConnection)
        let first = try await state(w, "done-profile")
        XCTAssertEqual(first, .retrying, "committed, response lost")
        let stored = try await XCTUnwrapAsync(try await w.winnsStore.reader.writeItem(id: "done-profile")?.request)
        let firstBody = w.winns.recorded.last { $0.path.contains("/rows/") }?.body
        let mutations = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count

        // The workspace now answers the legacy pair only (storage 1 behind release 1): the stored attempt was decided under release 2.
        w.winns.storageVersion = 1
        clock.advance(11)
        try await w.winnsStore.writer.retryWrite(id: "done-profile", force: true)
        try await sender.drain(w.winnsConnection)
        let held = try await state(w, "done-profile")
        XCTAssertEqual(held, .retrying, "held, not failed and not dropped")
        let afterHold = try await w.winnsStore.reader.writeItem(id: "done-profile")?.request
        XCTAssertEqual(afterHold, stored, "the stored request, its mutation id and its profile are unchanged")
        XCTAssertEqual(w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count, mutations, "nothing was sent under the other profile")

        // The same profile is back: the exact stored bytes are resent and the server replays its receipt (applied once).
        w.winns.storageVersion = 2
        clock.advance(11)
        try await w.winnsStore.writer.retryWrite(id: "done-profile", force: true)
        try await sender.drain(w.winnsConnection)
        let done = try await state(w, "done-profile")
        XCTAssertNil(done)
        let resent = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }
        XCTAssertEqual(resent.count, mutations + 1)
        XCTAssertEqual(AppDataCodec.canonicalJSON(resent.last!.body as Any), AppDataCodec.canonicalJSON(firstBody as Any), "same mutation id and same body")
        XCTAssertEqual(w.winns.profileHeaders.last ?? nil, "2", "the original profile header")
        XCTAssertEqual(w.winns.rowsOf(table).first?["inbox_version"] as? Int, 1, "applied once")
    }

    /// The same read-acknowledgement path serves threads, tasks and documents (the file test covers it for files). Unread -> read -> the next Done is decided against the stored token.
    func testAfterAReadTheNextDoneOnATaskUsesTheStoredTokenAndIsWrittenNotSwallowed() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        try await delivered(w, ["expected_inbox_version": 0, "unread": true, "observed_activity_version": 20], id: "unread-a")
        XCTAssertEqual(stored(w)?["inbox_unread_activity_version"] as? String, "20")
        _ = try await w.winnsStore.writer.enqueueWrite(id: "read-a", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
            "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": 20] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(stored(w)?["inbox_version"] as? Int, 2, "the read ended the override and moved the stored token")
        let local = try await w.winnsStore.reader.viewState(workspaceId: Fixtures.workspaceId2, type: .task, id: H.task)
        XCTAssertEqual(local?.inboxVersion, 2, "the local card carries the stored token the read produced")
        XCTAssertNil(local?.inboxUnreadActivityVersion)
        // The person now acts on that card: Done is decided against token 2, so it is written (token 3), not swallowed as a stale-token conflict.
        try await delivered(w, ["expected_inbox_version": 2, "dismissed_activity_version": 20, "observed_activity_version": 20], id: "done-a")
        XCTAssertEqual(stored(w)?["inbox_dismissed_activity_version"] as? String, "20")
        XCTAssertEqual(stored(w)?["inbox_version"] as? Int, 3)
        // Concurrency guard unchanged: a card still showing the OLD token (1) is a stale decision and writes nothing.
        let writes = w.winnsWrites()
        try await delivered(w, ["expected_inbox_version": 1, "dismissed_activity_version": 25, "observed_activity_version": 25], id: "done-stale")
        XCTAssertEqual(w.winnsWrites(), writes, "a decision made against a token older than the stored one still conflicts and writes nothing")
    }

    /// A read that needs no write (the server already holds the watermark and no override) must still bring the canonical inbox state to a card whose local copy is stale.
    func testANoOpReadStillAcknowledgesTheCanonicalRowSoAStaleLocalCardCannotStayStale() async throws {
        let w = try await world(storage: 2)
        var state = ViewStateRecord(workspaceId: Fixtures.workspaceId2, resourceType: .task, resourceId: H.task, scopeId: Fixtures.scopeA, channelId: Fixtures.channel1,
                                    activityVersion: 20, viewedActivityVersion: 20, attentionActivityVersion: 20, rowVersion: 1, updatedAt: "2026-11-02T10:00:00.000Z")
        state.setInbox(1, dismissedThrough: nil, unreadOverride: 20)           // the local card still shows a marker and token 1
        _ = try await w.winnsStore.writer.upsertViewStates(workspaceId: Fixtures.workspaceId2, [state], complete: false)
        // Another device already read it: stored watermark 20, marker cleared, token 3.
        var data = H.viewData(H.task, viewed: "20"); data["inbox_version"] = 3; data["inbox_dismissed_activity_version"] = NSNull(); data["inbox_unread_activity_version"] = NSNull()
        w.winns.external(table, id: AppDataCodec.NewRowKey.resourceViewState(type: "task", resourceId: H.task), data: data)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "read-noop", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .viewMark, targetId: H.task, payload: [
            "resources": [["resource_type": "task", "resource_id": H.task, "viewed_activity_version": 20] as [String: any Sendable]] as [any Sendable]]))
        try await w.winnsSender.drain(w.winnsConnection)
        XCTAssertEqual(w.winnsWrites(), 0, "nothing needed writing")
        let local = try await w.winnsStore.reader.viewState(workspaceId: Fixtures.workspaceId2, type: .task, id: H.task)
        XCTAssertEqual(local?.inboxVersion, 3, "the canonical token replaced the stale local one")
        XCTAssertNil(local?.inboxUnreadActivityVersion, "and the stale marker is gone")
        XCTAssertTrue(local?.supportsInbox ?? false)
    }

    /// The user's storage moves 2 -> 3 (the reviewed digest) while an attempt is pending: read profile 2 stays selected, so the stored request, mutation id and header 2 are resent
    /// byte for byte and the server applies it once.
    func testAPendingAttemptCrossesStorageTwoToReviewedStorageThreeUnchanged() async throws {
        let w = try await world(storage: 2)
        try await seed(w)
        let clock = LockedClock()
        let caps = AppDataCapabilities(optIn: w.capabilities.optIn, memory: w.memory, freshFor: 10, retryAfterBlocked: 1, now: { clock.value })
        let sender = w.sender(w.winnsStore, capabilities: caps)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "done-2to3-same", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 0, "dismissed_activity_version": 20, "observed_activity_version": 20]))
        w.winns.inject(.dropResponseAfterCommit, matching: "/rows/")
        try await sender.drain(w.winnsConnection)
        let stored = try await w.winnsStore.reader.writeItem(id: "done-2to3-same")?.request
        XCTAssertNotNil(stored)
        let firstBody = w.winns.recorded.last { $0.path.contains("/rows/") }?.body
        // Storage 3 with the reviewed digest is now approved behind the same read profile 2.
        w.winns.storageVersion = 3
        clock.advance(11)
        try await w.winnsStore.writer.retryWrite(id: "done-2to3-same", force: true)
        try await sender.drain(w.winnsConnection)
        let done = try await state(w, "done-2to3-same")
        XCTAssertNil(done, "delivered, not held: the stored profile equals the selected one")
        let sent = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }
        XCTAssertEqual(AppDataCodec.canonicalJSON(sent.last!.body as Any), AppDataCodec.canonicalJSON(firstBody as Any), "same mutation id and bytes")
        XCTAssertEqual(w.winns.profileHeaders.last ?? nil, "2", "header 2 across the move")
        XCTAssertEqual(w.winns.rowsOf(table).first?["inbox_version"] as? Int, 1, "applied once")
        // A storage 3 with another digest holds the same kind of attempt instead (nothing is sent).
        w.winns.storageShaOverride = String(repeating: "e", count: 64)
        clock.advance(11)
        _ = try await w.winnsStore.writer.enqueueWrite(id: "undo-other-sha", connection: w.winnsConnection, workspace: w.winnsWorkspace, intent: WriteIntent(kind: .inboxState, targetId: H.task, payload: [
            "resource_type": "task", "resource_id": H.task, "expected_inbox_version": 1, "dismissed_activity_version": NSNull()]))
        let before = w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count
        try await sender.drain(w.winnsConnection)
        let held = try await state(w, "undo-other-sha")
        XCTAssertEqual(held, .retrying); XCTAssertEqual(w.winns.recorded.filter { $0.path.contains("/rows/") && $0.method != "GET" }.count, before)
    }
}
