import Foundation
import XCTest
@testable import AmbulandoCore

final class WorkspaceAdministrationTests: XCTestCase {
    func testOfflineAgentRemovalCandidates() throws {
        let agent = try removalNpub()
        let row = AdministrationRow(["actor": ["kind": "agent", "id": Fixtures.scopeA, "npub": agent]])
        XCTAssertEqual(row.removableAgentNpub(owner: TestKeys.npub, signer: TestKeys.npub), agent)
        XCTAssertNil(row.removableAgentNpub(owner: agent, signer: TestKeys.npub))
        XCTAssertNil(row.removableAgentNpub(owner: nil, signer: agent))
        for kind in ["human", "unknown"] {
            XCTAssertNil(AdministrationRow(["kind": kind, "id": Fixtures.scopeA, "npub": agent])
                .removableAgentNpub(owner: nil, signer: TestKeys.npub))
        }
    }

    private func removalNpub() throws -> String {
        try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "2", count: 64)))
    }

    func testRemovalProtectionAndIdentityMismatchNeverMutate() async throws {
        let h = try await ChatHarness.make()
        let other = try removalNpub()
        let transport = StubTransport { request in
            XCTAssertTrue(request.url!.path.hasSuffix("/access"))
            return (200, ["can_administer": true, "actor": ["id": Fixtures.scopeA, "npub": TestKeys.npub]])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        do { _ = try await manager.previewMemberRemoval(h.connection, h.workspace, actor: Fixtures.scopeA, npub: h.connection.signerNpub); XCTFail("self") } catch {}
        XCTAssertTrue(transport.recorded.isEmpty)
        var owned = try JSONSerialization.jsonObject(with: h.workspace.raw) as! [String: Any]
        var identity = owned["identity"] as! [String: Any]
        identity["workspace_owner_npub"] = other; owned["identity"] = identity
        let protected = try WorkspaceRecord(raw: Fixtures.json(owned))
        do { _ = try await manager.previewMemberRemoval(h.connection, protected, actor: Fixtures.scopeA, npub: other); XCTFail("owner") } catch {}
        XCTAssertTrue(transport.recorded.isEmpty)
        do { _ = try await manager.previewMemberRemoval(h.connection, h.workspace, actor: Fixtures.scopeA, npub: other); XCTFail("mismatch") } catch {}
        XCTAssertEqual(transport.recorded.filter { !$0.url!.path.hasSuffix("/sync-encryption") }.count, 1)
    }

    func testRemovalAccessDenialBlockedPreviewAndMutationFailureKeepMembership() async throws {
        for failure in ["access", "blocked", "write", "offline", "unconfirmed", "wrong-identity"] {
            let h = try await ChatHarness.make()
            let npub = try removalNpub()
            let actor: [String: String] = ["id": Fixtures.scopeA, "npub": npub]
            let transport = StubTransport { request in
                if request.url!.path.hasSuffix("/sync-encryption") { return (200, ["enabled": false]) }
                if request.url!.path.hasSuffix("/access") { return (200, ["actor": actor, "can_administer": failure != "access"]) }
                if request.url!.path.hasSuffix("/removal-preview") {
                    var preview: [String: Any] = ["actor": actor, "confirmation_token": "token"]
                    if failure == "blocked" { preview["blocked_reason"] = "cannot_remove_owner" }
                    return (200, ["preview": preview])
                }
                if failure == "offline" { throw URLError(.notConnectedToInternet) }
                if failure == "unconfirmed" { return (200, ["removed": false, "actor": actor]) }
                if failure == "wrong-identity" { return (200, ["removed": true, "actor": ["id": Fixtures.scopeB, "npub": npub]]) }
                return (403, ["code": "permission_denied"])
            }
            let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
            do {
                let preview = try await manager.previewMemberRemoval(h.connection, h.workspace, actor: Fixtures.scopeA, npub: npub)
                try await manager.removeMember(preview, confirmNpub: npub)
                XCTFail("must refuse")
            } catch {}
            let removed = try await h.store.reader.removedMemberNpubs(workspace: h.workspace.id)
            XCTAssertTrue(removed.isEmpty)
            XCTAssertEqual(transport.recorded.filter { !$0.url!.path.hasSuffix("/sync-encryption") }.count, failure == "access" ? 1 : failure == "blocked" ? 2 : 3)
        }
    }

    func testAcknowledgedRemovalSurvivesStaleHydrationAndPreservesHistoricalIdentity() async throws {
        let h = try await ChatHarness.make()
        let npub = try removalNpub()
        let member = MemberRecord(workspaceId: h.workspace.id, actorId: Fixtures.scopeA, npub: npub, kind: "agent", displayName: "Historical name")
        try await h.store.writer.replaceMembers(workspaceId: h.workspace.id, [member])
        let oldRead = try await h.store.reader.memberDirectoryRead(workspace: h.workspace.id)
        let history = h.tower.seed(channel: Fixtures.channel1, body: "@[Historical name](mention:agent:\(npub))", sender: npub)
        let message = try MessageRecord(raw: Fixtures.json(history))
        try await h.store.writer.upsertMessages([message])
        let actor: [String: String] = ["id": Fixtures.scopeA, "npub": npub]
        let transport = StubTransport { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
            if request.url!.path.hasSuffix("/sync-encryption") { return (200, ["enabled": false]) }
            if request.url!.path.hasSuffix("/access") { return (200, ["actor": actor, "can_administer": true]) }
            if request.url!.path.hasSuffix("/removal-preview") { return (200, ["preview": ["actor": actor, "confirmation_token": "exact-token", "direct_grants": [["id": Fixtures.scopeA, "permission": "channel.read"]], "groups": [["id": Fixtures.scopeB, "name": "Editors"]], "subscriptions": [["manager_actor_id": Fixtures.scopeA]], "agent_manager": true, "consequences": ["Historical content is preserved"]]]) }
            XCTAssertTrue(request.url!.path.hasSuffix("/remove")); XCTAssertEqual(request.httpMethod, "POST")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody, request.url!.path)) as! [String: String]
            XCTAssertEqual(body, ["confirmation_token": "exact-token", "confirm_npub": npub])
            return (200, ["removed": true, "actor": actor])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        let preview = try await manager.previewMemberRemoval(h.connection, h.workspace, actor: Fixtures.scopeA, npub: npub)
        XCTAssertEqual(preview.directGrants.count, 1); XCTAssertEqual(preview.groups.first?.title, "Editors")
        XCTAssertEqual(preview.subscriptionCount, 1); XCTAssertTrue(preview.agentManager)
        XCTAssertEqual(preview.consequences, ["Historical content is preserved"])
        do { try await manager.removeMember(preview, confirmNpub: npub + " "); XCTFail("exact confirmation") } catch {}
        XCTAssertEqual(transport.recorded.filter { !$0.url!.path.hasSuffix("/sync-encryption") }.count, 2)
        try await manager.removeMember(preview, confirmNpub: npub)
        // A refresh started before the removal may still return the old member.
        try await h.store.writer.replaceMembers(workspaceId: h.workspace.id, [member], read: oldRead)
        let choices = try await h.store.reader.directoryMembers(workspaceId: h.workspace.id)
        XCTAssertTrue(choices.isEmpty)
        let people = try await h.store.reader.people(workspaceId: h.workspace.id)
        XCTAssertEqual(people.name(npub), "Historical name")
        XCTAssertNil(people.assignmentNames[npub])
        XCTAssertFalse(people.memberNpubs.contains(npub)); XCTAssertFalse(people.isAgent(npub))
        let kept = try await h.store.reader.members(workspaceId: h.workspace.id, includingRemoved: true)
        XCTAssertEqual(kept.count, 1)
        let other = try await h.store.reader.removedMemberNpubs(workspace: Fixtures.scopeB)
        XCTAssertTrue(other.isEmpty)
        do { _ = try await manager.createDirectMessage(h.connection, h.workspace, scopeId: Fixtures.scopeA, participantNpub: npub); XCTFail("removed DM") } catch {}
        XCTAssertEqual(transport.recorded.filter { !$0.url!.path.hasSuffix("/sync-encryption") }.count, 3)
        let reopened = try LocalStore(directory: URL(fileURLWithPath: h.store.path).deletingLastPathComponent())
        let durable = try await reopened.reader.removedMemberNpubs(workspace: h.workspace.id)
        XCTAssertTrue(durable.contains(npub))
        let preserved = try await reopened.reader.message(workspaceId: h.workspace.id, id: message.id)
        XCTAssertEqual(preserved?.raw, message.raw)
        let recent = try await reopened.reader.recentMentions(workspaceId: h.workspace.id, senderNpub: npub)
        XCTAssertTrue(recent.isEmpty)
        // A failed follow-up read never reverses the acknowledged, locally saved removal.
        let offline = ScopeChannelManager(store: h.store, identity: h.identity, transport: StubTransport { _ in throw URLError(.notConnectedToInternet) })
        do { try await offline.refreshAdministration(h.connection, h.workspace, list: .members); XCTFail("offline") } catch {}
        let stillRemoved = try await h.store.reader.directoryMembers(workspaceId: h.workspace.id)
        XCTAssertTrue(stillRemoved.isEmpty)
        let newRead = try await h.store.reader.memberDirectoryRead(workspace: h.workspace.id)
        // An authoritative read started after removal can recover a genuine enrolment on another device.
        try await h.store.writer.replaceMembers(workspaceId: h.workspace.id, [member], read: newRead)
        let enrolled = try await h.store.reader.directoryMembers(workspaceId: h.workspace.id)
        XCTAssertEqual(enrolled.map(\.npub), [npub])
        // A second removal has a new revision: even a read started after the first removal is now stale.
        try await h.store.writer.confirmMemberRemoval(workspace: h.workspace.id, npub: npub)
        try await h.store.writer.replaceMembers(workspaceId: h.workspace.id, [member], read: newRead)
        let removedAgain = try await h.store.reader.directoryMembers(workspaceId: h.workspace.id)
        XCTAssertTrue(removedAgain.isEmpty)
    }

    func testRealWriteShapesAndNarrowGrantBodies() throws {
        func body(_ command: AdministrationCommand, method: String, path: String) throws -> [String: Any] {
            let request = try command.request()
            XCTAssertEqual(request.0, method); XCTAssertEqual(request.1, path)
            return try request.2.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] } ?? [:]
        }
        let member = try body(.addMember(npub: TestKeys.npub, kind: "human"), method: "POST", path: "/members")
        XCTAssertEqual(member["member_npub"] as? String, TestKeys.npub); XCTAssertEqual(member["role"] as? String, "member")
        let group = try body(.createGroup(name: " Operations "), method: "POST", path: "/groups")
        XCTAssertEqual(group["name"] as? String, "Operations"); XCTAssertEqual(group["kind"] as? String, "custom")
        let add = try body(.groupMember(group: Fixtures.scopeA, npub: TestKeys.npub), method: "POST", path: "/groups/\(Fixtures.scopeA)/members")
        XCTAssertEqual(Set(add.keys), ["member_npub"])
        _ = try body(.removeGroupMember(group: Fixtures.scopeA, actor: Fixtures.scopeB), method: "DELETE", path: "/groups/\(Fixtures.scopeA)/members/\(Fixtures.scopeB)")
        let child = try body(.childGroup(parent: Fixtures.scopeA, child: Fixtures.scopeB, remove: false), method: "POST", path: "/groups/\(Fixtures.scopeA)/child-groups")
        XCTAssertEqual(child["child_group_id"] as? String, Fixtures.scopeB)
        let grant = try body(.channelGrant(channel: Fixtures.channel1, principalType: "group", principal: Fixtures.scopeA, access: "contribute", update: false), method: "POST", path: "/channels/\(Fixtures.channel1)/grants")
        XCTAssertEqual(grant["access_level"] as? String, "contribute"); XCTAssertEqual(grant["principal_type"] as? String, "group")
        XCTAssertNil(grant["permissions"])
        let update = try body(.channelGrant(channel: Fixtures.channel1, principalType: "actor", principal: Fixtures.scopeB, access: "view", update: true), method: "PUT", path: "/channels/\(Fixtures.channel1)/grants/actor/\(Fixtures.scopeB)")
        XCTAssertEqual(Set(update.keys), ["access_level"])
        let delegation = try body(.delegation(actor: Fixtures.scopeA, expires: "2099-01-01T00:00:00Z", app: "approved-app", scope: Fixtures.scopeA, channel: Fixtures.channel1), method: "POST", path: "/wapp-delegations")
        let filters = try XCTUnwrap(delegation["filters"] as? [String: Any])
        XCTAssertEqual(filters["app_ids"] as? [String], ["approved-app"])
        XCTAssertEqual(filters["channel_ids"] as? [String], [Fixtures.channel1])
        XCTAssertEqual(filters["capabilities"] as? [String], ["activity.publish"])
        _ = try body(.revokeDelegation(id: Fixtures.scopeA), method: "POST", path: "/wapp-delegations/\(Fixtures.scopeA)/revoke")
        _ = try body(.installation(id: Fixtures.scopeA, revoke: false), method: "POST", path: "/wapp-installations/\(Fixtures.scopeA)/reconcile")
        _ = try body(.installation(id: Fixtures.scopeA, revoke: true), method: "POST", path: "/wapp-installations/\(Fixtures.scopeA)/revoke")
    }

    func testLostAuthorityNeverSendsTheMutation() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "GET"); XCTAssertTrue(request.url!.path.hasSuffix("/me"))
            return (200, ["membership": ["role": "member"], "permissions": ["workspace.read"]])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        do { try await manager.administer(h.connection, h.workspace, command: .createGroup(name: "Draft retained")); XCTFail("must refuse") }
        catch ManagementError.forbidden {} catch { XCTFail("\(error)") }
    }

    func testServerDenialAfterFreshAuthorityIsPreservedAndNotRetried() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            if request.httpMethod == "GET" { return (200, ["membership": ["role": "admin"]]) }
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual(body["name"] as? String, "Only once")
            return (403, ["code": "permission_denied"])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        do { try await manager.administer(h.connection, h.workspace, command: .createGroup(name: "Only once")); XCTFail("must refuse") }
        catch ManagementError.forbidden {} catch { XCTFail("\(error)") }
        XCTAssertEqual(transport.recorded.count, 2)
    }

    func testPersistedDirectoriesAreIsolatedAndRemainOnOfflineFailure() async throws {
        let h = try await ChatHarness.make()
        let online = StubTransport { _ in (200, ["groups": [["group_id": Fixtures.scopeA, "name": "Ops", "members": [["actor_id": Fixtures.scopeB, "display_name": "Ana"]]]], "next_cursor": NSNull()]) }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: online)
        try await manager.refreshAdministration(h.connection, h.workspace, list: .groups)
        let rows = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertEqual(rows.first?.title, "Ops"); XCTAssertEqual(rows.first?.children.first?.title, "Ana")
        let other = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: Fixtures.scopeB, list: .groups)
        XCTAssertTrue(other.isEmpty)
        let failing = ScopeChannelManager(store: h.store, identity: h.identity, transport: StubTransport { _ in throw URLError(.notConnectedToInternet) })
        do { try await failing.refreshAdministration(h.connection, h.workspace, list: .groups); XCTFail("must fail") } catch {}
        let kept = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertEqual(kept, rows)
        // Draft identity includes the connection/workspace/action, and survives reopening the SQLite store.
        let key = "admin.draft.v1:\(h.connection.id):\(h.workspace.id):group"
        try await h.store.writer.setState(key, "{\"name\":\"Unsent group\"}")
        let saved = try await h.store.reader.state(key)
        XCTAssertEqual(saved, "{\"name\":\"Unsent group\"}")
    }

    func testInvalidTargetsAndBroadGrantsFailBeforeNetwork() throws {
        XCTAssertThrowsError(try AdministrationCommand.channelGrant(channel: Fixtures.channel1, principalType: "workspace", principal: Fixtures.scopeA, access: "manage", update: false).request())
        XCTAssertThrowsError(try AdministrationCommand.delegation(actor: Fixtures.scopeA, expires: "2000-01-01T00:00:00Z", app: "", scope: Fixtures.scopeA, channel: Fixtures.channel1).request())
        XCTAssertThrowsError(try AdministrationCommand.groupMember(group: "../other", npub: TestKeys.npub).request())
    }
}

