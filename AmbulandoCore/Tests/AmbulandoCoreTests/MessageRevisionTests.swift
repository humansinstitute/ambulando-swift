import XCTest
@testable import AmbulandoCore

/// Isolated native composer serialization and signed transport, with no real messages or bot execution.
final class MessageRevisionTests: XCTestCase {
    let bot = Mention(type: .agent, npub: "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5", label: "Rick")

    func testPickerCompletionPreservesCanonicalFormattingSuffixAndExactIdentity() throws {
        let original = "**Instruction**\n@ric\n![image](storage://image)\n> keep this"
        let caret = ("**Instruction**\n@ric" as NSString).length
        let picked = try XCTUnwrap(CommentMentions.complete(original, selection: NSRange(location: caret, length: 0), with: bot))
        let revision = MessageRevisionDraft(body: picked)
        XCTAssertEqual(revision.body, "**Instruction**\n\(bot.token) \n![image](storage://image)\n> keep this")
        XCTAssertEqual(revision.mentions, [bot])
        // Repeated canonical tags and record references keep their exact body bytes.
        let body = "\(bot.token)\n\(bot.token) @[Doc](mention:document:doc-id)"
        XCTAssertEqual(MessageRevisionDraft(body: body).body, body)
        XCTAssertEqual(MessageRevisionDraft(body: body).mentions, [bot])
        XCTAssertTrue(MessageRevisionDraft(body: body.replacingOccurrences(of: bot.token, with: "@Rick")).mentions.isEmpty)
        XCTAssertEqual(MessageRevisionDraft(body: "ordinary edit \(bot.token)").mentions, [bot])
    }

    func testRevisionAddsAndRemovesSameLabelIdentitiesWithoutFlatteningOtherContent() throws {
        let person = Mention(type: .person, npub: TestKeys.npub, label: "Rick")
        let suffix = "  after\n@[Plan](mention:document:doc-id)\n![photo](storage://image)\n[file](storage://file) **keep**"
        let original = "🧭 \(bot.token) @ric" + suffix
        let caret = ("🧭 \(bot.token) @ric" as NSString).length
        let selection = NSRange(location: caret, length: 0)
        let next = try XCTUnwrap(CommentMentions.complete(original, selection: selection, with: person))
        XCTAssertEqual(next, "🧭 \(bot.token) \(person.token) " + suffix)
        let moved = ComposerText.remap(selection, from: original, to: next)
        XCTAssertEqual(moved.location, ("🧭 \(bot.token) \(person.token) " as NSString).length)
        XCTAssertNil(CommentMentions.query(in: next, selection: moved))
        XCTAssertEqual(MessageRevisionDraft(body: next).mentions, [bot, person])
        let removed = next.replacingOccurrences(of: bot.token, with: "@Rick")
        let revision = MessageRevisionDraft(body: removed)
        XCTAssertEqual(revision.body, removed)
        XCTAssertEqual(revision.mentions, [person], "plain same-label text never resurrects a removed identity")
        XCTAssertTrue(revision.body.hasSuffix(suffix))
    }

    func testEditDraftRecoveryAndCancelNeverTouchUnsentReplyDraft() async throws {
        let h = try await WorkHarness.make()
        let reply = ChatTarget(connectionId: h.connection.id, workspaceId: h.workspace.id, channelId: Fixtures.channel1, threadId: Fixtures.scopeA)
        let edit = ChatTarget(connectionId: h.connection.id, workspaceId: h.workspace.id,
                              channelId: "content-" + MessageRevisionDraft.field(messageId: Fixtures.scopeB, rowVersion: 1))
        let replyDraft = Draft(text: "Unsent reply **formatting**", mentions: [])
        let editDraft = Draft(text: "Original\n\(bot.token)", mentions: [bot])
        try await h.store.writer.saveDraft(reply, replyDraft)
        try await h.store.writer.saveDraft(edit, editDraft)
        let restored = try await h.store.reader.draft(edit)
        XCTAssertEqual(restored?.text, editDraft.text)
        XCTAssertEqual(restored?.mentions, [bot])
        // Explicit cancel or successful queueing clears only the private revision draft.
        try await h.store.writer.saveDraft(edit, Draft(text: "", mentions: []))
        let cancelled = try await h.store.reader.draft(edit)
        let unsent = try await h.store.reader.draft(reply)
        XCTAssertNil(cancelled)
        XCTAssertEqual(unsent?.text, replyDraft.text)
        XCTAssertNotEqual(MessageRevisionDraft.field(messageId: Fixtures.scopeB, rowVersion: 1),
                          MessageRevisionDraft.field(messageId: Fixtures.scopeB, rowVersion: 2))
    }

