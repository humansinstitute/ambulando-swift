import Foundation
import XCTest
@testable import AmbulandoCore

final class PersonalInboxProtocolAndStoreTests: XCTestCase {
    private func loadSharedFixtures() throws -> CoreJSON {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PersonalInbox/contract-fixtures-v1.json")
        return try CoreJSON.parse(Data(contentsOf: url))
    }

    func testValidatesSharedSyntheticFixturesAndMatchesCrossClientCanonicalDigest() throws {
        let fixtures = try loadSharedFixtures()
        let validJson = try XCTUnwrap(fixtures["valid_proposal"])
        let valid = try PersonalInboxProtocol.validateProposalJSON(validJson)
        XCTAssertEqual(valid.options.count, 3)
        XCTAssertTrue(valid.options[0].isRecommendation)
        XCTAssertTrue(valid.options[2].isChatHandoff)
        XCTAssertEqual(valid.contentSha256, "bc43dc297dd81bca1a7c9a6efba7374f433f370305ce388e08657644f45d0298")

        // Reversed input option order must produce the exact same canonical SHA-256 digest
        var reversedFields = try XCTUnwrap(validJson.fields)
        let origOpts = try XCTUnwrap(reversedFields["options"]?.values)
        reversedFields["options"] = .array(Array(origOpts.reversed()))
        let validReversed = try PersonalInboxProtocol.validateProposalJSON(.object(reversedFields))
        XCTAssertEqual(validReversed.contentSha256, valid.contentSha256)
    }

    func testRejectsAllInvalidSharedFixtureCasesExplicitly() throws {
        let fixtures = try loadSharedFixtures()
        let validBase = try XCTUnwrap(fixtures["valid_proposal"]?.fields)
        let invalidCases = try XCTUnwrap(fixtures["invalid_proposals"]?.values)
        XCTAssertEqual(invalidCases.count, 4)

        for item in invalidCases {
            let caseName = try XCTUnwrap(item["case"]?.text)
            let expected = try XCTUnwrap(item["expected_error"]?.text)
            var opts = try XCTUnwrap(validBase["options"]?.values)
            var candidate = validBase
            if caseName == "missing_chat_handoff_option" {
                candidate["options"] = .array(opts.filter { $0["is_chat_handoff"]?.flag != true })
            } else {
                var first = try XCTUnwrap(opts[0].fields)
                for (k, v) in try XCTUnwrap(item["option_patch"]?.fields) {
                    first[k] = v
                }
                opts[0] = .object(first)
                candidate["options"] = .array(opts)
            }
            do {
                _ = try PersonalInboxProtocol.validateProposalJSON(.object(candidate))
                XCTFail("Expected \(expected) for \(caseName)")
            } catch let error as PersonalInboxValidationError {
                XCTAssertEqual(error.code, expected, "Mismatch for case \(caseName)")
            }
        }
    }