extension WorkspaceAdministrationTests {
    func testNestedActorProjectionAndStableMalformedIdentity() throws {
        let actor = AdministrationRow(["actor": ["actor_id": Fixtures.scopeA, "display_name": "Ana", "npub": TestKeys.npub], "membership": ["role": "member"]])
        XCTAssertEqual(actor.id, Fixtures.scopeA); XCTAssertEqual(actor.title, "Ana"); XCTAssertTrue(actor.detail.contains("member"))
        let first = AdministrationRow(["name": "Missing id"]), second = AdministrationRow(["name": "Missing id"])
        XCTAssertEqual(first.id, second.id); XCTAssertTrue(first.id.hasPrefix("unavailable:"))
    }

    func testDirectoryPaginationAndCrossWorkspaceRows() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if query.contains(where: { $0.name == "cursor" && $0.value == "second" }) {
                return (200, ["groups": [["group_id": Fixtures.scopeB, "name": "Second"]], "next_cursor": NSNull()])
            }
            return (200, ["groups": [["group_id": Fixtures.scopeA, "name": "First"]], "next_cursor": "second"])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.refreshAdministration(h.connection, h.workspace, list: .groups)
        let rows = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertEqual(rows.map(\.title), ["First", "Second"]); XCTAssertEqual(transport.recorded.count, 2)
        transport.setHandler { _ in (200, ["groups": [["group_id": Fixtures.scopeA, "workspace_id": Fixtures.workspaceId2]], "next_cursor": NSNull()]) }
        do { try await manager.refreshAdministration(h.connection, h.workspace, list: .groups); XCTFail("must reject cross-workspace rows") } catch {}
        let kept = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertEqual(kept, rows)
    }

    func testGroupMemberAndNestedGroupFlowThroughActualSignedTransport() async throws {
        let h = try await ChatHarness.make()
        let sample = SampleAdministrationTower(workspace: h.workspace.id)
        sample.seedMembers([["actor_id": Fixtures.scopeA, "npub": TestKeys.npub, "display_name": "Ana"]])
        let transport = StubTransport { request in
            let event = try decodeAuthorization(request)
            XCTAssertEqual(event.kind, 27235)
            XCTAssertTrue(event.tags.contains(["u", request.url!.absoluteString]))
            XCTAssertTrue(event.tags.contains(["method", request.httpMethod!]))
            if let body = request.httpBody { XCTAssertTrue(event.tags.contains(["payload", SHA256Hex.of(body)])) }
            return try sample.handle(request) ?? (404, ["code": "not_found"])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.administer(h.connection, h.workspace, command: .createGroup(name: "Parent"))
        try await manager.administer(h.connection, h.workspace, command: .createGroup(name: "Child"))
        try await manager.refreshAdministration(h.connection, h.workspace, list: .groups)
        var groups = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        let parent = try XCTUnwrap(groups.first { $0.title == "Parent" }), child = try XCTUnwrap(groups.first { $0.title == "Child" })
        try await manager.administer(h.connection, h.workspace, command: .groupMember(group: parent.id, npub: TestKeys.npub))
        try await manager.administer(h.connection, h.workspace, command: .childGroup(parent: parent.id, child: child.id, remove: false))
        try await manager.refreshAdministration(h.connection, h.workspace, list: .groups)
        groups = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertEqual(groups.first { $0.id == parent.id }?.children.first?.id, Fixtures.scopeA)
        XCTAssertEqual(groups.first { $0.id == parent.id }?.childGroupIds, [child.id])
        try await manager.administer(h.connection, h.workspace, command: .removeGroupMember(group: parent.id, actor: Fixtures.scopeA))
        try await manager.administer(h.connection, h.workspace, command: .childGroup(parent: parent.id, child: child.id, remove: true))
        try await manager.refreshAdministration(h.connection, h.workspace, list: .groups)
        let final = try await h.store.reader.administrationRows(connection: h.connection.id, workspace: h.workspace.id, list: .groups)
        XCTAssertTrue(final.first { $0.id == parent.id }?.children.isEmpty == true)
        XCTAssertTrue(final.first { $0.id == parent.id }?.childGroupIds.isEmpty == true)
    }

    func testScopeAccessRejectsStaleRevisionWithoutLeaseOrWrite() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, ["revision": 5, "can_manage": true, "grants": []])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        do {
            try await manager.saveScopeAccess(h.connection, h.workspace, scope: Fixtures.scopeA, principalType: "actor", principal: Fixtures.scopeB, role: "context_editor", revoke: false, expectedRevision: 4)
            XCTFail("must preserve concurrent change")
        } catch ManagementError.conflict {} catch { XCTFail("\(error)") }
        XCTAssertEqual(transport.recorded.count, 1)
    }

    func testScopeGrantUsesExactLeaseRevisionAndReleasesIt() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            let path = request.url!.path
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            if path.hasSuffix("/edit-leases/acquire") {
                XCTAssertEqual(body["entity_type"] as? String, "scope"); XCTAssertEqual(body["entity_id"] as? String, Fixtures.scopeA)
                return (200, ["lease": ["id": Fixtures.scopeB, "entity_id": Fixtures.scopeA, "lease_token": "scope-token", "expires_at": "2099-01-01T00:00:00Z"]])
            }
            if path.hasSuffix("/release") { XCTAssertEqual(body["lease_token"] as? String, "scope-token"); return (200, [:]) }
            if request.httpMethod == "PUT" {
                XCTAssertEqual(body["expected_revision"] as? Int, 3)
                XCTAssertEqual(body["lease_token"] as? String, "scope-token")
                XCTAssertEqual(body["role"] as? String, "context_editor")
                return (200, ["revision": 4, "can_manage": true, "grants": [["principal_type": "actor", "principal_id": Fixtures.scopeB, "role": "context_editor"]]])
            }
            return (200, ["revision": 3, "can_manage": true, "grants": []])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.saveScopeAccess(h.connection, h.workspace, scope: Fixtures.scopeA, principalType: "actor", principal: Fixtures.scopeB, role: "context_editor", revoke: false, expectedRevision: 3)
        XCTAssertEqual(transport.recorded.map { $0.httpMethod! }, ["GET", "POST", "PUT", "POST"])
        let saved = try await h.store.reader.scopeAdministrationAccess(connection: h.connection.id, workspace: h.workspace.id, scope: Fixtures.scopeA)
        XCTAssertEqual(saved?.revision, 4)
    }

    func testProfileAcknowledgementUpdatesOnlyItsPersistedWorkspace() async throws {
        let h = try await ChatHarness.make()
        try await h.store.writer.replaceWorkspaces(connectionId: h.connection.id, [h.workspace, try WorkspaceRecord(raw: Fixtures.json(Fixtures.workspace(Fixtures.workspaceId2, label: "Other")))])
        let transport = StubTransport { request in
            if request.httpMethod == "GET" { return (200, ["membership": ["role": "admin"]]) }
            return (200, ["name": "Confirmed name", "description": "New description", "avatar_url": "https://images.example.com/avatar.png"])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.administer(h.connection, h.workspace, command: .profile(name: "Requested", description: "New description", avatarURL: "https://images.example.com/avatar.png"))
        let rows = try await h.store.reader.workspaces(connectionId: h.connection.id)
        XCTAssertEqual(rows.first { $0.id == h.workspace.id }?.label, "Confirmed name")
        XCTAssertEqual(rows.first { $0.id == Fixtures.workspaceId2 }?.label, "Other")
    }

    func testCanvasFeatureFlagDefaultsOffAndPersistsThroughWorkspaceMetadata() async throws {
        let h = try await ChatHarness.make()
        XCTAssertFalse(h.workspace.isFeatureEnabled(WorkspaceFeature.canvas))
        let metadata = try XCTUnwrap(h.workspace.metadata(setting: WorkspaceFeature.canvas, enabled: true))
        let transport = StubTransport { request in
            if request.httpMethod == "GET" { return (200, ["membership": ["role": "admin"]]) }
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual((body["metadata"] as? [String: Any])?["feature_flags"] as? [String: Bool], ["canvas": true])
            return (200, ["name": "Requested", "metadata": body["metadata"]!])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.administer(h.connection, h.workspace, command: .profile(name: "Requested", description: "", avatarURL: "", metadata: metadata))
        let saved = try await h.store.reader.workspaces(connectionId: h.connection.id).first { $0.id == h.workspace.id }
        XCTAssertEqual(saved?.isFeatureEnabled(WorkspaceFeature.canvas), true)
        let off = try XCTUnwrap(saved?.metadata(setting: WorkspaceFeature.canvas, enabled: false))
        let record = try WorkspaceRecord(raw: JSONSerialization.data(withJSONObject: ["identity": ["workspace_id": h.workspace.id, "app_npub": h.workspace.appNpub], "metadata": try JSONSerialization.jsonObject(with: off)]))
        XCTAssertFalse(record.isFeatureEnabled(WorkspaceFeature.canvas))
    }

    func testExactGrantAuthorityDoesNotTreatChannelManageAsGrantManage() {
        let membership = WorkspaceMembership(role: "member", permissions: ["channel.manage"], actorId: Fixtures.scopeA)
        let row = AdministrationRow(["principal_type": "actor", "principal_id": Fixtures.scopeA, "permissions": ["channel.grants.manage"]])
        XCTAssertTrue(AdministrationAuthority.canManageChannelGrants(membership: membership, grants: [row], groups: [], npub: TestKeys.npub))
        let other = AdministrationRow(["principal_type": "actor", "principal_id": Fixtures.scopeB, "permissions": ["channel.grants.manage"]])
        XCTAssertFalse(AdministrationAuthority.canManageChannelGrants(membership: membership, grants: [other], groups: [], npub: TestKeys.npub))
        XCTAssertFalse(AdministrationAuthority.canManageChannelGrants(membership: membership, grants: [], groups: [], npub: TestKeys.npub))
    }

    func testAutopilotExactPathsAndNoAppHeaderOrOriginSubstitution() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            XCTAssertEqual(request.url?.host, "autopilot.example.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "x-flightdeck-pg-app-npub"))
            let event = try decodeAuthorization(request)
            XCTAssertTrue(event.tags.contains(["u", request.url!.absoluteString]))
            if request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                XCTAssertEqual(body["workspace_id"] as? String, Fixtures.workspaceId)
                XCTAssertEqual(body["intent_id"] as? String, Fixtures.scopeA)
                return (200, ["status": "completed"])
            }
            return (200, ["apps": [["app_id": "sample-app", "app_version": "1", "title": "Sample app", "launch_url": "https://app.example.com", "autopilot_origin": "https://autopilot.example.com", "autopilot_npub": TestKeys.npub, "view_origin": "https://app.example.com"]]])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        let catalog = try await manager.activationCatalog(h.connection, origin: "https://autopilot.example.com")
        XCTAssertEqual(catalog.first?.id, "sample-app")
        try await manager.processActivationIntent(h.connection, h.workspace, origin: "https://autopilot.example.com", intent: Fixtures.scopeA)
        XCTAssertThrowsError(try TowerOrigin("https://autopilot.example.com").url(path: "/api/wapps/arbitrary-operation"))
        do {
            _ = try await manager.createActivationIntent(h.connection, h.workspace, app: XCTUnwrap(catalog.first), origin: "https://other.example.com", scope: Fixtures.scopeA, channel: Fixtures.channel1, installation: Fixtures.scopeB, requestId: Fixtures.scopeB, delegation: nil)
            XCTFail("must not substitute origin")
        } catch ManagementError.invalid {} catch { XCTFail("\(error)") }
        XCTAssertEqual(transport.recorded.count, 2)
    }
}

