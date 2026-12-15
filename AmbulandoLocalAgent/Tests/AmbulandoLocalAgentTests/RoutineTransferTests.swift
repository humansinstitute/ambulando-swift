#if DEBUG
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import AmbulandoLocalAgent

private func fresh() -> String { UUID().uuidString.lowercased() }
private struct SyntheticInstallation: InstallationProver {
    let key = P256.Signing.PrivateKey()
    func prove(_ challenge: InstallationChallenge, recheck: () throws -> Void) throws -> Data {
        try recheck()
        return try key.signature(for: challenge.message).derRepresentation
    }
}

private final class Fixture: TransferHost {
    enum Fault: CaseIterable {
        case none, loss, receipt, revoked, replaced, expired, wrongObject, wrongPreparation
        case wrongDigest, wrongSize, redirect, staleURL, cleanup, cancel, slow, conflict
    }
    enum Stop: Error { case denied }
    struct State {
        var fault: Fault
        var actions: [String] = []
        var bodies: [Data] = []
        var puts = 0
        var previous = fresh()
        var time: Int64 = 1_800_000_000
        var expiry: Int64 = 1_800_000_120
        var prepared = false
        var spent = Set<String>()
    }

    let bytes = Data(repeating: 4, count: 8_388_625)
    let object = fresh(), prepared = fresh()
    let device = SyntheticInstallation()
    let plan: TransferPlan
    let journal: TransferJournal
    let state: Mutex<State>
    var now: Int64 { state.withLock { $0.time } }
    var transfer: RoutineTransfer<Fixture> { .init(plan: plan, host: self) }

    init(_ fault: Fault) throws {
        func npub(_ n: UInt8) throws -> String {
            let event = try NostrSerialization.sign(template: .init(kind: 1, tags: [], content: "", createdAt: 1),
                                                     secretScalar: Data(repeating: n, count: 32))
            return try #require(NostrKeys.npub(publicKeyHex: event.pubkey))
        }
        let point = device.key.publicKey.x963Representation
        let s = try RoutineAuthority(origin: "https://tower.invalid", service: npub(1), workspace: fresh(),
            app: npub(2), channel: fresh(), owner: npub(3), executor: npub(4), installation: point.hexString,
            suite: InstallationChallenge.suite, fingerprint: SHA256Hex.of(point), routine: fresh(),
            binding: fresh(), decision: fresh(), edition: fresh(), grant: fresh(), snapshot: SHA256Hex.of(Data()))
        plan = .init(scope: s, claim: fresh(), occurrence: fresh(), mutation: fresh(),
                     digest: SHA256Hex.of(bytes), size: Int64(bytes.count), bucket: "https://private.invalid/bucket")
        state = Mutex(State(fault: fault))
        journal = .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent(fresh()))
        try FileManager.default.createDirectory(at: journal.directory, withIntermediateDirectories: false)
    }
    deinit { try? FileManager.default.removeItem(at: journal.directory) }

    func current() throws -> TransferLease {
        try state.withLock { s in
            if s.puts > 0 && s.fault == .revoked { throw Stop.denied }
            return .init(scope: plan.scope, claim: s.puts > 0 && s.fault == .replaced ? fresh() : plan.claim,
                         occurrence: plan.occurrence, previous: s.previous,
                         expires: s.puts > 0 && s.fault == .expired ? s.time : s.expiry)
        }
    }
    func spent(_ plan: TransferPlan, previous: String) throws -> Bool {
        state.withLock { $0.spent.contains(previous) }
    }
    func consent() throws -> RoutineConsent? {
        state.withLock { s in
            let op = RoutineOperation.publishPrepared(resultSHA256: plan.digest, object: object, size: plan.size,
                                                      preparedID: prepared, previousID: s.previous)
            return .init(scope: plan.scope, operation: s.expiry - s.time <= 45 ? .renew : op,
                         occurrence: plan.occurrence)
        }
    }
    func executor(_ event: NostrEventTemplate) throws -> NostrEvent {
        try NostrSerialization.sign(template: event, secretScalar: Data(repeating: 4, count: 32))
    }

    func put(_ request: URLRequest, bytes: Data) async throws {
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Content-Length") == String(bytes.count))
        #expect(request.value(forHTTPHeaderField: "x-amz-checksum-sha256") == Data(SHA256.hash(data: bytes)).base64EncodedString())
        let fault = state.withLock { s in
            s.puts += 1
            if s.fault == .slow { s.time += 80 }
            return s.fault
        }
        switch fault {
        case .slow: try await Task.sleep(for: .milliseconds(1200))
        case .cleanup: throw Stop.denied
        case .cancel: try await Task.sleep(for: .seconds(10))
        default: break
        }
    }

    func post(_ request: RoutineAuthorization) async throws -> Data {
        func date(_ sec: Int64) -> String {
            Date(timeIntervalSince1970: Double(sec)).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        let token = try #require(Data(base64Encoded: String(request.authorization.dropFirst(6))))
        let event = try JSONDecoder().decode(NostrEvent.self, from: token)
        #expect(NostrSerialization.verify(event))
        #expect(event.tags.last == ["payload",SHA256Hex.of(request.body)])
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String:Any])
        let intent = try #require(body["intent"] as? [String:Any])
        let action = body["action"] as? String ?? "renew"
        #expect(intent["occurrence_id"] as? String == plan.occurrence)
        #expect((body["staged"] as? Bool == true) == ["sign","status","abort"].contains(action))
        return try state.withLock { s in
            s.actions.append(action)
            if action != "complete" { #expect(intent["previous_id"] as? String == s.previous) }
            if action == "renew" {
                #expect(s.time < s.expiry)
                s.previous = fresh()
                s.expiry = s.time + 120
                return try JSONSerialization.data(withJSONObject: ["id":s.previous,"expires_at":date(s.expiry)])
            }
            if action == "sign" {
                let input = try #require(body["input"] as? [String:Any])
                let part = try #require(input["part_number"] as? Int)
                let digest = try #require(Data(hexString: input["sha256_hex"] as? String ?? ""))
                let start = s.time - (s.fault == .staleURL ? 90 : 0)
                let stamp = date(start).prefix(19).replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")
                let root = s.fault == .redirect ? "https://private.invalid.evil/bucket" : plan.bucket
                let url = "\(root)/execution-stage/\(object)?partNumber=\(part)&uploadId=a&X-Amz-Date=\(stamp)Z" +
                    "&X-Amz-Expires=60&X-Amz-SignedHeaders=content-length%3Bhost%3Bx-amz-checksum-sha256" +
                    "&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=fake&X-Amz-Signature=\(plan.digest)"
                return try JSONSerialization.data(withJSONObject: ["url":url,"expires_at":date(start+60),
                    "headers":["x-amz-checksum-sha256":digest.base64EncodedString()]])
            }
            if action == "prepare" { s.prepared = true }
            var view: [String:Any] = ["object_id":object, "size_bytes":plan.size,"sha256_hex":plan.digest,
                "part_bytes":8388608,"max_bytes":5368709120,"parts":[],"expires_at":date(1800003600),
                "state":s.prepared ? "verifying" : "uploading"]
            if s.prepared { view["prepared_id"] = prepared }
            if action == "status" {
                if s.fault == .wrongObject { view["object_id"] = fresh() }
                if s.fault == .wrongDigest { view["sha256_hex"] = SHA256Hex.of(Data()) }
                if s.fault == .wrongSize { view["size_bytes"] = plan.size + 1 }
                if s.prepared && s.fault == .wrongPreparation { view["prepared_id"] = fresh() }
            }
            if action == "abort" {
                if s.fault == .cleanup { throw Stop.denied }
                view["state"] = "aborted"
            }
            if action == "complete" {
                s.bodies.append(request.body)
                #expect(intent["prepared_id"] as? String == prepared)
                let previous = try #require(intent["previous_id"] as? String)
                if s.fault == .conflict {
                    s.spent.insert(previous)
                    s.previous = fresh()
                    s.fault = .none
                    throw Stop.denied
                }
                if previous != s.previous { throw TransferHTTP.Error.spentFence }
                s.spent.insert(previous)
                if s.fault == .loss { s.fault = .none; throw Stop.denied }
                if s.fault == .receipt { view["prepared_id"] = fresh() }
                view["state"] = "completed"
                view["completed_at"] = date(s.time)
            }
            return try JSONSerialization.data(withJSONObject: view)
        }
    }
}