    func testAuthoritativeProvenanceRejectsSpoofedContributorStaleAssignmentAndTamperedDigest() throws {
        let fixtures = try loadSharedFixtures()
        let ids = try XCTUnwrap(fixtures["canonical_ids"])
        let cosNpub = try XCTUnwrap(ids["cos_npub"]?.text)
        let ownerNpub = try XCTUnwrap(ids["owner_npub"]?.text)
        let rogueNpub = try XCTUnwrap(NostrKeys.npub(publicKeyHex: String(repeating: "11", count: 32)))
        let validated = try PersonalInboxProtocol.validateProposalJSON(try XCTUnwrap(fixtures["valid_proposal"]))

        let binding = PersonalInboxBinding(
            id: "b1", workspaceId: "w1", channelId: "c1", ownerActorId: "a-owner", ownerNpub: ownerNpub,
            inboxScopeId: "s1", assignedCosActorId: "a-rick", assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick",
            assignmentRevision: 2, runtimeKind: "autopilot", skillVersion: personalInboxSkillVersion,
            contractVersion: 1, provisioningState: "active", rowVersion: 2
        )
        let capture = PersonalInboxCapture(
            id: validated.captureItemId, workspaceId: "w1", channelId: "c1",
            sourceMessageId: validated.sourceMessageId, sourceThreadId: "t1",
            sourceRowVersion: 1, capturedAt: "2026-12-07T03:00:00Z", processingGeneration: 1,
            disposition: "active", activeProposalId: nil, activeSelectionId: nil,
            activeHandoffId: nil, processedAt: nil, rowVersion: 1
        )
        let members = ["a-rick": cosNpub, "a-rogue": rogueNpub]

        func proposal(
            creator: String = "a-rick",
            preparingNpub: String = cosNpub,
            assignmentRev: Int64 = 2,
            sourceRowVer: Int64 = 1,
            digestOverride: String? = nil
        ) -> PersonalInboxProposal {
            let base = PersonalInboxProposal(
                id: "p1", workspaceId: "w1", captureItemId: validated.captureItemId,
                processingGeneration: 1, sourceMessageId: validated.sourceMessageId,
                sourceRowVersion: sourceRowVer, assignmentRevision: assignmentRev,
                createdByActorId: creator, preparingActorNpub: preparingNpub,
                contractVersion: 1, skillVersion: personalInboxSkillVersion,
                interpretation: validated.interpretation, commentaryMessageId: nil,
                topicsEvidenceJson: validated.topicsEvidenceJson, coverageGapsJson: validated.coverageGapsJson,
                contentSha256: "", options: validated.options
            )
            let digest = digestOverride ?? PersonalInboxProtocol.canonicalProposalDigest(base)
            return PersonalInboxProposal(
                id: base.id, workspaceId: base.workspaceId, captureItemId: base.captureItemId,
                processingGeneration: base.processingGeneration, sourceMessageId: base.sourceMessageId,
                sourceRowVersion: base.sourceRowVersion, assignmentRevision: base.assignmentRevision,
                createdByActorId: base.createdByActorId, preparingActorNpub: base.preparingActorNpub,
                contractVersion: base.contractVersion, skillVersion: base.skillVersion,
                interpretation: base.interpretation, commentaryMessageId: base.commentaryMessageId,
                topicsEvidenceJson: base.topicsEvidenceJson, coverageGapsJson: base.coverageGapsJson,
                contentSha256: digest, options: base.options
            )
        }

        XCTAssertTrue(PersonalInboxProtocol.isTrustedProposal(proposal(), binding: binding, capture: capture, memberNpubsByActorId: members))
        XCTAssertFalse(PersonalInboxProtocol.isTrustedProposal(proposal(creator: "a-rogue"), binding: binding, capture: capture, memberNpubsByActorId: members))
        XCTAssertFalse(PersonalInboxProtocol.isTrustedProposal(proposal(assignmentRev: 1), binding: binding, capture: capture, memberNpubsByActorId: members))
        XCTAssertFalse(PersonalInboxProtocol.isTrustedProposal(proposal(sourceRowVer: 2), binding: binding, capture: capture, memberNpubsByActorId: members))
        XCTAssertFalse(PersonalInboxProtocol.isTrustedProposal(proposal(digestOverride: String(repeating: "0", count: 64)), binding: binding, capture: capture, memberNpubsByActorId: members))
    }

