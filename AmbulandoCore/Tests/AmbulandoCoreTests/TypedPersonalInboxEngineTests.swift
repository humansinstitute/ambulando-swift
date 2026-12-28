import Foundation
import XCTest
@testable import AmbulandoCore

/// The typed Inbox engine against an in-process typed Tower (App Data tables with receipts, CAS and unique keys), an idempotent chat
/// fake, a real SQLite store and real Schnorr signing. SIMULATED server: the real-backend replay lives in TypedInboxWireReplayTests.
final class TypedPersonalInboxEngineTests: XCTestCase {
    private let rick = TypedWorld.rick, bob = TypedWorld.bob

    private func rows(_ h: TypedHarness, _ table: String) -> Int { h.tower.count(table) }

    func testProvisionsThePrivateChannelAndBindingFromTheSettingsAssignmentOnly() async throws {
        let h = try await TypedHarness()
        let binding = try await h.provision()
        XCTAssertEqual(binding.assignedCosNpub, rick.npub); XCTAssertEqual(binding.assignmentRevision, 1)
        XCTAssertEqual(binding.channelId, h.keys.channelId, "the screen sees the stable local key, not Tower's channel id")
        let grants = h.port.grantsFor(h.channelId)
        XCTAssertEqual(grants[rick.actorId], h.package.chiefOfStaffPermissions); XCTAssertFalse(grants[TypedWorld.me.actorId]!.contains("comment.create"))
        let again = try await h.provision()
        XCTAssertEqual(h.port.channelList.count, 1); XCTAssertEqual(again.assignmentRevision, 1); XCTAssertEqual(rows(h, "inbox_bindings"), 1)
        // An unset assignment never unassigns on its own.
        let kept = try await h.engine.ensureProvisioned(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil, reconcileUnassigned: false)
        XCTAssertEqual(kept.assignedCosNpub, rick.npub)
        XCTAssertTrue(h.tower.profileHeaders.allSatisfy { $0 == "3" }, "every Inbox table request names the approved profile")
    }

    func testVerifiedDrainRechecksBeforeEachQueuedCapture() async throws {
        actor Check {
            var calls = 0
            func verify() throws {
                calls += 1
                if calls == 2 { throw AttentionPreferenceError.changedElsewhere }
            }
        }
        let h = try await TypedHarness()
        try await h.provision()
        try await h.queueCapture("first")
        try await h.queueCapture("second")
        let check = Check()
        do {
            _ = try await h.engine.drainOutbox(assignedCosNpub: rick.npub, verify: { try await check.verify() })
            XCTFail("A changed preference must stop this batch")
        } catch AttentionPreferenceError.changedElsewhere {}
        XCTAssertEqual(h.chat.sent.count, 1)
        let recovered = try await h.engine.drainOutbox(assignedCosNpub: rick.npub, verify: {})
        XCTAssertEqual(recovered.flushedCount, 1)
        XCTAssertEqual(h.chat.sent.count, 2)
    }

    func testVerifiedDrainHoldsMismatchedAndMissingChoicesWithoutChangingGrants() async throws {
        let h = try await TypedHarness()
        try await h.provision()
        try await h.queueCapture("held")
        let grants = h.port.grantsFor(h.channelId)
        for choice in [bob.npub, nil] {
            do {
                _ = try await h.engine.drainOutbox(assignedCosNpub: choice, verify: {})
                XCTFail("Expected a binding mismatch")
            } catch is PersonalInboxValidationError {}
            XCTAssertEqual(h.port.grantsFor(h.channelId), grants)
            XCTAssertTrue(h.chat.sent.isEmpty)
        }
        let recovered = try await h.engine.drainOutbox(assignedCosNpub: rick.npub, verify: {})
        XCTAssertEqual(recovered.flushedCount, 1)
    }