extension WorkspaceAdministrationTests {
    func testUnrelatedChannelManagerUnionDoesNotAuthorizeSelectedChannel() {
        let membership = WorkspaceMembership(role: "member", permissions: ["channel.grants.manage", "channel.manage"], actorId: Fixtures.scopeA)
        let unrelated = AdministrationRow(["principal_type": "person", "principal_id": Fixtures.scopeB, "permissions": ["channel.grants.manage"]])
        XCTAssertFalse(AdministrationAuthority.canManageChannelGrants(membership: membership, grants: [unrelated], groups: [], npub: TestKeys.npub))
    }

    func testTowerPersonGrantRetainsRecipientAndSupportsExistingGrantEditing() throws {
        let row = AdministrationRow(["id": Fixtures.channel1, "principal_type": "person", "stored_principal_type": "actor",
            "principal_id": Fixtures.scopeA, "access_level": "contribute", "permissions": ["channel.read", "channel.write"],
            "principal": ["actor_id": Fixtures.scopeA, "npub": TestKeys.npub, "display_name": "Creator", "kind": "human"]])
        XCTAssertEqual(row.title, "Creator")
        XCTAssertEqual(row.fields["principal_type"], "actor")
        XCTAssertEqual(row.fields["npub"], TestKeys.npub)
        let command = AdministrationCommand.channelGrant(channel: Fixtures.channel1, principalType: row.fields["principal_type"]!, principal: row.fields["principal_id"]!, access: "manage", update: true)
        XCTAssertEqual(try command.request().1, "/channels/\(Fixtures.channel1)/grants/actor/\(Fixtures.scopeA)")
        let revoke = AdministrationCommand.revokeChannelGrant(channel: Fixtures.channel1, principalType: row.fields["principal_type"]!, principal: row.fields["principal_id"]!)
        XCTAssertEqual(try revoke.request().0, "DELETE")
    }