    func testSqlitePersistenceSurvivesReopenPreservesFifoFencesSelectionIsolatesWorkspacesAndSearchesProcessed() async throws {
        let dir = temporaryDirectory()
        let ws = "11111111-1111-4111-8111-111111111111"
        let otherWs = "99999999-9999-4999-8999-999999999999"
        let fixtures = try loadSharedFixtures()
        let ids = try XCTUnwrap(fixtures["canonical_ids"])
        let appNpub = try XCTUnwrap(ids["app_npub"]?.text)
        let cosNpub = try XCTUnwrap(ids["cos_npub"]?.text)
        let ownerNpub = try XCTUnwrap(ids["owner_npub"]?.text)
        let keys = try PersonalInboxKeys(workspaceId: ws, appNpub: appNpub, ownerNpub: ownerNpub)
        let otherKeys = try PersonalInboxKeys(workspaceId: otherWs, appNpub: appNpub, ownerNpub: ownerNpub)
        let ch = keys.channelId

        do {
            let store1 = try LocalStore(directory: dir)
            try await store1.writer.upsertPersonalInboxRow(workspaceId: ws, table: "inbox_bindings", row: .object([
                "id": .string(keys.bindingId),
                "container_id": .string(ch),
                "owner_actor_id": .string("a-owner"),
                "owner_npub": .string(ownerNpub),
                "assigned_cos_actor_id": .string("a-rick"),
                "assigned_cos_npub": .string(cosNpub),
                "assigned_cos_display_name": .string("Rick"),
                "assignment_revision": .string("1"),
                "runtime_kind": .string("autopilot"),
                "provisioning_state": .string("active"),
                "row_version": .string("1"),
            ]))

            let fifoCases = try XCTUnwrap(fixtures["fifo_ordering_cases"]?.values)
            for item in fifoCases.reversed() {
                let id = try XCTUnwrap(item["id"]?.text)
                let ts = try XCTUnwrap(item["captured_at"]?.text)
                try await store1.writer.enqueuePersonalInboxCapture(
                    workspaceId: ws, channelId: ch, captureId: id,
                    messageId: "msg-\(id)", threadId: "thr-\(id)", operationId: "op-\(id)",
                    body: "Thought for \(id)", attachmentsJson: "[]", payloadJson: "{}", capturedAt: ts
                )
            }

            // Enqueue another workspace's capture to verify cross-workspace isolation
            try await store1.writer.enqueuePersonalInboxCapture(
                workspaceId: otherWs, channelId: otherKeys.channelId,
                captureId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
                messageId: "msg-other", threadId: "thr-other", operationId: "op-other",
                body: "Other workspace thought", attachmentsJson: "[]", payloadJson: "{}",
                capturedAt: "2026-10-01T00:00:00Z"
            )

            // Local selection fencing: first enqueue succeeds, duplicate tap on same generation fails
            let firstId = try XCTUnwrap(fifoCases[0]["id"]?.text)
            let fencedFirst = try await store1.writer.enqueuePersonalInboxSelection(
                workspaceId: ws, captureItemId: firstId, processingGeneration: 1, operationId: "sel-op-1", payloadJson: "{}"
            )
            let fencedSecond = try await store1.writer.enqueuePersonalInboxSelection(
                workspaceId: ws, captureItemId: firstId, processingGeneration: 1, operationId: "sel-op-2", payloadJson: "{}"
            )
            XCTAssertTrue(fencedFirst)
            XCTAssertFalse(fencedSecond)
        }

        // Reopen SQLite database (simulating process death & relaunch)
        let store2 = try LocalStore(directory: dir)
        let members = ["a-rick": cosNpub, "a-owner": ownerNpub]
        let nowDate = ISO8601DateFormatter().date(from: "2026-12-07T04:00:00Z")!
        let active = try await store2.reader.personalInboxActiveCards(keys, memberNpubsByActorId: members, now: nowDate)
        XCTAssertEqual(active.count, 4)

        let fifoCases = try XCTUnwrap(fixtures["fifo_ordering_cases"]?.values)
        let expectedOrder = fifoCases
            .sorted { ($0["expected_rank"]?.number ?? 0) < ($1["expected_rank"]?.number ?? 0) }
            .compactMap { $0["id"]?.text }
        XCTAssertEqual(active.map { $0.capture.id }, expectedOrder)
        XCTAssertEqual(active[0].preparationState, .submitting)
        XCTAssertTrue(active[0].isPendingOffline)
        let pendingOutbox = try await store2.reader.pendingPersonalInboxOutbox(workspaceId: ws)
        XCTAssertEqual(pendingOutbox.count, 5)

        // A readable foreign binding (another member's canonical Inbox, newer row version) and a capture in a channel
        // other than this viewer's canonical Inbox never enter this viewer's Inbox.
        let foreignKeys = try PersonalInboxKeys(workspaceId: ws, appNpub: appNpub, ownerNpub: cosNpub)
        try await store2.writer.upsertPersonalInboxRow(workspaceId: ws, table: "inbox_bindings", row: .object([
            "id": .string(foreignKeys.bindingId), "container_id": .string(foreignKeys.channelId), "owner_actor_id": .string("a-owner"),
            "owner_npub": .string(ownerNpub), "assignment_revision": .string("7"), "provisioning_state": .string("unassigned"), "row_version": .string("9"),
        ]))
        try await store2.writer.upsertPersonalInboxRow(workspaceId: ws, table: "capture_items", row: .object([
            "id": .string("cccccccc-cccc-4ccc-8ccc-cccccccccccc"), "container_id": .string(foreignKeys.channelId),
            "source_message_id": .string("msg-foreign"), "source_thread_id": .string("thr-foreign"), "source_row_version": .string("1"),
            "captured_at": .string("2026-01-01T00:00:00Z"), "processing_generation": .string("1"), "disposition": .string("active"), "row_version": .string("1"),
        ]))
        let ownBinding = try await store2.reader.personalInboxBinding(keys)
        XCTAssertEqual(ownBinding?.id, keys.bindingId)
        XCTAssertEqual(ownBinding?.assignedCosNpub, cosNpub)
        let withForeign = try await store2.reader.personalInboxActiveCards(keys, memberNpubsByActorId: members, now: nowDate)
        XCTAssertEqual(withForeign.map(\.capture.id), expectedOrder, "no foreign capture enters this Inbox")

        // Verify cross-workspace isolation
        let otherActive = try await store2.reader.personalInboxActiveCards(otherKeys, memberNpubsByActorId: members, now: nowDate)
        XCTAssertEqual(otherActive.count, 1)
        XCTAssertEqual(otherActive[0].sourceBody, "Other workspace thought")

        // Mark first item processed with selection + handoff and verify Processed local search
        let firstId = expectedOrder[0]
        try await store2.writer.completePersonalInboxOutbox(workspaceId: ws, operationId: "sel-op-1")
        try await store2.writer.upsertPersonalInboxRow(workspaceId: ws, table: "capture_selections", row: .object([
            "id": .string("sel-1"), "container_id": .string(ch), "capture_item_id": .string(firstId),
            "processing_generation": .string("1"), "option_key": .string("opt_1"), "selection_kind": .string("proposal_option"),
            "operation_id": .string("sel-op-1"), "selected_outgoing_body": .string("Ask Rick to draft partner brief"),
            "selected_mentions_json": .string("[]"), "selected_at": .string("2026-12-07T03:20:00Z"), "row_version": .string("1"),
        ]))
        try await store2.writer.upsertPersonalInboxRow(workspaceId: ws, table: "capture_handoffs", row: .object([
            "id": .string("ho-1"), "container_id": .string(ch), "capture_item_id": .string(firstId), "selection_id": .string("sel-1"),
            "operation_id": .string("sel-op-1"), "action_kind": .string("send_channel_message"), "status": .string("confirmed"),
            "destination_channel_id": .string("44444444-4444-4444-8444-444444444444"),
            "destination_thread_id": .string("55555555-5555-4555-8555-555555555555"),
            "destination_label": .string("Strategy / #strategy"), "completed_at": .string("2026-12-07T03:20:00Z"), "row_version": .string("1"),
        ]))
        try await store2.writer.upsertPersonalInboxRow(workspaceId: ws, table: "capture_items", row: .object([
            "id": .string(firstId), "container_id": .string(ch), "source_message_id": .string("msg-\(firstId)"),
            "source_thread_id": .string("thr-\(firstId)"), "source_row_version": .string("1"),
            "captured_at": .string(try XCTUnwrap(fifoCases[0]["captured_at"]?.text)),
            "processing_generation": .string("1"), "disposition": .string("processed"),
            "active_selection_id": .string("sel-1"), "active_handoff_id": .string("ho-1"),
            "processed_at": .string("2026-12-07T03:20:00Z"), "row_version": .string("1"),
        ]))

        let processed = try await store2.reader.personalInboxProcessedCards(keys, memberNpubsByActorId: members, queryText: "strategy", now: nowDate)
        XCTAssertEqual(processed.count, 1)
        XCTAssertEqual(processed[0].handoff?.destinationLabel, "Strategy / #strategy")
        XCTAssertEqual(processed[0].selection?.selectedOutgoingBody, "Ask Rick to draft partner brief")
        let remainingActive = try await store2.reader.personalInboxActiveCards(keys, memberNpubsByActorId: members, now: nowDate)
        XCTAssertEqual(remainingActive.count, 3)

        // Canonical IDs are deterministic & isolated across users and workspaces
        let scopeA = try CoreCanonicalIds.personalInboxScope(workspace: ws, app: appNpub)
        let scopeB = try CoreCanonicalIds.personalInboxScope(workspace: otherWs, app: appNpub)
        let chA = try CoreCanonicalIds.personalInboxChannel(workspace: ws, app: appNpub, ownerNpub: ownerNpub)
        let chB = try CoreCanonicalIds.personalInboxChannel(workspace: ws, app: appNpub, ownerNpub: cosNpub)
        XCTAssertNotEqual(scopeA, scopeB)
        XCTAssertNotEqual(chA, chB)
        XCTAssertEqual(chA, try CoreCanonicalIds.personalInboxChannel(workspace: ws, app: appNpub, ownerNpub: ownerNpub))
    }

