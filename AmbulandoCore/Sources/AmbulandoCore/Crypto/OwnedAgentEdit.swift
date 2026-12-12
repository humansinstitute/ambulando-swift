import Foundation

/// Private, signed draft only. The host must supply an independently authenticated
/// target and compare the revision again in the transaction that applies the edit.
struct OwnedAgentEdit: Sendable {
    enum Failure: Error { case invalid, conflict }
    // Internal signature domain outside relay and NIP-07 event kinds. Never publish.
    private static let kind = 0x414d42
    private static let purpose = "org.ambulando.agent-edit.v1"
    private static let tags = [["protocol", purpose]]

    let host: String
    let agent: String
    let revision: String
    let name: String
    let displayName: String
    let about: String
    let instructions: String

    private func validate() throws {
        for key in [host, agent, revision] {
            guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw Failure.invalid }
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
        for (field, limit) in zip([name, displayName, about, instructions], [2048, 2048, 4096, 16384]) {
            guard field.utf8.count <= limit, !field.utf8.contains(0) else { throw Failure.invalid }
        }
    }

    func seal(identity: IdentityService, owner: String) async throws -> NostrEvent {
        try validate()
        let bytes = try JSONEncoder().encode([Self.purpose, host, agent, revision, name, displayName, about, instructions])
        let ciphertext = try await identity.nip44(.encrypt(peer: owner, plaintext: String(decoding: bytes, as: UTF8.self)),
                                                  expectedPublicKey: owner)
        return try await identity.signForBrowser(.init(kind: Self.kind, tags: Self.tags, content: ciphertext),
                                                 expectedPublicKey: owner)
    }

    static func open(identity: IdentityService, owner: String, event: NostrEvent,
                     host: String, agent: String, revision: String) async throws -> Self {
        guard event.kind == kind, event.tags == tags, event.pubkey == owner,
              event.content.utf8.count <= 87472, SignatureVerifier.verify(event) else { throw Failure.invalid }
        let body = try await identity.nip44(.decrypt(peer: owner, payload: event.content), expectedPublicKey: owner)
        let fields = try JSONDecoder().decode([String].self, from: Data(body.utf8))
        guard fields.count == 8, fields[0] == purpose, fields[1] == host, fields[2] == agent else { throw Failure.invalid }
        guard fields[3] == revision else { throw Failure.conflict }
        let draft = Self(host: host, agent: agent, revision: revision, name: fields[4], displayName: fields[5],
                         about: fields[6], instructions: fields[7])
        try draft.validate()
        return draft
    }
}