    func testDirectChannelManagerDoesNotNeedAdminOnlyGroupsEndpoint() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            if request.url!.path.hasSuffix("/me") { return (200, ["actor": ["actor_id": Fixtures.scopeA], "membership": ["role": "member"], "permissions": ["workspace.read"]]) }
            if request.httpMethod == "GET" {
                XCTAssertTrue(request.url!.path.hasSuffix("/grants"))
                return (200, ["grants": [["principal_type": "person", "principal_id": Fixtures.scopeA, "permissions": ["channel.grants.manage"]]]])
            }
            XCTAssertEqual(request.httpMethod, "PUT")
            return (200, [:])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        try await manager.administer(h.connection, h.workspace, command: .channelGrant(channel: Fixtures.channel1, principalType: "actor", principal: Fixtures.scopeB, access: "view", update: true))
        XCTAssertEqual(transport.recorded.count, 3)
        XCTAssertFalse(transport.recorded.contains { $0.url!.path.hasSuffix("/groups") })
    }

    func testInitialChannelAccessValidationAndCreatorOnlyDefault() throws {
        XCTAssertTrue(try InitialChannelGrant.payloads([]).isEmpty)
        let grant = InitialChannelGrant(principalType: "person", principalId: Fixtures.scopeA, access: "contribute")
        let payload = try InitialChannelGrant.payloads([grant])
        XCTAssertEqual(payload.first?["principal_type"] as? String, "actor")
        XCTAssertEqual(payload.first?["access_level"] as? String, "contribute")
        XCTAssertThrowsError(try InitialChannelGrant.payloads([grant, grant]))
        XCTAssertThrowsError(try InitialChannelGrant.payloads([.init(principalType: "workspace", principalId: Fixtures.scopeA)]))
        XCTAssertThrowsError(try InitialChannelGrant.payloads([.init(principalType: "actor", principalId: "../other")]))
        XCTAssertThrowsError(try InitialChannelGrant.payloads([.init(principalType: "actor", principalId: Fixtures.scopeA, access: "owner")]))
    }

    func testCreationSendsAccessWithChannelInOneSignedRequest() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.path.hasSuffix("/scopes/\(Fixtures.scopeA)/channels"))
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let grants = try XCTUnwrap(body["grants"] as? [[String: String]])
            XCTAssertEqual(grants, [["principal_type": "group", "principal_id": Fixtures.scopeB, "access_level": "view"]])
            let event = try decodeAuthorization(request)
            XCTAssertTrue(event.tags.contains(["payload", SHA256Hex.of(request.httpBody!)]))
            return (200, ["channel": Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, name: "Private research")])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        _ = try await manager.createChannel(h.connection, h.workspace, scopeId: Fixtures.scopeA, name: "Private research", description: nil, contextPrompt: nil,
            grants: [.init(principalType: "group", principalId: Fixtures.scopeB)])
        XCTAssertEqual(transport.recorded.count, 1, "No follow-up grant writes or partial sharing window")
    }
}