    func testSidebarNavigationHidesOnlyTheCanonicalInboxScopeAndItsChannels() throws {
        let canonical = try CoreCanonicalIds.personalInboxScope(workspace: Fixtures.workspaceId, app: try CoreApplicationSchema.bundled().appNpub)
        let normalScope = try ScopeRecord(raw: Fixtures.json(["id": Fixtures.scopeA, "workspace_id": Fixtures.workspaceId, "name": "Strategy", "kind": "project", "row_version": 1, "updated_at": "2026-12-07T00:00:00Z"]))
        let inboxScope = try ScopeRecord(raw: Fixtures.json(["id": canonical, "workspace_id": Fixtures.workspaceId, "name": "Inbox", "kind": "custom", "row_version": 1, "updated_at": "2026-12-07T00:00:00Z"]))
        // A scope merely named Inbox, even with system-looking metadata, is ordinary navigation.
        let decoyId = "55555555-5555-4555-8555-555555555555"
        let decoyScope = try ScopeRecord(raw: Fixtures.json([
            "id": decoyId, "workspace_id": Fixtures.workspaceId, "name": "Inbox", "kind": "custom",
            "metadata": ["system_key": "ambulando.inbox.scope", "personal_inbox": ["schema_version": 1, "kind": "scope"]],
            "row_version": 1, "updated_at": "2026-12-07T00:00:00Z",
        ]))
        let inboxChannel = try ChannelRecord(raw: Fixtures.json(["id": "66666666-6666-4666-8666-666666666666", "workspace_id": Fixtures.workspaceId,
            "scope_id": canonical, "name": TestKeys.npub, "kind": "system", "row_version": 1, "updated_at": "2026-12-07T00:00:00Z"]))
        let normalChannel = try ChannelRecord(raw: Fixtures.json(["id": Fixtures.channel1, "workspace_id": Fixtures.workspaceId, "scope_id": Fixtures.scopeA,
            "name": "strategy", "kind": "channel", "row_version": 1, "updated_at": "2026-12-07T00:00:00Z"]))
        let decoyChannel = try ChannelRecord(raw: Fixtures.json(["id": "77777777-7777-4777-8777-777777777777", "workspace_id": Fixtures.workspaceId,
            "scope_id": decoyId, "name": "general", "kind": "channel", "row_version": 1, "updated_at": "2026-12-07T00:00:00Z"]))
        let groups = SidebarNavigation.groups(scopes: [normalScope, inboxScope, decoyScope], channels: [normalChannel, inboxChannel, decoyChannel], personalOrder: [])
        XCTAssertEqual(Set(groups.map(\.id)), [Fixtures.scopeA, decoyId])
        XCTAssertEqual(Set(groups.flatMap(\.channels).map(\.id)), [Fixtures.channel1, decoyChannel.id])
    }

