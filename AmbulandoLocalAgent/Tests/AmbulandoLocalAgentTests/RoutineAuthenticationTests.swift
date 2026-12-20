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

private struct Device: InstallationProver {
    var key: UInt8 = 5
    var corrupt = false
    var signer: P256.Signing.PrivateKey {
        get throws { try .init(rawRepresentation: Data(repeating: key, count: 32)) }
    }
    func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void = {}) throws -> Data {
        try signer.signature(for: corrupt ? Data() : challenge.message).derRepresentation
    }
}

struct RoutineAuthenticationTests {
    typealias Head = RoutineAuthority.Head
    private let ready = Head.ready(previous: id(9))
    private let startEvent = Head.started(previous: id(9), occurrence: id(8))

    private func scope(channel: String = id(2), executor: UInt8 = 4, suite: String = InstallationChallenge.suite,
                       point: Data? = nil, fingerprint: String? = nil) throws -> RoutineAuthority {
        func npub(_ n: UInt8) throws -> String {
            let event = try sign(.init(kind: 1, tags: [], content: ""), n)
            return try #require(NostrKeys.npub(publicKeyHex: event.pubkey))
        }
        let raw = try point ?? Device().signer.publicKey.x963Representation
        return try .init(origin: "https://tower.invalid", service: npub(1), workspace: id(1),
                         app: npub(2), channel: channel, owner: npub(3), executor: npub(executor),
                         installation: raw.hexString, suite: suite, fingerprint: fingerprint ?? SHA256Hex.of(raw),
                         routine: id(3), binding: id(4), decision: id(5), edition: id(6),
                         grant: id(7), snapshot: String(repeating: "a", count: 64))
    }

    private func attempt(_ auth: RoutineAuthentication, _ s: RoutineAuthority,
                         operation: RoutineOperation = .claim, occurrence: String = id(8),
                         device: Device = Device(), actor: UInt8 = 4, time: Int64 = 1000,
                         head: () -> Head) throws -> RoutineAuthorization {
        try auth.authorize(operation, occurrence: occurrence, requested: s, installation: device,
                           executor: { try sign($0, actor) },
                           consent: { .init(scope: s, operation: operation, occurrence: occurrence) },
                           currentHead: head, now: { time })
    }

    @Test func upgradeAdoptsExistingInstallationAndRejectsKeyLoss() throws {
        let store = InMemorySecretStore()
        let service = KeychainLocalAgentSecretStore.identityService
        let account = "routine-installation-v1"
        let original = try LocalAgentIdentity.loadOrCreate(secretStore: store, account: account)
        let old = try RoutineMachine(store: store)
        #expect(old.publicKey == original.publicKeyHex)
        #expect(throws: Error.self) { try RoutineMachine.replaceMissing(in: store, revoked: old.fingerprint) }
        try store.delete(service: service, account: account)
        #expect(throws: Error.self) { try RoutineMachine(store: store) }
        #expect(try store.read(service: service, account: account) == nil)
        #expect(try RoutineMachine.missingFingerprint(in: store) == old.fingerprint)
        #expect(throws: Error.self) { try RoutineMachine.replaceMissing(in: store, revoked: "different") }
        let replacement = try RoutineMachine.replaceMissing(in: store, revoked: old.fingerprint)
        #expect(replacement.publicKey != old.publicKey)
        #expect(try RoutineMachine(store: store).publicKey == replacement.publicKey)
        try store.delete(service: service, account: account)
        _ = try LocalAgentIdentity.loadOrCreate(secretStore: store, account: account)
        #expect(throws: Error.self) { try RoutineMachine.replaceMissing(in: store, revoked: replacement.fingerprint) }
        #expect(throws: Error.self) { try RoutineMachine(store: store) }
    }

