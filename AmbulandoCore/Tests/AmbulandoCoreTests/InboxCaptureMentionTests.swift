import Foundation
import XCTest
@testable import AmbulandoCore

/// Quick Capture tagging: picked references persist as canonical tokens in the signed body and the durable outbox payload,
/// while the structured routing list stays the bound Chief of Staff alone.
final class InboxCaptureMentionTests: XCTestCase {
    private let cos = "npub1llwrq3rtah3rg3r2dyfyht55ek7aa0ey7z47ujju407pzfp38shqa7zcvr"
    private let other = "npub1hd37reqgfcnz3pvzj4grknd2nkzc94p9ercmunrxx22razr2rfxsw6dns5"

    func testPickedReferencesOfEveryKindBecomeCanonicalTokensAndOnlyCosIsRouted() throws {
        let picks = [
            Mention(type: .agent, npub: other, label: "Scout"), Mention(type: .person, npub: cos, label: "Ann"),
            Mention(type: .doc, npub: "doc-1", label: "Plan"), Mention(type: .task, npub: "task-1", label: "Fix it"),
            Mention(type: .chat, npub: "chan#msg", label: "Thread"), Mention(type: .channel, npub: "chan-1", label: "General"),
            Mention(type: .scope, npub: "scope-1", label: "Home"), Mention(type: .file, npub: "file-1", label: "a.png"),
        ]
        let text = "Ask " + picks.map(\.visible).joined(separator: " ")
        let canonical = MentionCodec.encode(text: text, selected: picks).body
        for pick in picks { XCTAssertTrue(canonical.contains(pick.token), pick.token) }

        let built = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: canonical, cosNpub: cos, cosDisplayName: "Rick")
        XCTAssertEqual(built.mentions, [PersonalInboxMention(type: "agent", npub: cos, label: "Rick")])
        XCTAssertEqual(PersonalInboxProtocol.contextAgents(inBody: canonical, cosNpub: cos).map(\.npub), [other])
        XCTAssertEqual(PersonalInboxProtocol.captureReferences(inBody: canonical).count, picks.count)
    }

    func testManualCanonicalTokenWorksAsInChatAndPlainAtNameNeverRoutes() throws {
        let manual = "@[Scout](mention:agent:\(other)) look at this"
        XCTAssertEqual(PersonalInboxProtocol.captureReferences(inBody: manual).map(\.npub), [other])
        let plain = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: "ask @Scout", cosNpub: cos, cosDisplayName: "Rick")
        XCTAssertEqual(plain.mentions.map(\.npub), [cos])
        XCTAssertTrue(PersonalInboxProtocol.captureReferences(inBody: "ask @Scout").isEmpty)
    }

    func testChiefOfStaffTaggedByHandIsNotTaggedTwice() {
        let body = "@[Boss](mention:agent:\(cos)) plan my week"
        let built = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: body, cosNpub: cos, cosDisplayName: "Rick")
        XCTAssertEqual(built.body, body)
        XCTAssertEqual(built.mentions, [PersonalInboxMention(type: "agent", npub: cos, label: "Boss")])
    }

    func testManualAlternateLabelMatchesStructuredMentionAndLeavesBodyUnchanged() {
        let body = "Hey @[Boss](mention:agent:\(cos)) and @[Scout](mention:agent:\(other)) plan my week"
        let built = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: "  \(body)\n", cosNpub: cos, cosDisplayName: "Rick")
        XCTAssertEqual(built.body, body)
        XCTAssertEqual(built.mentions, [PersonalInboxMention(type: "agent", npub: cos, label: "Boss")])
        // Every structured mention's label equals a visible canonical token, the host's source-check rule; Scout is context only.
        let visible = Set(MentionRanking.mentions(inBody: built.body).map { "\($0.npub)|\($0.label)" })
        XCTAssertTrue(built.mentions.allSatisfy { visible.contains("\($0.npub)|\($0.label)") })
        XCTAssertEqual(PersonalInboxProtocol.contextAgents(inBody: built.body, cosNpub: cos).map(\.npub), [other])
        // Untagged text still gets the assigned label, also consistent.
        let auto = PersonalInboxProtocol.buildCaptureMessagePayload(rawText: "hi", cosNpub: cos, cosDisplayName: "Rick")
        XCTAssertEqual(auto.body, "@[Rick](mention:agent:\(cos)) hi")
        XCTAssertEqual(auto.mentions.map(\.label), ["Rick"])
    }

    func testOutboxPayloadCarriesCanonicalTextAndDerivedReferences() throws {
        let doc = Mention(type: .doc, npub: "doc-1", label: "Plan")
        let canonical = MentionCodec.encode(text: "Read \(doc.visible)", selected: [doc]).body
        let json = try PersonalInboxProtocol.captureOutboxPayload(canonicalText: canonical, operationId: "op-1", capturedAt: "2026-12-08T00:00:00Z")
        let parsed = try CoreJSON.parse(Data(json.utf8))
        XCTAssertEqual(parsed["raw_text"]?.text, canonical)
        let refs = try XCTUnwrap(parsed["references"]?.values)
        XCTAssertEqual(refs.count, 1)
        XCTAssertEqual(refs[0]["type"]?.text, "doc")
        XCTAssertEqual(refs[0]["id"]?.text, "doc-1")
        // No picks: the payload shape the engines already read is unchanged apart from an empty list.
        let bare = try CoreJSON.parse(Data(PersonalInboxProtocol.captureOutboxPayload(canonicalText: "hi", operationId: "o", capturedAt: "t").utf8))
        XCTAssertEqual(bare["raw_text"]?.text, "hi")
        XCTAssertEqual(bare["references"]?.values?.count, 0)
    }
}