    func testRuntimeConnectedRequiresVerifiedRosterForTheAssignedAgentInTheInboxChannel() throws {
        let fixtures = try loadSharedFixtures()
        let ids = try XCTUnwrap(fixtures["canonical_ids"])
        let appNpub = try XCTUnwrap(ids["app_npub"]?.text), cosNpub = try XCTUnwrap(ids["cos_npub"]?.text), ownerNpub = try XCTUnwrap(ids["owner_npub"]?.text)
        let ws = "11111111-1111-4111-8111-111111111111"
        let keys = try PersonalInboxKeys(workspaceId: ws, appNpub: appNpub, ownerNpub: ownerNpub)
        let binding = PersonalInboxBinding(id: keys.bindingId, workspaceId: ws, channelId: keys.channelId, ownerActorId: "a-owner", ownerNpub: ownerNpub,
            inboxScopeId: keys.scopeId, assignedCosActorId: "a-rick", assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", assignmentRevision: 1,
            runtimeKind: "autopilot", skillVersion: personalInboxSkillVersion, contractVersion: 1, provisioningState: "active", rowVersion: 1)
        func agent(channel: String = keys.channelId, npub: String = cosNpub, producer: Bool = true, verified: Bool = true, archived: Bool = false) throws -> WorkspaceAgentRecord {
            var raw: [String: Any] = ["id": UUID().uuidString.lowercased(), "workspace_id": ws, "agent_npub": npub, "runtime_actor_npub": npub,
                                      "container_id": channel, "fresh_runtime_verified": verified, "row_version": 1]
            if producer { raw["producer_resource_id"] = UUID().uuidString.lowercased() }
            if archived { raw["archived_at"] = "2026-12-07T00:00:00Z" }
            return try WorkspaceAgentRecord(raw: JSONSerialization.data(withJSONObject: raw))
        }
        XCTAssertTrue(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent()]))
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: []), "assignment alone is not an enrolment")
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent(channel: UUID().uuidString.lowercased())]), "enrolled elsewhere")
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent(npub: ownerNpub)]), "another agent")
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent(producer: false)]))
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent(verified: false)]))
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: binding, agents: [try agent(archived: true)]))
        let noRuntime = PersonalInboxBinding(id: binding.id, workspaceId: ws, channelId: binding.channelId, ownerActorId: "a-owner", ownerNpub: ownerNpub,
            inboxScopeId: keys.scopeId, assignedCosActorId: "a-rick", assignedCosNpub: cosNpub, assignedCosDisplayName: "Rick", assignmentRevision: 1,
            runtimeKind: nil, skillVersion: personalInboxSkillVersion, contractVersion: 1, provisioningState: "active", rowVersion: 1)
        XCTAssertFalse(PersonalInboxProtocol.isRuntimeConnected(binding: noRuntime, agents: [try agent()]))
    }
}