    @Test func workspaceDeviceProofBindsNonceScopeAndEveryTransition() throws {
        let store = InMemorySecretStore()
        let machine = try RoutineMachine(store: store)
        let point = try #require(Data(hexString: machine.publicKey))
        var s = try scope(suite: RoutineMachine.suite, point: point)
        #expect(throws: Error.self) { try machine.request(.discover, scope: s) }
        s.workspaceDevice = true
        let device = try #require(NostrKeys.npub(publicKeyHex: machine.publicKey))
        let challenge = String(repeating: "b", count: 64)
        let enrollment = WorkspaceDeviceEnrollment(service: s.service, workspace: s.workspace, app: s.app,
            signer: s.owner, name: "Desk Mac", fingerprint: machine.fingerprint, nonce: challenge)
        func verify(_ data: Data, signer: String) throws -> RoutineObject {
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? RoutineObject)
            let intent = try #require(fields["intent"] as? RoutineObject)
            let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: fields["proof"]!))
            #expect(event.pubkey == machine.publicKey && event.kind == 27236 && event.tags.isEmpty)
            #expect(NostrSerialization.verify(event))
            let domain = intent["path"] == nil ? "nstack.execution.v1" : "nstack.device.v1"
            let canonical: [Any] = [domain, s.service, s.workspace, s.app, signer, intent]
            let data = try JSONSerialization.data(withJSONObject: canonical, options: [.sortedKeys, .withoutEscapingSlashes])
            #expect(event.content == SHA256Hex.of(data))
            let other: [Any] = [domain, s.service, id(9), s.app, signer, intent]
            #expect(try event.content != SHA256Hex.of(Data(routineJSON(other).utf8)))
            return intent
        }
        let enroll = try verify(machine.enrollWorkspace(enrollment), signer: s.owner)
        #expect(enroll["nonce"] as? String == challenge)
        #expect(enroll["channel_id"] == nil && enroll["executor_id"] == nil)
        let wrong = try RoutineMachine(store: InMemorySecretStore())
        #expect(throws: Error.self) { try wrong.enrollWorkspace(enrollment) }
        #expect(throws: Error.self) { try wrong.request(.discover, scope: s) }
        var nonces = Set<String>()
        func inspect(_ operation: RoutineMachine.Operation, path: String) throws -> RoutineObject {
            let request = try machine.request(operation, scope: s)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.url?.path == "/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution/device")
            let intent = try verify(#require(request.httpBody), signer: device)
            #expect(intent["path"] as? String == path && intent["binding_id"] as? String == s.binding)
            #expect(intent["manifest_sha256"] as? String == RoutineTool.digest)
            let nonce = try #require(intent["nonce"] as? String)
            #expect(nonce.count == 64 && nonces.insert(nonce).inserted)
            return try #require(intent["body"] as? RoutineObject)
        }
        _ = try inspect(.discover, path: "discover")
        _ = try inspect(.discover, path: "discover")
        _ = try inspect(.query(.binding), path: "execution")
        _ = try inspect(.query(.pending), path: "execution/admission")
        let doc = try inspect(.input(.init(kind: .document, target: id(9), revision: 7)), path: "doc")
        #expect(doc["revision"] as? String == "7" && doc["channel_id"] as? String == s.channel)
        let result = Data(#"{"outputs":{"answer":"HELLO"},"steps":{}}"#.utf8)
        let operations: [(RoutineOperation, Head, Data?)] = [(.claim, ready, nil),
            (.complete(resultSHA256: SHA256Hex.of(result)), startEvent, result)]
        for (operation, head, inline) in operations {
            let auth = try RoutineAuthentication.offline(scope: s, head: head).authorize(operation,
                occurrence: id(8), requested: s, inline: inline, installation: machine,
                executor: { _ in throw RoutineError.unsupportedAuthority },
                consent: { .init(scope: s, operation: operation, occurrence: id(8)) },
                currentHead: { head }, now: { 1000 })
            let body = try inspect(.transition(auth), path: "execution")
            _ = try verify(JSONSerialization.data(withJSONObject: body), signer: device)
            #expect(auth.authorization.isEmpty)
        }
    }

    @Test func machineProofSurvivesRestartAndBindsEachIntent() throws {
        let store = InMemorySecretStore()
        let machine = try RoutineMachine(store: store)
        let key = try #require(Data(hexString: machine.publicKey))
        let s = try scope(suite: RoutineMachine.suite, point: key)
        let restarted = try RoutineMachine(store: store)
        #expect(restarted.publicKey == machine.publicKey)
        let other = try RoutineMachine(store: InMemorySecretStore())
        let enrollment = RoutineEnrollment(service: s.service, workspace: s.workspace, app: s.app,
            signer: s.owner, channel: s.channel, actor: id(8), fingerprint: s.fingerprint)
        #expect(throws: Error.self) { try other.enroll(enrollment) }
        func verify(_ body: Data, signer: String) throws {
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? RoutineObject)
            let intent = try #require(payload["intent"] as? [String: String])
            let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: payload["proof"]!))
            #expect(event.pubkey == machine.publicKey)
            #expect(event.kind == 27236 && event.tags.isEmpty)
            #expect(NostrSerialization.verify(event))
            let canonical: [Any] = ["nstack.execution.v1", s.service, s.workspace, s.app, signer, intent]
            let data = try JSONSerialization.data(withJSONObject: canonical, options: [.sortedKeys, .withoutEscapingSlashes])
            #expect(event.content == SHA256Hex.of(data))
            #expect((intent["device_suite"] != nil) == (intent["action"] == "enroll"))
        }
        try verify(restarted.enroll(enrollment), signer: s.owner)
        let operations: [(RoutineOperation, Head)] = [(.claim, ready),
            (.complete(resultSHA256: String(repeating: "a", count: 64)), startEvent)]
        for (operation, head) in operations {
            func authorize(_ device: RoutineMachine) throws -> Data {
                try RoutineAuthentication.offline(scope: s, head: head).authorize(operation,
                    occurrence: id(8), requested: s, installation: device, executor: { try sign($0, 4) },
                    consent: { .init(scope: s, operation: operation, occurrence: id(8)) },
                    currentHead: { head }, now: { 1000 }).body
            }
            try verify(authorize(restarted), signer: s.executor)
            #expect(throws: Error.self) { try authorize(other) }
        }
    }

    @Test func enrollmentAndInlineCompletion() throws {
        let s = try scope()
        let point = try Device().signer.publicKey.x963Representation
        let enroll = RoutineEnrollment(service: s.service, workspace: s.workspace, app: s.app,
            signer: s.owner, channel: s.channel, actor: id(8), fingerprint: s.fingerprint)
        let body = try enroll.body(point: point) { challenge in
            #expect(challenge.intent["action"] == "enroll")
            #expect(challenge.intent["public_key"] == point.hexString)
            #expect(String(decoding: challenge.message, as: UTF8.self).contains(s.owner))
            return try Device().prove(challenge)
        }
        let wire = try #require(JSONSerialization.jsonObject(with: body) as? RoutineObject)
        #expect((wire["proof"] as? RoutineObject)?["device_suite"] as? String == InstallationChallenge.suite)
        #expect(throws: Error.self) {
            try enroll.body(point: Device(key: 6).signer.publicKey.x963Representation) { _ in Data() }
        }
        let inline = Data(#"{"outputs":{"answer":"HELLO"},"steps":{}}"#.utf8)
        let operation = RoutineOperation.complete(resultSHA256: SHA256Hex.of(inline))
        func submit(_ data: Data) throws -> RoutineAuthorization {
            try RoutineAuthentication.offline(scope: s, head: startEvent).authorize(
                operation, occurrence: id(8), requested: s, inline: data, installation: Device(),
                executor: { try sign($0, 4) },
                consent: { .init(scope: s, operation: operation, occurrence: id(8)) },
                currentHead: { startEvent }, now: { 1000 })
        }
        let completion = try submit(inline)
        let payload = try #require(JSONSerialization.jsonObject(with: completion.body) as? RoutineObject)
        let result = try #require(payload["result"] as? RoutineObject)
        #expect(try Data(routineJSON(result).utf8) == inline)
        let event = try JSONDecoder().decode(NostrEvent.self, from: #require(Data(base64Encoded: String(completion.authorization.dropFirst(6)))))
        #expect(NostrSerialization.verify(event))
        #expect(event.tags.contains(["payload", SHA256Hex.of(completion.body)]))
        #expect(throws: Error.self) { try submit(Data("{}".utf8)) }
    }

    @Test func signedBytesAndReplay() throws {
        let s = try scope()
        let auth = RoutineAuthentication.offline(scope: s, head: ready)
        let request = try attempt(auth, s) { ready }
        let bytes = try #require(Data(base64Encoded: String(request.authorization.dropFirst(6))))
        let outer = try JSONDecoder().decode(NostrEvent.self, from: bytes)
        #expect(NostrSerialization.verify(outer))
        #expect(outer.pubkey == NostrKeys.publicKeyHex(npub: s.executor))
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
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot)) { ready } }
        let url = try #require(URL(string: "\(s.origin)/api/v5/workspaces/\(s.workspace)/apps/\(s.app)/execution"))
        let policy = AgentSigningPolicy(allowedNStackOrigins: [s.origin], allowedWorkspaces: [s.workspace])
        #expect(throws: Error.self) { try policy.verifyNStackRequest(url: url, method: "POST") }
    }

    @Test func startAndAuthorityChanges() throws {
        let s = try scope()
        func fresh() -> RoutineAuthentication { .offline(scope: s, head: startEvent) }
        _ = try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot)) { startEvent }
        _ = try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot), time: 1120) { startEvent }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot), occurrence: id(7)) { startEvent } }
        #expect(throws: Error.self) { try attempt(fresh(), s, operation: .complete(resultSHA256: "")) { startEvent } }
        for end in [Head.cancelled, .revoked, ready] {
            var reads = 0
            #expect(throws: RoutineAuthentication.Failure.self) {
                try attempt(fresh(), s, operation: .complete(resultSHA256: s.snapshot)) {
                    reads += 1
                    return reads == 4 ? end : startEvent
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
                               }, consent: { .init(scope: s, operation: .claim, occurrence: id(8)) },
                               currentHead: { ready }, now: { now })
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

    @Test func explicitConsentAndSuiteRequired() throws {
        let s = try scope()
        for invalid in try [scope(suite: ""), scope(suite: "legacy"), scope(fingerprint: s.snapshot),
                            scope(point: Data([4]) + Data(repeating: 0, count: 64)),
                            scope(point: Data(repeating: 1, count: 32))] {
            #expect(throws: Error.self) { try attempt(.offline(scope: invalid, head: ready), invalid) { ready } }
        }
        let allowed = RoutineConsent(scope: s, operation: .claim, occurrence: id(8))
        for denied in [nil, RoutineConsent(scope: s, operation: .complete(resultSHA256: s.snapshot), occurrence: id(8)),
                       RoutineConsent(scope: try scope(channel: id(7)), operation: .claim, occurrence: id(8))] {
            var reads = 0
            #expect(throws: RoutineAuthentication.Failure.self) {
                try RoutineAuthentication.offline(scope: s, head: ready).authorize(
                    .claim, occurrence: id(8), requested: s, installation: Device(),
                    executor: { _ in Issue.record("Executor reached"); throw RoutineAuthentication.Failure.denied },
                    consent: { reads += 1; return reads == 1 ? allowed : denied }, currentHead: { ready })
            }
        }
        for size: Int64 in [8388608, 9007199254740992] {
            #expect(throws: Error.self) {
                try attempt(.offline(scope: s, head: startEvent), s,
                            operation: .publish(resultSHA256: s.snapshot, object: id(0), size: size)) { startEvent }
            }
        }
    }

    @Test func incorrectActorCommitmentAndScalars() throws {
        let s = try scope()
        #expect(throws: RoutineAuthentication.Failure.self) {
            try RoutineAuthentication.offline(scope: s, head: ready).authorize(
                .claim, occurrence: id(8), requested: s, installation: Device(),
                executor: { try sign(.init(kind: 27235, tags: [], content: "", createdAt: $0.createdAt), 4) },
                consent: { .init(scope: s, operation: .claim, occurrence: id(8)) }, currentHead: { ready })
        }
        for invalid in [Data(repeating: 0, count: 32), Data(repeating: 255, count: 32)] {
            let valid = Data(repeating: 1, count: 32)
            #expect(throws: Error.self) { try InstallationChallenge.normalized(valid + invalid) }
            #expect(throws: Error.self) { try InstallationChallenge.normalized(invalid + valid) }
        }
    }

    @Test func preparedPublication() throws {
        let s = try scope()
        let renewed = Head.started(previous: id(6), occurrence: id(8))
        func publication(_ prepared: String, previous: String = id(9)) -> RoutineOperation {
            .publishPrepared(resultSHA256: s.snapshot, object: id(0), size: 8388609,
                             preparedID: prepared, previousID: previous)
        }
        let operation = publication(id(1))
        for malformed in ["", "invalid", "AAAAAAAA-0000-0000-0000-000000000000"] {
            #expect(throws: Error.self) {
                try attempt(.offline(scope: s, head: startEvent), s, operation: publication(malformed)) { startEvent }
            }
        }
        #expect(throws: Error.self) {
            try attempt(.offline(scope: s, head: renewed), s, operation: operation) { renewed }
        }
        let approved = RoutineConsent(scope: s, operation: operation, occurrence: id(8))
        for changed in [publication(id(2)), .publish(resultSHA256: s.snapshot, object: id(0), size: 8388609),
                        .publishPrepared(resultSHA256: s.snapshot, object: id(2), size: 8388609,
                                         preparedID: id(1), previousID: id(9))] {
            #expect(throws: Error.self) {
                try RoutineAuthentication.offline(scope: s, head: startEvent).authorize(
                    changed, occurrence: id(8), requested: s, installation: Device(),
                    executor: { try sign($0, 4) }, consent: { approved }, currentHead: { startEvent }, now: { 1000 })
            }
        }
        var reads = 0
        #expect(throws: Error.self) {
            try attempt(.offline(scope: s, head: startEvent), s, operation: operation) {
                reads += 1
                return reads < 3 ? startEvent : renewed
            }
        }
        let request = try attempt(.offline(scope: s, head: renewed), s,
                                  operation: publication(id(1), previous: id(6))) { renewed }
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let intent = try #require(body["intent"] as? [String: Any])
        #expect(intent["previous_id"] as? String == id(6))
        #expect(intent["prepared_id"] as? String == id(1))
        #expect(intent["object_id"] as? String == id(0))
        #expect(intent["size_bytes"] as? Int == 8388609)
        #expect(request.url.path.hasSuffix("/execution/storage"))
        #expect(body["action"] as? String == "complete")
        let proof = try #require(body["proof"] as? [String: Any])
        let nonce = try #require(Data(hexString: proof["nonce"] as? String ?? ""))
        let raw = try #require(Data(hexString: proof["sig"] as? String ?? ""))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        let key = try Device().signer.publicKey
        var strings = intent
        let size = try #require(strings.removeValue(forKey: "size_bytes") as? Int64)
        var fields = try #require(strings as? [String: String])
        func verifies(_ values: [String: String]) throws -> Bool {
            let challenge = try InstallationChallenge(scope: s, timestamp: 1000, nonce: nonce,
                                                      intent: values, size: size)
            return key.isValidSignature(signature, for: challenge.message)
        }
        #expect(try verifies(fields))
        fields["prepared_id"] = id(2)
        #expect(try !verifies(fields))
        fields["prepared_id"] = nil
        #expect(try !verifies(fields))
    }

    @Test func portableProofs() throws {
        struct Proof: Decodable, Equatable {
            let device_suite, nonce, sig: String
            let created_at: Int64
        }
        struct Vector: Decodable {
            let action, public_key, fingerprint, message, digest, proof_id, der: String
            let proof: Proof
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("docs/routine-proof-v2.json"))
        let vectors = try JSONDecoder().decode([Vector].self, from: data)
        #expect(vectors.map(\.action) == ["claim", "renew", "complete", "publish"])
        let s = try scope()
        let key = try Device().signer.publicKey
        let digest = String(repeating: "b", count: 64)
        let operations: [RoutineOperation] = [.claim, .complete(resultSHA256: digest),
            .publish(resultSHA256: digest, object: id(0), size: 9007199254740991)]
        for (v, operation) in zip(vectors.filter { $0.action != "renew" }, operations) {
            #expect(v.public_key == s.installation && v.fingerprint == s.fingerprint)
            let head = v.action == "claim" ? ready : startEvent
            let request = try attempt(.offline(scope: s, head: head), s, operation: operation) { head }
            let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            let multipart = v.action == "publish"
            #expect(request.url.path.hasSuffix(multipart ? "/execution/storage" : "/execution"))
            #expect(body["action"] as? String == (multipart ? "complete" : nil))
            var intent = try #require(body["intent"] as? [String: Any])
            let size = intent.removeValue(forKey: "size_bytes") as? Int64
            let fields = try #require(intent as? [String: String])
            func challenge(_ nonce: String) throws -> InstallationChallenge {
                try .init(scope: s, timestamp: 1000, nonce: #require(Data(hexString: nonce)), intent: fields, size: size)
            }
            // The historical vector predates the signed opt-in. Verify both wire formats.
            var historical = fields
            if v.action == "claim" { #expect(historical.removeValue(forKey: "start_mode") == "bound-v1") }
            let fixed = try InstallationChallenge(scope: s, timestamp: 1000,
                nonce: #require(Data(hexString: v.proof.nonce)), intent: historical, size: size)
            #expect(fixed.message == Data(v.message.utf8))
            #expect(fixed.proofID == v.proof_id && SHA256Hex.of(fixed.message) == v.digest)
            let der = try #require(Data(hexString: v.der))
            let proof = try fixed.proof(der: der, key: key)
            #expect(try JSONDecoder().decode(Proof.self, from: JSONSerialization.data(withJSONObject: proof)) == v.proof)
            #expect(throws: Error.self) { try fixed.proof(der: der + Data([0]), key: key) }
            // A second valid signature cannot produce a different replay key.
            let repeated = fixed
            let second = try repeated.proof(der: Device().prove(repeated), key: key)
            #expect(second["sig"] as? String != v.proof.sig)
            #expect(repeated.proofID == v.proof_id)
            var modified = fields
            modified["binding_id"] = id(1)
            let changed = try InstallationChallenge(scope: s, timestamp: 1000,
                nonce: #require(Data(hexString: v.proof.nonce)), intent: modified, size: size)
            #expect(throws: Error.self) { try changed.proof(der: der, key: key) }
            let wire = try #require(body["proof"] as? [String: Any])
            #expect(Set(wire.keys) == ["device_suite", "created_at", "nonce", "sig"])
            let actual = try JSONDecoder().decode(Proof.self, from: JSONSerialization.data(withJSONObject: wire))
            let raw = try #require(Data(hexString: actual.sig))
            #expect(try InstallationChallenge.normalized(raw) == raw)
            let sig = try P256.Signing.ECDSASignature(rawRepresentation: raw)
            let fresh = try challenge(actual.nonce)
            #expect(key.isValidSignature(sig, for: fresh.message))
            #expect(!key.isValidSignature(sig, for: fixed.message))
        }
    }
}

extension RoutineAuthenticationTests {
    private final class FakeCustody: InstallationCustody {
        enum Fault: Error { case absentHardware, locked, lost }
        var fault: Fault?
        var creates = 0
        var proofs = 0
        var duringProof = {}

        func createPublicPoint(recheck: () throws -> Void) throws -> Data {
            try recheck()
            creates += 1
            if let fault { throw fault }
            return try Device().signer.publicKey.x963Representation
        }

        func signature(for challenge: InstallationChallenge, matching point: Data, recheck: () throws -> Void) throws -> Data {
            proofs += 1
            if let fault { throw fault }
            guard try Device().signer.publicKey.x963Representation == point else { throw Fault.lost }
            try recheck()
            duringProof()
            return try Device().prove(challenge)
        }
    }

    @Test func explicitSetupOnly() throws {
        let store = FakeCustody()
        let session = InstallationSession(connection: UUID(), epoch: UUID(), peer: .desktop)
        func helper() -> RoutineInstallation<FakeCustody> {
            .offline(store: store, expected: session) { session }
        }
        #expect(throws: Error.self) { try helper().setup { nil } }
        #expect(store.creates == 0)
        store.fault = .absentHardware
        #expect(throws: FakeCustody.Fault.self) { try helper().setup { session } }
        store.fault = nil
        let single = helper()
        let point = try single.setup { session }
        #expect(try point == Device().signer.publicKey.x963Representation)
        #expect(throws: Error.self) { try single.setup { session } }
        #expect(store.creates == 2)
        #expect(store.proofs == 0)
    }

    @Test func helperBoundary() throws {
        let s = try scope()
        let session = InstallationSession(connection: UUID(), epoch: UUID(), peer: .desktop)
        var live: InstallationSession? = session
        let store = FakeCustody()
        let request = RoutineConsent(scope: s, operation: .claim, occurrence: id(8))
        var approved: RoutineConsent? = request
        var current = ready
        var actors = 0
        func execute() throws {
            let helper = RoutineInstallation.offline(store: store, expected: session) { live }
            _ = try helper.authorize(request, using: .offline(scope: s, head: ready),
                                     consent: { approved }, head: { current },
                                     executor: { actors += 1; return try sign($0, 4) }, now: { 1000 })
        }
        for peer: InstallationSession? in [
            nil, .init(connection: UUID(), epoch: session.epoch, peer: .desktop),
            .init(connection: session.connection, epoch: session.epoch, peer: .fx),
            .init(connection: session.connection, epoch: session.epoch, peer: .worker),
            .init(connection: session.connection, epoch: UUID(), peer: .desktop)
        ] {
            live = peer
            #expect(throws: Error.self) { try execute() }
        }
        live = session
        approved = nil
        #expect(throws: Error.self) { try execute() }
        approved = .init(scope: try scope(channel: id(1)), operation: .claim, occurrence: id(8))
        #expect(throws: Error.self) { try execute() }
        #expect(store.proofs == 0)
        approved = request
        for fault in [FakeCustody.Fault.absentHardware, .locked, .lost] {
            store.fault = fault
            #expect(throws: FakeCustody.Fault.self) { try execute() }
        }
        store.fault = nil
        store.duringProof = { live = nil } // sleep
        #expect(throws: Error.self) { try execute() }
        live = session
        store.duringProof = { live = .init(connection: UUID(), epoch: UUID(), peer: .desktop) }
        #expect(throws: Error.self) { try execute() }
        live = session
        store.duringProof = { approved = nil }
        #expect(throws: Error.self) { try execute() }
        approved = request
        for end in [Head.revoked, .cancelled] {
            current = ready
            store.duringProof = { current = end }
            #expect(throws: Error.self) { try execute() }
        }
        #expect(actors == 0)
        current = ready
        store.duringProof = {}
        try execute()
        #expect(actors == 1)
        #expect(store.creates == 0)
    }
}
#endif