    func testAQueuedCaptureIsSentOnceAndRecordedEvenWhenTheReplyToTheRowIsLost() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-1")
        h.tower.loseAfterMutation = "inbox-capture"
        let first = try await h.drain()
        XCTAssertEqual(first.flushedCount, 0); XCTAssertEqual(first.remainingCount, 1)
        let second = try await h.drain()
        XCTAssertEqual(second.flushedCount, 1); XCTAssertEqual(second.remainingCount, 0)
        XCTAssertEqual(h.chat.sent.count, 1, "same request id: one message"); XCTAssertEqual(rows(h, "capture_items"), 1)
        let card = try await h.activeCards().first
        XCTAssertEqual(card?.capture.id, h.uuid("capture-item", "op-1")); XCTAssertEqual(card?.capture.channelId, h.keys.channelId)
        XCTAssertTrue(h.chat.sent[0].body.contains("mention:agent:\(rick.npub)"))
        XCTAssertTrue(h.tower.forbidden.isEmpty, "the human never touches producer tables")
    }

    func testACaptureMessageSentBeforeTheRowWriteIsNeverDuplicatedWhenTheWriteFailsFirst() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-m")
        h.tower.failBeforeMutation = "inbox-capture"
        _ = try await h.drain()
        XCTAssertEqual(h.chat.sent.count, 1); XCTAssertEqual(rows(h, "capture_items"), 0)
        _ = try await h.drain()
        XCTAssertEqual(h.chat.sent.count, 1); XCTAssertEqual(rows(h, "capture_items"), 1)
        let signatures = h.chat.attempts.map(\.0.signature["nostr_event"]?["content"]?.text)
        XCTAssertEqual(Set(signatures.compactMap { $0 }).count, 1)
    }

    func testBeforeApprovalEverythingStaysQueuedExactlyAsSavedAndTowerIsNotWritten() async throws {
        let h = try await TypedHarness(approved: false)
        try await h.queueCapture("op-wait")
        let result = try await h.drain()
        XCTAssertEqual(result.flushedCount, 0); XCTAssertEqual(result.remainingCount, 1); XCTAssertNil(result.lastError)
        XCTAssertTrue(h.chat.sent.isEmpty); XCTAssertTrue(h.tower.profileHeaders.isEmpty); XCTAssertEqual(h.port.writes.count, 0)
        let queued = try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: false, captureItemId: nil)
        XCTAssertEqual(queued.map(\.state), ["queued"]); let cardsWaiting = try await h.activeCards(); XCTAssertEqual(cardsWaiting.count, 1)
        // Ensuring a binding or syncing before approval is refused or inert, never a partial write.
        do { try await h.provision(); XCTFail() } catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "typed_inbox_not_approved") }
        let sync = try await h.engine.syncInbox(assignedCosNpub: TypedWorld.rick.npub, assignedCosDisplayName: "Rick", runtimeKind: nil, provisionIfMissing: true, reconcileUnassigned: false)
        XCTAssertEqual(sync.captureCount, 0)
        XCTAssertTrue(h.tower.profileHeaders.isEmpty)
    }

    func testApprovalLaterDrainsTheSameQueuedCaptureWithItsOriginalOperation() async throws {
        let h = try await TypedHarness(approved: false)
        try await h.queueCapture("op-after")
        _ = try await h.drain()
        try await h.store.writer.setState(TypedInboxInstallation.evidenceKey(h.boundary), "3")   // the manager approved
        let result = try await h.drain()
        XCTAssertEqual(result.flushedCount, 1); XCTAssertEqual(h.chat.sent.first?.requestId, "op-after")
        let afterCards = try await h.activeCards(); XCTAssertEqual(afterCards.first?.capture.id, h.uuid("capture-item", "op-after"))
    }

    func testARememberedApprovalForAnotherBoundaryOrUnknownVersionIsNotEvidence() async throws {
        let h = try await TypedHarness(approved: false)
        try await h.store.writer.setState(TypedInboxInstallation.evidenceKey(h.boundary), "9")
        let none = await h.installation.approvedProfile(); XCTAssertNil(none)
        try await h.store.writer.setState(TypedInboxInstallation.evidenceKey(h.boundary), "not-a-number")
        let bad = await h.installation.approvedProfile(); XCTAssertNil(bad)
    }

    func testAChannelThatIsWidenedIsRefusedBeforeAnythingIsPostedAndTheCaptureIsKept() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-off")
        h.port.groupGrant = true   // someone widened the channel: refuse, keep the capture
        do { _ = try await h.drain(); XCTFail() } catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "inbox_channel_unexpected_grants") }
        XCTAssertEqual(h.chat.sent.count, 0); XCTAssertEqual(rows(h, "capture_items"), 0)
        let keptCards = try await h.activeCards(); XCTAssertEqual(keptCards.count, 1)
        let keptItems = try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: true, captureItemId: nil); XCTAssertEqual(keptItems.count, 1)
    }

    func testSelectionClaimsBeforeAnyMessageAndReplaysWithoutASecondChoiceOrMessage() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-2")
        let option = proposal.options[0]
        h.chat.failSend = 1
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: option, operationId: "op-sel"); XCTFail() } catch is URLError {}
        // The claim exists already; nothing was sent and the capture is still active.
        XCTAssertEqual(rows(h, "capture_selections"), 1); XCTAssertEqual(rows(h, "capture_handoffs"), 1)
        XCTAssertEqual(h.tower.row("capture_handoffs", h.uuid("handoff", "op-sel"))?["status"]?.text, "pending"); XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 0)
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: option, operationId: "op-sel")
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 1); XCTAssertEqual(rows(h, "capture_selections"), 1)
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed")
        XCTAssertEqual(h.tower.row("capture_handoffs", h.uuid("handoff", "op-sel"))?["status"]?.text, "confirmed")
        let processedCards = try await h.store.reader.personalInboxProcessedCards(h.keys, memberNpubsByActorId: h.memberMap); XCTAssertEqual(processedCards.first?.capture.disposition, "processed")
        XCTAssertTrue(h.tower.forbidden.isEmpty)
        // A second choosing differently is refused without sending anything.
        let before = h.chat.sent.count
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[1], operationId: "op-other"); XCTFail() }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "capture_already_processed"); XCTAssertEqual(e.status, 409) }
        XCTAssertEqual(h.chat.sent.count, before)
    }

    func testTheClaimStoresTheSignatureAndAReplaySendsTheIdenticalBytes() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-sig")
        h.chat.failSend = 1
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-sig"); XCTFail() } catch is URLError {}
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-sig")
        let stored = try XCTUnwrap(h.tower.row("capture_selections", h.uuid("selection", "sel-sig"))?["signed_instruction_event_json"]?.text)
        let sentSignature = try XCTUnwrap(h.chat.sent.last?.signature)
        XCTAssertEqual(try CoreJSON.parse(Data(stored.utf8)), sentSignature, "the destination message re-uses the signature stored in the claim")
        XCTAssertEqual(sentSignature["nostr_event"]?["pubkey"]?.text, TestKeys.pubkeyHex)
        XCTAssertTrue(SignatureVerifier.verify(try JSONDecoder().decode(NostrEvent.self, from: sentSignature["nostr_event"]!.canonicalData())))
    }

    func testAPermanentlyRefusedDestinationFailsTheHandoffAndStartsANewGenerationInsteadOfBlockingTheCapture() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-ref")
        h.chat.refuseSend = TowerError.http(status: 400, code: "validation_error", stage: nil)
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-ref-sel"); XCTFail() }
        catch let e as TowerError { XCTAssertEqual(e, .http(status: 400, code: "validation_error", stage: nil)) }
        let handoff = try XCTUnwrap(h.tower.row("capture_handoffs", h.uuid("handoff", "op-ref-sel")))
        XCTAssertEqual(handoff["status"]?.text, "failed"); XCTAssertEqual(handoff["error_code"]?.text, "validation_error")
        let item = try XCTUnwrap(h.tower.row("capture_items", capture.id))
        XCTAssertEqual(item["processing_generation"]?.text, "2"); XCTAssertEqual(item["disposition"]?.text, "active"); XCTAssertEqual(item["active_proposal_id"], .null)
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 0)
        // Replaying the refused choice never sends it and never marks the capture processed.
        h.chat.refuseSend = nil
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-ref-sel"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "selection_failed_previously") }
        catch let e as FreshCoreError { XCTAssertEqual(e.code, "capture_already_processed") }
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 0); XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "active")
    }

    func testATransientRefusalNeverFailsTheHandoff() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-503")
        h.chat.refuseSend = TowerError.http(status: 503, code: "unavailable", stage: nil)
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-503-sel"); XCTFail() } catch is TowerError {}
        XCTAssertEqual(h.tower.row("capture_handoffs", h.uuid("handoff", "op-503-sel"))?["status"]?.text, "pending")
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["processing_generation"]?.text, "1")
        h.chat.refuseSend = nil
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-503-sel")
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed")
    }

    func testAFinishedHandoffReplayedAfterALostFinishAnswerSendsAndWritesNothingMore() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-fin")
        h.tower.loseAfterMutation = "inbox-claim"   // the claim succeeds on the server but its answer is lost
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-fin-sel"); XCTFail() } catch is URLError {}
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-fin-sel")
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 1); XCTAssertEqual(rows(h, "capture_selections"), 1)
        let before = h.chat.sent.count
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "op-fin-sel")   // everything already done
        XCTAssertEqual(h.chat.sent.count, before); XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed")
    }

    func testEveryCrashBoundaryOfTheSelectionResumesToExactlyOneMessageOneSelectionAndAProcessedCaptureNeverEarlier() async throws {
        // A: the claim reaches Tower but its answer is lost. B: the message is sent but the finishing write never lands.
        // C: the finishing write lands but its answer is lost. D: everything done, the local bookkeeping repeated.
        let boundaries: [(String, (TypedHarness) -> Void)] = [
            ("A-claim-answer-lost", { $0.tower.loseAfterMutation = "inbox-claim" }),
            ("B-finish-never-lands", { $0.tower.failBeforeMutation = "inbox-finish" }),
            ("C-finish-answer-lost", { $0.tower.loseAfterMutation = "inbox-finish" }),
        ]
        for (name, arm) in boundaries {
            let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-\(name)")
            arm(h)
            do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-\(name)"); XCTFail(name) } catch is URLError {}
            let mid = h.tower.row("capture_items", capture.id)?["disposition"]?.text
            XCTAssertEqual(mid, name.hasPrefix("C-") ? "processed" : "active", "\(name): processed only when the finishing write itself landed")
            try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-\(name)")
            XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 1, name)
            XCTAssertEqual(rows(h, "capture_selections"), 1, name); XCTAssertEqual(rows(h, "capture_handoffs"), 1, name)
            XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed", name)
            XCTAssertEqual(h.tower.row("capture_handoffs", h.uuid("handoff", "sel-\(name)"))?["status"]?.text, "confirmed", name)
            try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "sel-\(name)")   // D
            XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 1, name)
            XCTAssertTrue(h.tower.forbidden.isEmpty, name)
        }
    }

    func testEveryBoundaryAlsoResumesThroughTheDurableOutboxDrain() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-outbox")
        let payload = PersonalInboxProtocol.encodeSelectionOutboxPayload(capture: capture, proposal: proposal, option: proposal.options[0])
        let enqueued = try await h.store.writer.enqueuePersonalInboxSelection(workspaceId: TypedWorld.ws, captureItemId: capture.id, processingGeneration: capture.processingGeneration,
                                                                              operationId: "sel-outbox", payloadJson: payload)
        XCTAssertTrue(enqueued)
        h.tower.failBeforeMutation = "inbox-finish"
        let first = try await h.drain()
        XCTAssertEqual(first.remainingCount, 1)
        let uncertain = try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: false, captureItemId: nil)
        XCTAssertEqual(uncertain.map(\.state), ["uncertain"], "the exact operation is kept for the next pass")
        let second = try await h.drain()
        XCTAssertEqual(second.flushedCount, 1); XCTAssertEqual(second.remainingCount, 0)
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 1); XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed")
    }

    func testTwoDevicesChoosingDifferentOptionsOnlyOneEverClaimsAndOnlyTheWinnerSends() async throws {
        let a = try await TypedHarness(); let (capture, proposal) = try await a.readyCapture("op-race")
        let b = try await TypedHarness(sharing: a)
        // Device A claims its choice but cannot send (offline after the claim).
        a.chat.failSend = 1
        do { try await a.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "device-a"); XCTFail() } catch is URLError {}
        // Device B chooses differently, from its own queue: refused at the claim, nothing sent, nothing duplicated.
        let payload = PersonalInboxProtocol.encodeSelectionOutboxPayload(capture: capture, proposal: proposal, option: proposal.options[1])
        _ = try await b.store.writer.enqueuePersonalInboxSelection(workspaceId: TypedWorld.ws, captureItemId: capture.id, processingGeneration: capture.processingGeneration,
                                                                    operationId: "device-b", payloadJson: payload)
        let result = try await b.engine.drainOutbox(assignedCosNpub: rick.npub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot", includeFailed: false, onlyCaptureItemId: nil)
        XCTAssertEqual(result.remainingCount, 0, "a choice settled elsewhere clears from the loser's outbox")
        XCTAssertEqual(a.chat.sent.count, 1, "only the capture message so far"); XCTAssertEqual(rows(a, "capture_selections"), 1)
        // Device A resumes and finishes its own choice.
        try await a.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[0], operationId: "device-a")
        XCTAssertEqual(a.chat.sentCount(in: TypedWorld.strategyChannel), 1); XCTAssertEqual(a.tower.row("capture_items", capture.id)?["disposition"]?.text, "processed")
    }

    func testAProposalFromAnyoneButTheAssignedChiefOfStaffIsNeverActed() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-3"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        let forged = h.seedProposal(for: capture, creator: bob.actorId)
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: forged, option: forged.options[0], operationId: "op-forged"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "proposal_untrusted_or_stale") }
        XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 0); XCTAssertEqual(rows(h, "capture_selections"), 0)
    }

    func testAnOptionAlteredAfterItWasShownIsNotSent() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-alter")
        let o = proposal.options[0]
        let altered = PersonalInboxOption(id: o.id, proposalId: o.proposalId, optionKey: o.optionKey, presentationOrder: o.presentationOrder, isRecommendation: o.isRecommendation,
            isChatHandoff: o.isChatHandoff, label: o.label, rationale: o.rationale, actionKind: o.actionKind, payloadVersion: o.payloadVersion, destinationScopeId: o.destinationScopeId,
            destinationChannelId: o.destinationChannelId, destinationThreadId: o.destinationThreadId, destinationLabel: o.destinationLabel, preparedBody: o.preparedBody + " (changed)",
            preparedMentions: o.preparedMentions, actionPayloadJson: o.actionPayloadJson, referencedSourcesJson: o.referencedSourcesJson, preconditionsJson: o.preconditionsJson)
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: altered, operationId: "op-alter-sel"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "proposal_option_mismatch") }
        XCTAssertEqual(rows(h, "capture_selections"), 0); XCTAssertEqual(h.chat.sentCount(in: TypedWorld.strategyChannel), 0)
    }

    func testChiefOfStaffChatHandoffGoesToTheCanonicalDirectConversation() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-dm")
        try await h.engine.executeOptionSelection(capture: capture, proposal: proposal, option: proposal.options[1], operationId: "sel-dm")
        XCTAssertEqual(h.chat.sent.last?.channel, "d0000000-0000-4000-8000-0000000000dd")
        XCTAssertEqual(h.tower.row("capture_handoffs", h.uuid("handoff", "sel-dm"))?["destination_message_id"]?.text, "e0000000-0000-4000-8000-000000000002")
    }

    func testArchiveNeedsNoMessageAndTheHumanNeverWritesProducerTables() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-4"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        let archive = PersonalInboxOption(id: "30000000-0000-4000-8000-000000000001", proposalId: "", optionKey: "archive_capture", presentationOrder: 99, isRecommendation: false,
            isChatHandoff: false, label: "Archive", rationale: nil, actionKind: "archive_capture", payloadVersion: 1, destinationScopeId: nil, destinationChannelId: nil,
            destinationThreadId: nil, destinationLabel: "Archive", preparedBody: "", preparedMentions: [], actionPayloadJson: "{}", referencedSourcesJson: "[]", preconditionsJson: "{}")
        try await h.engine.executeOptionSelection(capture: capture, proposal: nil, option: archive, operationId: "op-arch")
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["disposition"]?.text, "archived"); XCTAssertEqual(h.chat.sent.count, 1)
        XCTAssertTrue(h.tower.forbidden.isEmpty)
    }

    func testAnOptionWithoutAProposalIsRefusedUnlessItIsTheDirectChatHandoffOrArchive() async throws {
        let h = try await TypedHarness(); let (capture, proposal) = try await h.readyCapture("op-np")
        do { try await h.engine.executeOptionSelection(capture: capture, proposal: nil, option: proposal.options[0], operationId: "np"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "proposal_required_for_option") }
        XCTAssertEqual(rows(h, "capture_selections"), 0)
    }

    func testRetryAdvancesTheGenerationOnlyForAFailedPreparation() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-5"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        do { try await h.engine.retryPreparation(captureItemId: capture.id, fromGeneration: 1, operationId: "op-retry-0"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "retry_not_needed") }
        h.tower.seed("capture_preparations", "40000000-0000-4000-8000-000000000001", container: h.channelId, creator: rick.actorId, data: [
            "capture_item_id": .string(capture.id), "processing_generation": .string("1"), "assignment_revision": .string("1"), "status": .string("failed")])
        try await h.engine.retryPreparation(captureItemId: capture.id, fromGeneration: 1, operationId: "op-retry-1")
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["processing_generation"]?.text, "2")
        // A stale retry for the old generation is refused rather than advancing twice.
        do { try await h.engine.retryPreparation(captureItemId: capture.id, fromGeneration: 1, operationId: "op-retry-2"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "retry_not_needed") }
    }

    func testAPreparationThatIsStillLeasedIsNotRetriedButAnExpiredLeaseIs() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-lease"); try await h.drain(); try await h.sync()
        let capture = try await h.activeCards()[0].capture
        let prep = "40000000-0000-4000-8000-000000000002"
        h.tower.seed("capture_preparations", prep, container: h.channelId, creator: rick.actorId, data: [
            "capture_item_id": .string(capture.id), "processing_generation": .string("1"), "assignment_revision": .string("1"), "status": .string("preparing"),
            "lease_expires_at": .string("2999-01-01T00:00:00Z")])
        do { try await h.engine.retryPreparation(captureItemId: capture.id, fromGeneration: 1, operationId: "lease-1"); XCTFail() }
        catch let e as PersonalInboxValidationError { XCTAssertEqual(e.code, "retry_not_needed") }
        h.tower.seed("capture_preparations", prep, container: h.channelId, creator: rick.actorId, data: [
            "capture_item_id": .string(capture.id), "processing_generation": .string("1"), "assignment_revision": .string("1"), "status": .string("preparing"),
            "lease_expires_at": .string("2000-01-01T00:00:00Z")])
        try await h.engine.retryPreparation(captureItemId: capture.id, fromGeneration: 1, operationId: "lease-2")
        XCTAssertEqual(h.tower.row("capture_items", capture.id)?["processing_generation"]?.text, "2")
    }

    func testPinningAutopilotForTheAlreadyAssignedAgentChangesOnlyTheRuntimeNotTheAgentOrItsGrant() async throws {
        let h = try await TypedHarness()
        let first = try await h.engine.ensureProvisioned(assignedCosNpub: rick.npub, assignedCosDisplayName: "Rick", runtimeKind: nil, reconcileUnassigned: false)
        XCTAssertNil(first.runtimeKind)
        let before = h.port.grantsFor(h.channelId)
        let pinned = try await h.engine.assignChiefOfStaff(agentNpub: rick.npub, displayName: "Rick", runtimeKind: "autopilot")
        XCTAssertEqual(pinned.runtimeKind, "autopilot"); XCTAssertEqual(pinned.assignedCosNpub, rick.npub)
        XCTAssertEqual(h.port.grantsFor(h.channelId), before); XCTAssertEqual(h.port.channelList.count, 1)
    }

    func testACaptureSentBeforeAnyAssignmentKeepsItsOriginalBodyAndLaterAssignmentWritesNoMessage() async throws {
        let h = try await TypedHarness()
        try await h.engine.ensureProvisioned(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil, reconcileUnassigned: true)
        try await h.queueCapture("op-pre", "Think about the partner brief")
        _ = try await h.engine.drainOutbox(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil, includeFailed: false, onlyCaptureItemId: nil)
        XCTAssertEqual(h.chat.sent.count, 1); XCTAssertEqual(h.chat.sent[0].body, "Think about the partner brief")
        XCTAssertTrue(h.chat.sent[0].mentions.isEmpty, "no mention is invented")
        let rowsBefore = rows(h, "capture_items")
        try await h.engine.ensureProvisioned(assignedCosNpub: rick.npub, assignedCosDisplayName: "Rick", runtimeKind: "autopilot", reconcileUnassigned: false)   // the assignment arrives later
        XCTAssertEqual(h.chat.sent.count, 1); XCTAssertEqual(rows(h, "capture_items"), rowsBefore); XCTAssertEqual(h.chat.sent[0].body, "Think about the partner brief")
        XCTAssertEqual(h.tower.row("capture_items", h.uuid("capture-item", "op-pre"))?["disposition"]?.text, "active")
    }

    func testReassignmentBumpsTheRevisionAndMovesTheGrantToTheNewAgent() async throws {
        let h = try await TypedHarness(); try await h.provision()
        let b = try await h.engine.ensureProvisioned(assignedCosNpub: bob.npub, assignedCosDisplayName: "Bob", runtimeKind: "autopilot", reconcileUnassigned: false)
        XCTAssertEqual(b.assignedCosNpub, bob.npub); XCTAssertEqual(b.assignmentRevision, 2)
        let g = h.port.grantsFor(h.channelId); XCTAssertNil(g[rick.actorId]); XCTAssertEqual(g[bob.actorId], h.package.chiefOfStaffPermissions)
        let none = try await h.engine.ensureProvisioned(assignedCosNpub: nil, assignedCosDisplayName: nil, runtimeKind: nil, reconcileUnassigned: true)
        XCTAssertNil(none.assignedCosNpub); XCTAssertEqual(Set(h.port.grantsFor(h.channelId).keys), [TypedWorld.me.actorId])
    }

    func testTheLocalChannelKeyIsStableSoCapturesQueuedBeforeProvisioningSurvive() async throws {
        let h = try await TypedHarness()
        try await h.queueCapture("op-early")
        let before = try await h.activeCards()
        XCTAssertEqual(before.count, 1); XCTAssertTrue(before[0].isPendingOffline)
        try await h.provision(); _ = try await h.drain(); try await h.sync()
        let after = try await h.activeCards()
        XCTAssertEqual(after.count, 1, "the queued capture is the same card, not a second one"); XCTAssertEqual(after[0].capture.id, before[0].capture.id)
        XCTAssertEqual(after[0].capture.channelId, h.keys.channelId); XCTAssertNotEqual(h.channelId, h.keys.channelId)
        XCTAssertFalse(after[0].isPendingOffline)
    }

    func testRowsFromTowerAreReKeyedToTheLocalChannelAndOnlyTheInboxChannelIsRead() async throws {
        let h = try await TypedHarness(); let (capture, _) = try await h.readyCapture("op-key")
        XCTAssertEqual(capture.channelId, h.keys.channelId)
        // A row of some other container the actor can also read is never projected into this Inbox.
        h.tower.seed("capture_items", "99999999-0000-4000-8000-000000000009", container: "c0000000-0000-4000-8000-0000000000ee", creator: TypedWorld.me.actorId, data: [
            "source_message_id": .string("e0000000-0000-4000-8000-0000000000ee"), "source_thread_id": .string("f0000000-0000-4000-8000-0000000000ee"),
            "source_row_version": .string("1"), "captured_at": .string("2026-12-01T00:00:00Z"), "processing_generation": .string("1"), "disposition": .string("active")])
        try await h.sync()
        let projected = try await h.activeCards(); XCTAssertEqual(projected.count, 1)
    }

    func testAnInterruptedSubmittingItemIsReconciledAsUncertainAndResentWithItsFrozenOperation() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-crash")
        try await h.store.writer.updatePersonalInboxOutboxState(workspaceId: TypedWorld.ws, operationId: "op-crash", state: "submitting")   // the app died mid-send
        let result = try await h.drain()
        XCTAssertEqual(result.flushedCount, 1); XCTAssertEqual(h.chat.sent.map(\.requestId), ["op-crash"])
    }

    func testPassesOfOneEngineNeverRunAtTheSameTime() async throws {
        let h = try await TypedHarness(); try await h.provision()
        for n in 0..<4 { try await h.queueCapture("op-par-\(n)", "Capture \(n)") }
        async let a = h.drain(); async let b = h.drain()
        _ = try await (a, b)
        XCTAssertEqual(h.chat.sent.count, 4); XCTAssertEqual(rows(h, "capture_items"), 4)
    }
}

