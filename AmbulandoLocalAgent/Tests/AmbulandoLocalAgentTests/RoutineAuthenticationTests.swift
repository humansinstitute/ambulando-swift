import CryptoKit
import Foundation
import Testing
@testable import AmbulandoLocalAgent

#if DEBUG
private func id(_ n: Int) -> String {
    String(repeating: String(n), count: 8) + "-0000-0000-0000-000000000000"
}

private func sign(_ template: NostrEventTemplate, _ n: UInt8) throws -> NostrEvent {
    try NostrSerialization.sign(template: template, secretScalar: Data(repeating: n, count: 32))
}

// Fixture for the existing 6f32008 contract only.
private struct Device: InstallationProver {
    var key: UInt8 = 5
    var corrupt = false
    func prove(_ challenge: InstallationChallenge) throws -> NostrEvent {
        try sign(.init(kind: 27236, tags: [], content: corrupt ? "changed" : challenge.commitment,
                       createdAt: challenge.timestamp), key)
    }
}

private struct P256Probe: InstallationProver {
    private let key = P256.Signing.PrivateKey()
    var verifier: P256.Signing.PublicKey { key.publicKey }
    func prove(_ challenge: InstallationChallenge) throws -> P256.Signing.ECDSASignature {
        try key.signature(for: Data(challenge.commitment.utf8))
    }
}

struct RoutineAuthenticationTests {
    typealias Head = RoutineAuthority.Head
    private let ready = Head.ready(previous: id(9))
    private let lease = Head.leased(previous: id(9), occurrence: id(8), expires: 1120)

    private func scope(channel: String = id(2), executor: UInt8 = 4) throws -> RoutineAuthority {
        func npub(_ n: UInt8) throws -> String {
            let event = try sign(.init(kind: 1, tags: [], content: ""), n)
            return try #require(NostrKeys.npub(publicKeyHex: event.pubkey))
        }
        return try .init(origin: "https://tower.invalid", service: npub(1), workspace: id(1),
                         app: npub(2), channel: channel, owner: npub(3), executor: npub(executor),
                         installation: NostrKeys.publicKeyHex(npub: npub(5))!,
                         routine: id(3), binding: id(4), decision: id(5), edition: id(6),
                         grant: id(7), snapshot: String(repeating: "a", count: 64))
    }

    private func attempt(_ auth: RoutineAuthentication, _ s: RoutineAuthority,
                         operation: RoutineOperation = .claim, occurrence: String = id(8),
                         device: Device = Device(), actor: UInt8 = 4, time: Int64 = 1000,
                         head: () -> Head) throws -> RoutineAuthorization {
        try auth.authorize(operation, occurrence: occurrence, requested: s, installation: device,
                           executor: { try sign($0, actor) }, currentHead: head, now: { time })
    }

    @Test func signedBytesAndReplay() throws {
        let s = try scope()
        let auth = RoutineAuthentication.offline(scope: s, head: ready)
        let request = try attempt(auth, s) { ready }
        let bytes = try #require(Data(base64Encoded: String(request.authorization.dropFirst(6))))
        let outer = try JSONDecoder().decode(NostrEvent.self, from: bytes)
        struct Body: Decodable { let intent: [String: String]; let proof: NostrEvent }
        let body = try JSONDecoder().decode(Body.self, from: request.body)
        #expect(NostrSerialization.verify(body.proof))
        #expect(NostrSerialization.verify(outer))
        // Independent nostr-tools / Node nativeDigest vector.
        #expect(body.proof.content == "08a3acd576bd229969a248d723365fe39f921b2dce6827be4feb53f2cceea01c")
        #expect(body.intent["version_id"] == s.edition)
        #expect(outer.pubkey != body.proof.pubkey)
        #expect(outer.tags == [["u", "https://tower.invalid/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution"],
                               ["method", "POST"], ["payload", SHA256Hex.of(request.body)]])
        #expect(throws: RoutineAuthentication.Failure.self) { try attempt(auth, s) { ready } }
    }

    @Test func deniesScopeSubstitutionTamperingAndOwner() throws {
        let s = try scope()
        func fresh() -> RoutineAuthentication { .offline(scope: s, head: ready) }
        #expect(throws: Error.self) { try attempt(fresh(), scope(channel: id(1))) { ready } }
        #expect(throws: Error.self) { try attempt(fresh(), s, device: Device(key: 4)) { ready } }
        #expect(throws: Error.self) { try attempt(fresh(), s, device: Device(corrupt: true)) { ready } }
        #expect(throws: Error.self) { try attempt(fresh(), s, actor: 3) { ready } }
        let owner = try scope(executor: 3)
        #expect(throws: Error.self) { try attempt(.offline(scope: owner, head: ready), owner, actor: 3) { ready } }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .renew) { ready } }
        let url = try #require(URL(string: "\(s.origin)/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution"))
        let policy = AgentSigningPolicy(allowedNStackOrigins: [s.origin], allowedWorkspaces: [s.workspace])
        #expect(throws: Error.self) { try policy.verifyNStackRequest(url: url, method: "POST") }
    }

    @Test func leaseAndAuthorityChanges() throws {
        let s = try scope()
        func fresh() -> RoutineAuthentication { .offline(scope: s, head: lease) }
        _ = try attempt(fresh(), s, operation: .renew) { lease }
        _ = try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot)) { lease }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .renew, time: 1120) { lease } }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .renew, occurrence: id(7)) { lease } }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .complete(resultSHA256: "")) { lease } }
        for end in [Head.cancelled, .revoked, ready] {
            var reads = 0
            #expect(throws: RoutineAuthentication.Failure.self) {
                try attempt(fresh(), s, operation: .renew) {
                    reads += 1
                    return reads == 4 ? end : lease
                }
            }
            #expect(reads == 4)
        }
    }

    @Test func proofAgesOutWhileSigning() throws {
        let s = try scope()
        let auth = RoutineAuthentication.offline(scope: s, head: ready)
        var now: Int64 = 1000
        #expect(throws: RoutineAuthentication.Failure.self) {
            try auth.authorize(.claim, occurrence: id(8), requested: s, installation: Device(),
                               executor: { template in
                                   now += 61
                                   return try sign(template, 4)
                               }, currentHead: { ready }, now: { now })
        }
    }

    @Test func cancelledTaskDoesNotSign() async throws {
        let s = try scope()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let auth = RoutineAuthentication.offline(scope: s, head: ready)
            return try attempt(auth, s) { ready }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func detachedP256ExperimentOnly() throws {
        let probe = P256Probe()
        let challenge = InstallationChallenge(commitment: SHA256Hex.of("synthetic"), timestamp: 1000)
        let signature = try probe.prove(challenge)
        #expect(probe.verifier.isValidSignature(signature, for: Data(challenge.commitment.utf8)))
        #expect(!probe.verifier.isValidSignature(signature, for: Data("changed".utf8)))
        #expect(!P256Probe().verifier.isValidSignature(signature, for: Data(challenge.commitment.utf8)))
    }
}
#endif