    func testPickerAddedBotIsInSignedRevisionRequestAndReadback() async throws {
        let h = try await WorkHarness.make()
        let seeded = h.chat.tower.seed(channel: Fixtures.channel1, body: "An untagged instruction")
        let id = seeded["id"] as! String, thread = seeded["thread_id"] as! String
        await h.chat.sync.catchUpChannel(h.connection, h.workspace, channelId: Fixtures.channel1)
        await h.engine.waitUntilIdle()
        let typed = "An untagged instruction @ric"
        let picked = try XCTUnwrap(CommentMentions.complete(typed, selection: NSRange(location: (typed as NSString).length, length: 0), with: bot))
        let revision = MessageRevisionDraft(body: picked)
        try await h.writes.submit(WriteIntent(kind: .messageEdit, targetId: id, payload: [
            "channel_id": Fixtures.channel1, "thread_id": thread, "body": revision.body, "row_version": 1,
            "mentions": revision.mentions.map(\.requestObject)]), connection: h.connection, workspace: h.workspace)
        await h.engine.waitUntilIdle()
        let patch = try XCTUnwrap(h.transport.recorded.first { $0.httpMethod == "PATCH" && $0.url?.path.hasSuffix("/messages/" + id) == true })
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(patch.httpBody)) as? [String: Any])
        XCTAssertEqual(payload["body"] as? String, revision.body)
        XCTAssertEqual(payload["mentions"] as? [[String: String]], [bot.requestObject])
        let signed = try XCTUnwrap(h.chat.tower.revisions.first)
        XCTAssertTrue(SignatureVerifier.verify(signed))
        XCTAssertEqual(signed.content, revision.body)
        XCTAssertEqual(signed.kind, 33358)
        XCTAssertTrue(signed.tags.contains(["message_id", id]))
        XCTAssertTrue(signed.tags.contains(["revision", "2"]))
        XCTAssertTrue(signed.tags.contains(["workspace_id", h.workspace.id]))
        XCTAssertTrue(signed.tags.contains(["channel_id", Fixtures.channel1]))
        XCTAssertTrue(signed.tags.contains(["thread_id", thread]))
        let readback = try await h.store.reader.message(workspaceId: h.workspace.id, id: id)
        XCTAssertEqual(readback?.body, revision.body)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(readback?.raw)) as? [String: Any])
        XCTAssertEqual(raw["mentions"] as? [[String: String]], [bot.requestObject])
        let metadata = try XCTUnwrap(raw["metadata"] as? [String: Any])
        let storedSignature = try XCTUnwrap(metadata["agent_instruction_signature"] as? [String: Any])
        XCTAssertEqual(storedSignature["revision"] as? Int, 2)
        XCTAssertEqual(storedSignature["message_id"] as? String, id)
        for (version, body) in [(2, "An untagged instruction"), (3, revision.body)] {
            let edited = MessageRevisionDraft(body: body)
            try await h.writes.submit(WriteIntent(kind: .messageEdit, targetId: id, payload: [
                "channel_id": Fixtures.channel1, "thread_id": thread, "body": edited.body,
                "row_version": version, "mentions": edited.mentions.map(\.requestObject)]), connection: h.connection, workspace: h.workspace)
            await h.engine.waitUntilIdle()
            let savedRow = try await h.store.reader.message(workspaceId: h.workspace.id, id: id)
            let saved = try XCTUnwrap(savedRow)
            let savedRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: saved.raw) as? [String: Any])
            XCTAssertEqual(savedRaw["mentions"] as? [[String: String]], edited.mentions.map(\.requestObject))
            XCTAssertEqual(saved.threadId, thread)
        }
    }
}

#if os(macOS)
extension MessageRevisionTests {
    func testMacDraftMentionAtCaret() throws {
        let prefix = "this is a sentene here @rick"
        let text = prefix + " is a second part"
        let cursor = NSRange(location: prefix.utf16.count, length: 0)
        XCTAssertEqual(MacDraftMentions.query(in: text, selection: cursor, excluding: [])?.text, "rick")
        let result = try XCTUnwrap(MacDraftMentions.complete(text, selection: cursor, excluding: [], with: bot))
        XCTAssertEqual(result.text, "this is a sentene here @Rick is a second part")
        XCTAssertEqual(result.caret.location, cursor.location + 1)
        XCTAssertNil(MacDraftMentions.query(in: result.text, selection: result.caret, excluding: [bot]))
        XCTAssertNil(MacDraftMentions.complete(text, selection: NSRange(location: 25, length: 2), excluding: [], with: bot))
        let revision = try XCTUnwrap(CommentMentions.complete(text, selection: cursor, with: bot))
        XCTAssertEqual(MessageRevisionDraft(body: revision).mentions, [bot])
        XCTAssertTrue(revision.contains(bot.token))
    }

    func testMacDraftMultipleMentionsAndUnicode() throws {
        let ana = Mention(type: .person, npub: TestKeys.npub, label: "Ana Lima")
        let prefix = "👩🏽‍💻\n@ri"
        let cursor = NSRange(location: prefix.utf16.count, length: 0)
        for (suffix, expected) in [(" ", " "), ("!\n", "!\n"), ("\n", "\n"), ("word", " word")] {
            let result = try XCTUnwrap(MacDraftMentions.complete(prefix + suffix + "@Ana Lima", selection: cursor,
                                                                excluding: [ana], with: bot))
            XCTAssertEqual(result.text, "👩🏽‍💻\n@Rick" + expected + "@Ana Lima")
            let wire = MentionCodec.encode(text: result.text, selected: [ana, bot])
            XCTAssertTrue(wire.body.contains(bot.token) && wire.body.contains(ana.token))
            XCTAssertEqual(Set(wire.mentions), [ana, bot])
        }
        XCTAssertNil(MacDraftMentions.query(in: "@Ana Lima", selection: NSRange(location: 3, length: 0), excluding: [ana]))
        XCTAssertNil(MacDraftMentions.query(in: prefix, selection: NSRange(location: 1, length: 0), excluding: []))
    }
}
#endif