extension WorkspaceAdministrationTests {
    func testInitialPersonGrantCannotReplaceCreatorsRecoveryBundle() async throws {
        let h = try await ChatHarness.make()
        let transport = StubTransport { request in
            if request.httpMethod == "GET" { return (200, ["actor": ["actor_id": Fixtures.scopeA], "membership": ["role": "member"]]) }
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual(body["grants"] as? [[String: String]], [["principal_type": "actor", "principal_id": Fixtures.scopeB, "access_level": "contribute"]])
            return (200, ["channel": Fixtures.channel(Fixtures.channel1, scope: Fixtures.scopeA, name: "Research")])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        _ = try await manager.createChannel(h.connection, h.workspace, scopeId: Fixtures.scopeA, name: "Research", description: nil, contextPrompt: nil, grants: [
            .init(principalType: "actor", principalId: Fixtures.scopeA, access: "view"),
            .init(principalType: "actor", principalId: Fixtures.scopeB, access: "contribute"),
        ])
        XCTAssertEqual(transport.recorded.map { $0.httpMethod! }, ["GET", "POST"])
    }
}

#if os(macOS)
extension WorkspaceAdministrationTests {
    func testMacCoverageKeepsOnlyAllowedPermissionsOnInspectedChannels() async throws {
        let h = try await ChatHarness.make()
        let actor = Fixtures.scopeA, npub = try removalNpub(), workspace = h.workspace.id
        let transport = StubTransport { request in
            guard request.httpMethod == "GET", request.url!.path.hasSuffix("/members/" + actor + "/access") else {
                return (403, [:])
            }
            let channels: [[String: Any]] = [
                ["id": Fixtures.channel1, "permissions": [["permission": "channel.read", "allowed": true],
                                                         ["permission": "channel.manage", "allowed": false]]],
                ["id": Fixtures.channel2, "name": "Hidden", "permissions": [["permission": "channel.write", "allowed": true]]]
            ]
            return (200, ["actor": ["id": actor, "npub": npub],
                          "membership": ["workspace_id": workspace, "actor_id": actor],
                          "coverage": ["channels": channels]])
        }
        let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
        let result = try await manager.inspectedMemberPermissions(h.connection, h.workspace, actor: actor, npub: npub, channels: [Fixtures.channel1])
        XCTAssertEqual(result, [Fixtures.channel1: ["channel.read"]])
        do {
            _ = try await manager.inspectedMemberPermissions(h.connection, h.workspace, actor: actor, npub: "wrong", channels: [Fixtures.channel1])
            XCTFail("Unexpected actor must be rejected")
        } catch {}
    }

    func testMacMalformedOrCrossChannelGrantReadNeverVerifiesRemoval() async throws {
        let h = try await ChatHarness.make()
        for missing in [true, false] {
            let transport = StubTransport { _ in (200, missing ? [:] : ["grants": [["channel_id": Fixtures.channel2]]]) }
            let manager = ScopeChannelManager(store: h.store, identity: h.identity, transport: transport)
            do {
                _ = try await manager.channelGrants(h.connection, h.workspace, channel: Fixtures.channel1)
                XCTFail("An invalid response cannot verify absence")
            } catch {}
        }
    }
}
#endif