/// The lifecycle seam: an offscreen drain through the same `PersonalInboxSender` the workspace runtime kicks after catch-up, foreground and
/// network return, with no Inbox screen open.
final class TypedInboxLifecycleTests: XCTestCase {
    private func until(_ what: String, timeout: Double = 10, _ condition: @escaping () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if try await condition() { return }; try await Task.sleep(for: .milliseconds(50)) }
        XCTFail("Timed out: \(what)")
    }

    private func sender(_ h: TypedHarness, writes: WorkspaceActivity = WorkspaceActivity(enabled: true)) -> PersonalInboxSender {
        PersonalInboxSender(engine: SyncEngine(), inbox: h.engine, writeActivity: writes)
    }

    func testAQueuedCaptureDrainsOffscreenWithItsOriginalOperationAfterAForegroundKick() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-bg")
        let s = sender(h)
        await s.kickIfNeeded(force: true)
        try await until("the offscreen drain sends the capture") { h.chat.sent.count == 1 }
        XCTAssertEqual(h.chat.sent[0].requestId, "op-bg")
        try await until("the outbox empties") { try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: true, captureItemId: nil).isEmpty }
        XCTAssertEqual(h.tower.count("capture_items"), 1)
    }

    func testClosedWritesAndAnUnapprovedUpdateSendNothingAndTheLifecycleResumesThemLater() async throws {
        let h = try await TypedHarness(approved: false); try await h.queueCapture("op-closed")
        let writes = WorkspaceActivity(enabled: false)
        let s = sender(h, writes: writes)
        await s.kickIfNeeded(force: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.chat.sent.count, 0, "closed writes send nothing")
        writes.resume()
        await s.kickIfNeeded(force: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.chat.sent.count, 0, "an unapproved update sends nothing either")
        XCTAssertEqual(h.tower.profileHeaders.count, 0)
        let queued = try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: false, captureItemId: nil)
        XCTAssertEqual(queued.count, 1); XCTAssertEqual(queued[0].operationId, "op-closed")
        // The manager approves; the next lifecycle kick sends the very same operation.
        try await h.store.writer.setState(TypedInboxInstallation.evidenceKey(h.boundary), "3")
        await s.kickIfNeeded(force: true)
        try await until("the approved workspace drains the queued capture") { h.chat.sent.count == 1 }
        XCTAssertEqual(h.chat.sent[0].requestId, "op-closed")
    }

    func testTheSendersReportNamesAnUnverifiedChannelWithoutLosingTheCapture() async throws {
        let h = try await TypedHarness(); try await h.provision(); try await h.queueCapture("op-report")
        h.port.groupGrant = true
        let report = try await sender(h).run(provisionIfMissing: false)
        XCTAssertNotNil(report.error); XCTAssertTrue(report.error?.contains("could not be verified") == true, report.error ?? "")
        XCTAssertEqual(h.chat.sent.count, 0)
        let kept = try await h.store.reader.retryablePersonalInboxOutbox(workspaceId: TypedWorld.ws, includeFailed: false, captureItemId: nil)
        XCTAssertEqual(kept.count, 1)
    }
}
