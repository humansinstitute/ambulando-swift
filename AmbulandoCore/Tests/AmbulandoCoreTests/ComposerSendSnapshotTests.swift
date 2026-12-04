import Foundation
import XCTest
@testable import AmbulandoCore

/// A send's artefact preparation can wait on the network while the composer stays usable. The message is captured at
/// press time; typing during preparation is newer draft text that the enqueue must keep.
final class ComposerSendSnapshotTests: XCTestCase {
    func items(_ h: ChatHarness) async throws -> [OutboxItem] { try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub) }

    func testTypingDuringPreparationSurvivesEnqueueAndRelaunch() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target()
        let pressed = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        // Preparation is held; the user keeps typing and the debounce saves it.
        try await h.store.writer.saveDraft(target, Draft(text: "hello world, another thought", mentions: []))
        try await h.outbox.send(text: "hello", mentions: [], target: target, connection: h.connection, workspace: h.workspace,
                                draftRevision: pressed)
        let queued = try await items(h)
        XCTAssertEqual(queued.map(\.body), ["hello"], "the outbox holds exactly the press-time text")
        let relaunched = try await h.relaunch(unlock: false)
        let kept = try await relaunched.store.reader.draft(target)
        XCTAssertEqual(kept?.text, "hello world, another thought", "newer typing stays durable across a relaunch")
    }

    func testUnchangedDraftIsClearedWithTheSend() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target()
        let pressed = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        try await h.outbox.send(text: "hello", mentions: [], target: target, connection: h.connection, workspace: h.workspace,
                                draftRevision: pressed)
        let draft = try await h.store.reader.draft(target)
        XCTAssertNil(draft, "a sent draft cannot be resurrected")
    }

    func testRevisionsStayMonotonicAcrossClearAndRecreate() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target()
        let saved = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        let first = try XCTUnwrap(saved)
        let cleared = try await h.store.writer.saveDraft(target, Draft(text: "", mentions: []))
        XCTAssertNil(cleared)
        let again = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        let recreated = try XCTUnwrap(again)
        XCTAssertGreaterThan(recreated, first, "identical text typed again is still a newer draft")
        try await h.outbox.send(text: "hello", mentions: [], target: target, connection: h.connection, workspace: h.workspace,
                                draftRevision: first)
        let kept = try await h.store.reader.draft(target)
        XCTAssertEqual(kept?.text, "hello")
        XCTAssertEqual(kept?.revision, recreated)
        let replaced = try await h.store.writer.replaceDraftToken(target, token: "hello", with: "hi")
        XCTAssertTrue(replaced)
        let afterToken = try await h.store.reader.draft(target)
        XCTAssertGreaterThan(try XCTUnwrap(afterToken?.revision), recreated, "upload completion is a draft write too")
    }

    func testAttachmentsMoveWithTheSnapshotAndCannotBeResurrected() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target()
        let sent = PendingAttachment(filename: "a.png", mimeType: "image/png", sizeBytes: 1, sha256: "aa", staged: "a.png")
        let later = PendingAttachment(filename: "b.png", mimeType: "image/png", sizeBytes: 1, sha256: "bb", staged: "b.png")
        let pressed = try await h.store.writer.saveDraft(target, Draft(text: "photo", mentions: [], attachments: [sent]))
        // Staged during preparation: it belongs to the next message, not the pending one.
        try await h.store.writer.saveDraft(target, Draft(text: "photo", mentions: [], attachments: [sent, later]))
        try await h.outbox.send(text: "photo", mentions: [], target: target, connection: h.connection, workspace: h.workspace,
                                attachments: [sent], draftRevision: pressed)
        let queued = try await items(h)
        XCTAssertEqual(queued.first?.attachments.map(\.id), [sent.id])
        let kept = try await h.store.reader.draft(target)
        XCTAssertEqual(kept?.attachments.map(\.id), [later.id], "only the snapshot's attachments left the draft")
        // A save captured before the composer dropped the sent attachment cannot give it two owners.
        try await h.store.writer.saveDraft(target, Draft(text: "photo", mentions: [], attachments: [sent, later]))
        let resaved = try await h.store.reader.draft(target)
        XCTAssertEqual(resaved?.attachments.map(\.id), [later.id])
    }

    func testHeldPreparationInOneConversationDoesNotDelayAnother() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let a = h.target(), b = h.target(Fixtures.channel2)
        let pressed = try await h.store.writer.saveDraft(a, Draft(text: "for A", mentions: []))
        let (held, release) = AsyncStream<Void>.makeStream()
        let outbox = h.outbox, connection = h.connection, workspace = h.workspace
        let pendingA = Task {
            for await _ in held { break }   // remote artefact preparation for A
            try await outbox.send(text: "for A", mentions: [], target: a, connection: connection, workspace: workspace, draftRevision: pressed)
        }
        try await h.store.writer.saveDraft(b, Draft(text: "for B", mentions: []))
        let draftB = try await h.store.reader.draft(b)
        XCTAssertEqual(draftB?.text, "for B")
        let pressedB = draftB?.revision
        try await h.outbox.send(text: "for B", mentions: [], target: b, connection: h.connection, workspace: h.workspace, draftRevision: pressedB)
        let queuedB = try await items(h)
        XCTAssertEqual(queuedB.map(\.body), ["for B"], "B enqueues while A is still preparing")
        let stillA = try await h.store.reader.draft(a)
        XCTAssertEqual(stillA?.text, "for A", "A's draft stays durable throughout its preparation")
        release.yield(); release.finish()
        try await pendingA.value
        let queuedBoth = try await items(h)
        XCTAssertEqual(Set(queuedBoth.map(\.body)), ["for A", "for B"])
    }

    func testFailedEnqueueKeepsTheDraft() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target(thread: "dd555036-0000-4000-8000-000000000001")
        let f = "44444444-4444-4444-8444-444444444444", v = "55555555-5555-4555-8555-555555555555"
        // Prepared for another workspace: the enqueue refuses it.
        let foreign = try JSONEncoder().encode(ArtefactChatContext(workspaceID: f, channelID: target.channelId, threadID: target.threadId!,
            visibleRecordID: f, open: [.init(kind: "file", recordID: f, revision: v, historical: false, digest: String(repeating: "a", count: 64))]))
        let pressed = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        do {
            try await h.outbox.send(text: "hello", mentions: [], target: target, connection: h.connection, workspace: h.workspace,
                                    artefactContext: foreign, draftRevision: pressed)
            XCTFail("context for another workspace was accepted")
        } catch {}
        let draft = try await h.store.reader.draft(target)
        XCTAssertEqual(draft?.text, "hello")
        let queued = try await items(h)
        XCTAssertTrue(queued.isEmpty)
    }

    // MARK: Commit point (store.sends)

    /// Cancel pressed while the enqueue still waits for the press-time draft save (or an earlier save on the chain):
    /// nothing is queued and the draft keeps the text, as the composer promises.
    @MainActor
    func testCancelDuringHeldLocalSaveQueuesNothing() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target(), store = h.store, gate = h.store.sends
        let id = try XCTUnwrap(gate.begin(target))
        let (held, release) = AsyncStream<Void>.makeStream()
        let saved = Task<Int64?, Never> {
            for await _ in held { break }
            return try? await store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        }
        let outbox = h.outbox, connection = h.connection, workspace = h.workspace
        let finishing = Task { @MainActor in
            await gate.finish(id, target, saved: saved, admit: { nil }) { revision in
                try await outbox.send(text: "hello", mentions: [], target: target, connection: connection, workspace: workspace, draftRevision: revision)
            }
        }
        await Task.yield()
        XCTAssertTrue(gate.cancel(target), "the send has not reached its commit point")
        release.yield(); release.finish()
        guard case .cancelled = await finishing.value else { return XCTFail("a cancelled send was not reported cancelled") }
        let queued = try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub)
        XCTAssertTrue(queued.isEmpty, "Cancel during the held local save queues nothing")
        let draft = try await h.store.reader.draft(target)
        XCTAssertEqual(draft?.text, "hello", "the draft keeps the text")
        XCTAssertNil(gate.entry(target), "the conversation can send again")
    }

    /// Once the send is committed, Cancel is refused (the composer stops offering it) and the message is queued.
    @MainActor
    func testCancelAfterTheCommitPointIsRefused() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target(), gate = h.store.sends
        let pressed = try await h.store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        let id = try XCTUnwrap(gate.begin(target))
        let (held, release) = AsyncStream<Void>.makeStream()
        let outbox = h.outbox, connection = h.connection, workspace = h.workspace
        let finishing = Task { @MainActor in
            await gate.finish(id, target, saved: Task { pressed }, admit: { nil }) { revision in
                for await _ in held { break }
                return try await outbox.send(text: "hello", mentions: [], target: target, connection: connection, workspace: workspace, draftRevision: revision)
            }
        }
        while gate.entry(target)?.phase != .committing { await Task.yield() }
        XCTAssertFalse(gate.cancel(target), "Cancel cannot succeed after the commit point")
        release.yield(); release.finish()
        guard case .queued = await finishing.value else { return XCTFail("a committed send was not queued") }
        let queued = try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub)
        XCTAssertEqual(queued.map(\.body), ["hello"])
    }

    /// Lock, identity and workspace checks run at the commit point, after the held local save, not before it.
    @MainActor
    func testAdmissionIsCheckedAfterTheHeldLocalSave() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let target = h.target(), store = h.store, gate = h.store.sends
        let id = try XCTUnwrap(gate.begin(target))
        let (held, release) = AsyncStream<Void>.makeStream()
        let saved = Task<Int64?, Never> {
            for await _ in held { break }
            return try? await store.writer.saveDraft(target, Draft(text: "hello", mentions: []))
        }
        var locked = false
        let outbox = h.outbox, connection = h.connection, workspace = h.workspace
        let finishing = Task { @MainActor in
            await gate.finish(id, target, saved: saved, admit: { locked ? "locked" : nil }) { revision in
                try await outbox.send(text: "hello", mentions: [], target: target, connection: connection, workspace: workspace, draftRevision: revision)
            }
        }
        await Task.yield()
        locked = true   // the workspace locks while the local save is held
        release.yield(); release.finish()
        guard case .refused("locked") = await finishing.value else { return XCTFail("a locked workspace still queued the send") }
        let queued = try await h.store.reader.outbox(connectionId: h.connection.id, signerNpub: TestKeys.npub)
        XCTAssertTrue(queued.isEmpty)
        let draft = try await h.store.reader.draft(target)
        XCTAssertEqual(draft?.text, "hello")
    }

    /// Composers are per window and recreated by navigation; the pending send is per conversation of the store, so a
    /// second composer of the same conversation cannot queue a copy, and can cancel the pending one.
    @MainActor
    func testOnePendingSendPerConversationAcrossComposers() async throws {
        let h = try await ChatHarness.make(unlocked: false)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let a = h.target(), b = h.target(Fixtures.channel2), gate = h.store.sends
        let first = try XCTUnwrap(gate.begin(a))
        XCTAssertNil(gate.begin(a), "another composer of the same conversation cannot start a second send")
        XCTAssertNotNil(gate.begin(b), "another conversation is independent")
        XCTAssertTrue(gate.cancel(a), "any composer of the conversation can cancel its pending send")
        XCTAssertTrue(gate.isCancelled(first, a))
        XCTAssertNil(gate.begin(a), "a cancelled send still holds the conversation until its preparation ends")
        gate.end(first, a)
        XCTAssertNotNil(gate.begin(a))
    }
}