struct RoutineTransferTests {
    @Test func slowTransfer() async throws {
        let f = try Fixture(.slow)
        let result = try await f.transfer.run(f.bytes)
        #expect(result == f.object)
        #expect(f.state.withLock { $0.actions.filter { $0 == "renew" }.count } == 2)
        #expect(f.now > 1800000120)
    }

    @Test func restart() async throws {
        for fault in [Fixture.Fault.loss, .receipt, .conflict] {
            let f = try Fixture(fault)
            await #expect(throws: (any Error).self) { try await f.transfer.run(f.bytes) }
            let saved = try #require(try f.journal.pending(f.plan))
            #expect(!String(decoding: saved.body, as: UTF8.self).contains("Nostr "))
            f.state.withLock { $0.fault = .none }
            let result = try await f.transfer.run(fault == .conflict ? f.bytes : Data())
            #expect(result == f.object)
            let bodies = f.state.withLock { $0.bodies }
            #expect(bodies.count == (fault == .conflict ? 3 : 2))
            #expect(bodies.prefix(2).allSatisfy { $0 == saved.body })
            if fault == .conflict { #expect(bodies.last != saved.body) }
            #expect(try f.journal.pending(f.plan) == nil)
        }
    }

    @Test func failClosed() async throws {
        for fault in [Fixture.Fault.revoked,.expired,.replaced,.wrongObject,.wrongPreparation,.wrongSize,
                      .wrongDigest,.redirect,.staleURL,.cleanup] {
            let f = try Fixture(fault)
            do {
                _ = try await f.transfer.run(f.bytes)
                Issue.record("Unexpected success for \(fault)")
            } catch RoutineTransfer<Fixture>.Failure.cleanupPending {
                #expect([Fixture.Fault.revoked,.expired,.replaced,.cleanup].contains(fault))
            } catch { #expect(fault != .cleanup) }
            #expect(f.state.withLock { $0.bodies.isEmpty })
            if [.redirect,.staleURL].contains(fault) { #expect(f.state.withLock { $0.puts } == 0) }
        }
        let f = try Fixture(.none)
        await #expect(throws: (any Error).self) { try await f.transfer.run(Data(repeating: 0, count: f.bytes.count)) }
        #expect(f.state.withLock { $0.actions.isEmpty })
    }

    @Test func cancel() async throws {
        let f = try Fixture(.cancel)
        let task = Task { try await f.transfer.run(f.bytes) }
        for _ in 0..<200 where f.state.withLock({ $0.puts == 0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(f.state.withLock { $0.actions.last } == "abort")
    }
}
#endif
