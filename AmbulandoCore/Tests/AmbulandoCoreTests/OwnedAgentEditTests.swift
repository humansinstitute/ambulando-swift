import XCTest
@testable import AmbulandoCore

final class OwnedAgentEditTests: XCTestCase {
    func testOfflineDraft() async throws {
        let identity = try await makeIdentity()
        let owner = try await identity.publicKeyHex()
        let host = String(repeating: "1", count: 64)
        let agent = String(repeating: "2", count: 64)
        let base = String(repeating: "3", count: 64)
        let draft = OwnedAgentEdit(host: host, agent: agent, revision: base, name: "PrivateName",
                                   displayName: "", about: "", instructions: "PrivateInstructions")
        let signed = try await draft.seal(identity: identity, owner: owner)
        let bytes = try JSONEncoder().encode(signed)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Private"))
        let event = try JSONDecoder().decode(NostrEvent.self, from: bytes)
        func open(_ account: String, _ target: String, _ key: String, _ revision: String) async throws -> OwnedAgentEdit {
            try await OwnedAgentEdit.open(identity: identity, owner: account, event: event,
                                          host: target, agent: key, revision: revision)
        }
        let restored = try await open(owner, host, agent, base)
        XCTAssertEqual(restored.instructions, draft.instructions)
        do { _ = try await open(owner, host, agent, host); XCTFail() } catch OwnedAgentEdit.Failure.conflict {}
        for (account, target, key) in [(agent, host, agent), (owner, agent, agent), (owner, host, host)] {
            do { _ = try await open(account, target, key, base); XCTFail() } catch OwnedAgentEdit.Failure.invalid {}
        }
        await identity.lock()
        do { _ = try await open(owner, host, agent, base); XCTFail() } catch IdentityError.locked {}
    }
}
