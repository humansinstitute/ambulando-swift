import XCTest
@testable import AmbulandoCore

final class MessageAgentTagTests: XCTestCase {
    let agent = Mention(type: .agent, npub: "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5", label: "Profile name")

    func testPreservesMarkdownAndRoutingAndRepairsPartialMention() throws {
        let other = Mention(type: .person, npub: TestKeys.npub, label: "Person")
        let body = "**Keep** \(other.token)\n![photo](storage://photo)  "
        let row = MessageRecord(workspaceId: Fixtures.workspaceId, id: UUID().uuidString, channelId: Fixtures.channel1,
            body: body, createdAt: "", raw: try Fixtures.json(["metadata": ["mentions": [other.requestObject], "future": 42]]))
        let edit = try XCTUnwrap(MessageAgentTag.edit(row, agent: agent))
        XCTAssertEqual(edit.body, body + "\n\n" + agent.token)
        XCTAssertEqual(edit.mentions as? [[String: String]], [other.requestObject, agent.requestObject])
        let partial = MessageRecord(workspaceId: row.workspaceId, id: row.id, channelId: row.channelId, body: edit.body, createdAt: "")
        XCTAssertEqual(MessageAgentTag.edit(partial, agent: agent)?.body, edit.body, "repair routing without another token")
        let routed = MessageRecord(workspaceId: row.workspaceId, id: row.id, channelId: row.channelId, body: edit.body, createdAt: "",
            raw: try Fixtures.json(["mentions": edit.mentions]))
        XCTAssertNil(MessageAgentTag.edit(routed, agent: agent))
    }

    func testSignedTagRebasesPreservesMetadataAndRepeatedTapDoesNotEditAgain() async throws {
        let h = try await WorkHarness.make()
        let seeded = h.chat.tower.seed(channel: Fixtures.channel1, body: "Old local text")
        let id = seeded["id"] as! String
        h.chat.tower.externalEdit(id: id, body: "Concurrent text\n![photo](storage://photo)")
        h.chat.tower.lock.withLock {
            let i = h.chat.tower.messages.firstIndex { $0["id"] as? String == id }!
            h.chat.tower.messages[i]["metadata"] = ["future": "keep", "attachments": [["id": "photo"]]]
        }
        let intent = WriteIntent(kind: .messageEdit, targetId: id, payload: ["append_agent_npub": agent.npub, "append_agent_label": agent.label])
        try await h.writes.submit(intent, connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        let first = try await h.store.reader.message(workspaceId: h.workspace.id, id: id)
        let saved = try XCTUnwrap(first)
        XCTAssertEqual(saved.body, "Concurrent text\n![photo](storage://photo)\n\n" + agent.token)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: saved.raw) as? [String: Any])
        XCTAssertEqual((raw["metadata"] as? [String: Any])?["future"] as? String, "keep")
        XCTAssertNotNil((raw["metadata"] as? [String: Any])?["attachments"])
        XCTAssertEqual(raw["mentions"] as? [[String: String]], [agent.requestObject])
        XCTAssertTrue(SignatureVerifier.verify(try XCTUnwrap(h.chat.tower.revisions.first)))
        XCTAssertTrue(h.chat.tower.revisions.first!.tags.contains(["revision", "3"]))
        try await h.writes.submit(intent, connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.chat.tower.revisions.count, 1)
    }

    func testConflictRefreshesAndPermissionFailureKeepsOriginal() async throws {
        let h = try await WorkHarness.make()
        let seeded = h.chat.tower.seed(channel: Fixtures.channel1, body: "Keep original")
        let id = seeded["id"] as! String
        let intent = WriteIntent(kind: .messageEdit, targetId: id, payload: ["append_agent_npub": agent.npub, "append_agent_label": agent.label])
        h.chat.tower.inject(.status(409, "stale_row_version"))
        try await h.writes.submit(intent, connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        XCTAssertEqual(h.chat.tower.revisions.count, 1)
        let denied = h.chat.tower.seed(channel: Fixtures.channel1, body: "Must stay")
        let deniedId = denied["id"] as! String
        h.chat.tower.inject(.status(403, "message_author_required"))
        let item = try await h.writes.submit(WriteIntent(kind: .messageEdit, targetId: deniedId,
            payload: intent.payload), connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        let failure = try await h.store.reader.writeItem(id: item.id)
        XCTAssertEqual(failure?.state, .failed)
        XCTAssertEqual(h.chat.tower.messages.first { $0["id"] as? String == deniedId }?["body"] as? String, "Must stay")
    }
    func testLostResponseReconcilesWithoutSecondDispatchingEdit() async throws {
        let h = try await WorkHarness.make()
        let id = h.chat.tower.seed(channel: Fixtures.channel1, body: "Instruction")["id"] as! String
        h.chat.tower.inject(.dropResponseAfterCommit)
        try await h.writes.submit(WriteIntent(kind: .messageEdit, targetId: id,
            payload: ["append_agent_npub": agent.npub, "append_agent_label": agent.label]),
            connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        await h.drainWrites()
        XCTAssertEqual(h.chat.tower.revisions.count, 1)
        let pending = try await h.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    func testRejectsOtherAuthorsArchivedAndInheritedMessagesBeforePatch() async throws {
        for restriction in ["author", "archived", "inherited"] {
            let h = try await WorkHarness.make()
            let id = h.chat.tower.seed(channel: Fixtures.channel1, body: "Keep")["id"] as! String
            h.chat.tower.lock.withLock {
                let i = h.chat.tower.messages.firstIndex { $0["id"] as? String == id }!
                if restriction == "author" { h.chat.tower.messages[i]["sender_npub"] = agent.npub }
                if restriction == "archived" { h.chat.tower.messages[i]["archived_at"] = "2026-12-01T00:00:00Z" }
            }
            let item = try await h.writes.submit(WriteIntent(kind: .messageEdit, targetId: id,
                payload: ["append_agent_npub": agent.npub, "append_agent_label": agent.label,
                          "effective_thread_id": restriction == "inherited" ? UUID().uuidString.lowercased() : ""]),
                connection: h.connection, workspace: h.workspace)
            await h.engine.waitUntilIdle()
            let failure = try await h.store.reader.writeItem(id: item.id)
            XCTAssertEqual(failure?.state, .failed, restriction)
            XCTAssertTrue(h.chat.tower.revisions.isEmpty, restriction)
        }
    }

}
